//
//  SignatureSolver.swift
//  YouTubeKit
//
//  Created by Alexander Eichhorn on 04.10.2025.
//

import Foundation
#if canImport(JavaScriptCore)
import JavaScriptCore
import os.log
#if canImport(CryptoKit)
import CryptoKit
#endif

// ClearTube patch (11 Dec 2026): Apple TV apps run JavaScriptCore without JIT, and
// the Apple TV HD's A8 is slow, so parsing YouTube's ~3 MB player script for every
// video would take a long time. yt-dlp's solver can output a "preprocessed player"
// (the parse/transform result) and accept it later in place of the raw script,
// which skips the expensive parse. We keep one solver per player script, cache the
// preprocessed player in memory and on disk (Caches), and reuse it until YouTube
// ships a new player script. Same idea as yt-dlp's on-disk player cache.
class SignatureSolver {

    // MARK: ClearTube cache

    private static let cacheLock = NSLock()
#if swift(>=5.10)
    nonisolated(unsafe) private static var sharedSolver: (key: String, solver: SignatureSolver)?
    nonisolated(unsafe) private static var preprocessed: [String: String] = [:]
#else
    private static var sharedSolver: (key: String, solver: SignatureSolver)?
    private static var preprocessed: [String: String] = [:]
#endif

    /// One solver (one JavaScript context) per player script, reused across videos.
    static func shared(js: String) throws -> SignatureSolver {
        let key = cacheKey(js)
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let s = sharedSolver, s.key == key { return s.solver }
        let solver = try SignatureSolver(js: js)
        sharedSolver = (key, solver)
        return solver
    }

    private static func cacheKey(_ js: String) -> String {
        #if canImport(CryptoKit)
        return SHA256.hash(data: Data(js.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        #else
        return "\(js.utf8.count)-\(js.hashValue)"
        #endif
    }

    private static var cacheDirectory: URL? {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
            .appendingPathComponent("YouTubeKitPlayer", isDirectory: true)
    }

    private static func loadPreprocessed(_ key: String) -> String? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if let p = preprocessed[key] { return p }
        guard let url = cacheDirectory?.appendingPathComponent("\(key).js"),
              let p = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        preprocessed[key] = p
        return p
    }

    private static func storePreprocessed(_ p: String, key: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        preprocessed = [key: p]   // only the current player matters
        guard let dir = cacheDirectory else { return }
        try? FileManager.default.removeItem(at: dir)   // drop older players
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try? p.write(to: dir.appendingPathComponent("\(key).js"), atomically: true, encoding: .utf8)
    }

    private static func dropPreprocessed(_ key: String) {
        cacheLock.lock(); defer { cacheLock.unlock() }
        preprocessed[key] = nil
        if let url = cacheDirectory?.appendingPathComponent("\(key).js") { try? FileManager.default.removeItem(at: url) }
    }

    private let key: String
    private let solveLock = NSLock()

    private static let log = OSLog(SignatureSolver.self)

    private let vm = JSVirtualMachine()
    private let ctx: JSContext
    
    private let playerJS: String
    
    init(js: String) throws {
        self.playerJS = js
        self.key = Self.cacheKey(js)
        
        guard let context = JSContext(virtualMachine: vm) else {
            throw SignatureSolverError.contextCreationFailed
        }
        ctx = context
        ctx.exceptionHandler = { _, exc in
            os_log("JSC error: %{public}@", log: Self.log, type: .error, exc?.toString() ?? "<unknown>")
        }
        
        // Minimal DOM/env shims (matches `setupNodes`)
        ctx.evaluateScript(#"""
            globalThis.XMLHttpRequest = { prototype: {} };
            globalThis.URL = class URL {
                constructor(url) {
                    this.href = url;
                    const match = url.match(/^(https?:)\/\/([^/:]+)(:(\d+))?(\/[^?#]*)?(\?[^#]*)?(#.*)?$/);
                    this.protocol = match ? match[1] : '';
                    this.hostname = match ? match[2] : '';
                    this.port = match && match[4] ? match[4] : '';
                    this.pathname = match && match[5] ? match[5] : '/';
                    this.search = match && match[6] ? match[6] : '';
                    this.hash = match && match[7] ? match[7] : '';
                }
            };
            globalThis.navigator = {
                userAgent: 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36'
            };
            const window = Object.assign(Object.create(null), globalThis);
            window.location = new URL("https://www.youtube.com/watch?v=youtubekit-wins");
            const document = {};
            let self = globalThis;
        """#)
        
        // Load meriyah + astring UMD bundles from package resources
        func evalResource(_ name: String, _ ext: String) throws {
            guard let url = Bundle.module.url(forResource: name, withExtension: ext) else {
                throw SignatureSolverError.resourceNotFound(name: name, extension: ext)
            }
            let src = try String(contentsOf: url, encoding: .utf8)
            ctx.evaluateScript(src)
        }
        try evalResource("meriyah", "umd.js")
        try evalResource("astring", "umd.js")

        // JavaScriptCore lacks `require` (used by yt-ejs to import its dependencies)
        // and `structuredClone` (used by meriyah to clone AST nodes)
        ctx.evaluateScript(#"""
            function require(name) {
                const module = { meriyah: globalThis.meriyah, astring: globalThis.astring }[name];
                if (!module) {
                    throw new Error(`Missing library: ${name}`);
                }
                return module;
            }
            if (typeof globalThis.structuredClone !== "function") {
                globalThis.structuredClone = (value) => JSON.parse(JSON.stringify(value));
            }
        """#)

        // Load generated yt-ejs helper
        try evalResource("yt_ejs_helper", "js")
    }
    
    private struct Request: Codable {
        let type: RequestType
        let challenges: [String]
        
        enum RequestType: String, Codable {
            case n, sig
        }
    }
    
    private struct Input: Codable {
        let type: PlayerType
        let player: String? // raw player JS if type == .player
        let preprocessed_player: String? // otherwise
        let requests: [Request]
        let output_preprocessed: Bool?
        
        enum PlayerType: String, Codable {
            case player
            case preprocessedPlayer = "preprocessed_player"
        }
    }
    
    private struct Response: Codable {
        struct Item: Codable {
            let type: ItemType
            let data: [String: String]?
            let error: String?
            
            enum ItemType: String, Codable {
                case result
                case error
            }
        }
        let type: String
        let responses: [Item]
        let preprocessed_player: String?
    }
    
    private func solve(with input: Input) throws -> Response {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let json = try String(data: encoder.encode(input), encoding: .utf8)!
        
        // Call the solver exported by the global `jsc` module defined by yt-ejs
        ctx.setObject(json, forKeyedSubscript: "swiftInput" as NSString)
        let js = "JSON.stringify(jsc.default(JSON.parse(swiftInput)))"
        guard let result = ctx.evaluateScript(js) else {
            throw SignatureSolverError.evaluationFailed
        }
        
        guard let out = result.toString() else {
            throw SignatureSolverError.resultConversionFailed
        }
        
        guard let data = out.data(using: .utf8) else {
            throw SignatureSolverError.encodingFailed
        }
        
        do {
            return try decoder.decode(Response.self, from: data)
        } catch {
            os_log("JSC output was: %{public}@", log: Self.log, type: .error, out)
            throw SignatureSolverError.jsonDecodingFailed(error)
        }
    }
    
    // MARK: - Public
    
    struct SolveRequest {
        var nInputs: [String]
        var sigInputs: [String]
    }
    
    struct SolveResponse {
        let nMap: [String: String]
        let sigMap: [String: String]
    }
    
    func batchSolve(request: SolveRequest) throws -> SolveResponse {
        solveLock.lock(); defer { solveLock.unlock() }

        let requests = [
            Request(type: .n, challenges: request.nInputs),
            Request(type: .sig, challenges: request.sigInputs)
        ]

        var response: Response?
        if let pre = Self.loadPreprocessed(key) {
            let input = Input(type: .preprocessedPlayer, player: nil, preprocessed_player: pre,
                              requests: requests, output_preprocessed: nil)
            if let r = try? solve(with: input), !r.responses.contains(where: { $0.type == .error }) {
                response = r
            } else {
                os_log("cached preprocessed player failed, rebuilding", log: Self.log, type: .info)
                Self.dropPreprocessed(key)
            }
        }
        if response == nil {
            let input = Input(type: .player, player: self.playerJS, preprocessed_player: nil,
                              requests: requests, output_preprocessed: true)
            let r = try solve(with: input)
            if let pre = r.preprocessed_player { Self.storePreprocessed(pre, key: key) }
            response = r
        }
        let finalResponse = response!

        var nMap: [String: String] = [:]
        var sigMap: [String: String] = [:]

        // Responses come back in same order as requests
        for (request, item) in zip(requests, finalResponse.responses) {
            switch item.type {
            case .error:
                if let error = item.error {
                    throw SignatureSolverError.solverError(requestType: request.type.rawValue, message: error)
                }
            case .result:
                if let data = item.data {
                    switch request.type {
                    case .n:
                        nMap.merge(data) { _, new in new }
                    case .sig:
                        sigMap.merge(data) { _, new in new }
                    }
                }
            }
        }

        return SolveResponse(nMap: nMap, sigMap: sigMap)
    }
}
#endif
