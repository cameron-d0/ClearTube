import Foundation
import Security

/// Optional sign-in to your own YouTube account, the way YouTube's TV apps do it:
/// the Apple TV shows a code, you approve it at youtube.com/activate on your phone.
/// ClearTube never sees your password. Only a refresh token is kept, in this
/// Apple TV's keychain. Signing in is only used to load your feeds (home,
/// subscriptions, history, playlists); videos still play through ClearTube's
/// ad-free player, signed out.
@MainActor
final class Account: ObservableObject {
    enum Status: Equatable {
        case signedOut
        case starting
        case showCode(code: String, url: String)
        case signedIn
        case failed(String)
    }

    @Published private(set) var status: Status = .signedOut
    var isSignedIn: Bool { status == .signedIn }

    /// gap10: why you were signed out without asking (YouTube ended the sign-in).
    /// Shown on Settings and the signed-out Home until you sign in again or dismiss it;
    /// kept across launches, since the app may have been closed when it happened.
    @Published private(set) var notice: String? = UserDefaults.standard.string(forKey: "cleartube.account.notice")
    static let noticeKey = "cleartube.account.notice"
    func setNotice(_ text: String?) {
        notice = text
        UserDefaults.standard.set(text, forKey: Account.noticeKey)
    }

    private struct Saved: Codable { var clientID: String; var secret: String; var refresh: String }
    private var saved: Saved?
    private var access: (token: String, until: Date)?
    private var waitTask: Task<Void, Never>?

    /// gap5: for places outside SwiftUI's environment (the player's transport bar).
    private(set) static weak var shared: Account?

    init() {
        defer { Account.shared = self }
        if let data = Keychain.read(), let s = try? JSONDecoder().decode(Saved.self, from: data) {
            saved = s
            status = .signedIn
        }
    }

    // MARK: Sign-in flow

    func beginSignIn() {
        waitTask?.cancel()
        status = .starting
        waitTask = Task { await signIn() }
    }

    func cancelSignIn() {
        waitTask?.cancel()
        if !isSignedIn { status = .signedOut }
    }

    func signOut() {
        waitTask?.cancel()
        Keychain.delete()
        saved = nil
        access = nil
        status = .signedOut
    }

    private func signIn() async {
        do {
            let client = try await TVAuth.clientData()
            let code = try await TVAuth.deviceCode(clientID: client.id)
            status = .showCode(code: code.userCode, url: code.url)
            let deadline = Date().addingTimeInterval(code.expiresIn)
            while Date() < deadline {
                try await Task.sleep(nanoseconds: UInt64(max(code.interval, 3)) * 1_000_000_000)
                switch try await TVAuth.poll(deviceCode: code.deviceCode, clientID: client.id, secret: client.secret) {
                case .pending:
                    continue
                case .done(let refresh, let token, let expires):
                    let s = Saved(clientID: client.id, secret: client.secret, refresh: refresh)
                    Keychain.write(try JSONEncoder().encode(s))
                    saved = s
                    access = (token, Date().addingTimeInterval(expires - 60))
                    status = .signedIn
                    setNotice(nil)   // gap10
                    AutoTest.log("account: signed in")
                    return
                }
            }
            status = .failed("The code ran out before it was approved. Try again.")
            AutoTest.log("account: sign-in failed, code expired")
        } catch is CancellationError {
        } catch {
            status = .failed(error.localizedDescription)
            AutoTest.log("account: sign-in failed \(error.localizedDescription)")
        }
    }

    /// A fresh access token for YouTube requests, refreshed when it runs out.
    func accessToken() async throws -> String {
        if let a = access, a.until > Date() { return a.token }
        guard let s = saved else { throw TVAuth.Failure.notSignedIn }
        do {
            let (token, expires) = try await TVAuth.refresh(s.refresh, clientID: s.clientID, secret: s.secret)
            access = (token, Date().addingTimeInterval(expires - 60))
            return token
        } catch TVAuth.Failure.revoked {
            // gap10: say so where you'll see it. Status stays .signedOut, so the
            // sign-in screen starts a fresh code at once when you choose Sign in again.
            AutoTest.log("account: YouTube ended the sign-in (invalid_grant), signed out")
            signOut()
            setNotice("YouTube ended your sign-in on this Apple TV, so your home feed, subscriptions and Library aren't showing. This happens if you signed out of all devices, changed your password or removed ClearTube's access.")
            throw TVAuth.Failure.revoked
        }
    }
}

/// YouTube's TV sign-in endpoints. The client ID and secret are read from YouTube's
/// own TV web app each time (they change now and then), the same way the
/// open-source SmartTube app does it.
enum TVAuth {
    static let userAgent = "Mozilla/5.0 (Linux armeabi-v7a; Android 7.1.2; Fire OS 6.0) Cobalt/22.lts.3.306369-gold (unlike Gecko) v8/8.8.278.8-jit gles Starboard/13, Amazon_ATV_mediatek8695_2019/NS6294 (Amazon, AFTMM, Wireless) com.amazon.firetv.youtube/22.3.r2.v66.0"
    static let clientVersion = "7.20260901.15.00"

    enum Failure: LocalizedError {
        case notSignedIn, revoked, noClientData, http(Int, String)
        var errorDescription: String? {
            switch self {
            case .notSignedIn: return "Not signed in."
            case .revoked: return "YouTube ended this sign-in."
            case .noClientData: return "Couldn't read YouTube's TV sign-in details. YouTube may have changed its TV site."
            case .http(let code, let body): return "YouTube answered HTTP \(code). \(body.prefix(120))"
            }
        }
    }

    struct Client { let id: String; let secret: String }
    struct DeviceCode { let deviceCode: String; let userCode: String; let url: String; let expiresIn: Double; let interval: Double }
    enum Poll { case pending, done(refresh: String, token: String, expires: Double) }

    private static func get(_ url: URL) async throws -> String {
        var r = URLRequest(url: url)
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("https://www.youtube.com/tv", forHTTPHeaderField: "Referer")
        let (data, resp) = try await URLSession.shared.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Failure.http(status, "") }
        return String(decoding: data, as: UTF8.self)
    }

    static func post(_ url: String, _ body: [String: Any], token: String? = nil) async throws -> (Int, [String: Any]) {
        var r = URLRequest(url: URL(string: url)!)
        r.httpMethod = "POST"
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        r.setValue("https://www.youtube.com/tv", forHTTPHeaderField: "Referer")
        if let token { r.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        r.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: r)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        return (status, json)
    }

    private static func firstMatch(_ pattern: String, in text: String, groups: Int = 1) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        return (1...groups).compactMap { Range(m.range(at: $0), in: text).map { String(text[$0]) } }
    }

    static func clientData() async throws -> Client {
        let page = try await get(URL(string: "https://www.youtube.com/tv")!)
        let patterns = [#"id="base-js" src="(.*?)""#, #"\.src = '(.*?m=base)'"#, #"\.src = '(.*?)'; .\.id = 'base-js'"#]
        guard var src = patterns.lazy.compactMap({ firstMatch($0, in: page)?.first }).first else { throw Failure.noClientData }
        if src.hasPrefix("/") { src = "https://www.youtube.com" + src }
        guard let url = URL(string: src) else { throw Failure.noClientData }
        let js = try await get(url)
        guard let m = firstMatch(#"clientId:"([-\w]+\.apps\.googleusercontent\.com)",\n?[$\w]+:"(\w+)""#, in: js, groups: 2),
              m.count == 2 else { throw Failure.noClientData }
        return Client(id: m[0], secret: m[1])
    }

    static func deviceCode(clientID: String) async throws -> DeviceCode {
        let deviceID = UserDefaults.standard.string(forKey: "cleartube.deviceid") ?? {
            let id = UUID().uuidString.lowercased()
            UserDefaults.standard.set(id, forKey: "cleartube.deviceid")
            return id
        }()
        let (status, j) = try await post("https://www.youtube.com/o/oauth2/device/code", [
            "client_id": clientID, "device_id": deviceID, "model_name": "ytlr::",
            "scope": "http://gdata.youtube.com https://www.googleapis.com/auth/youtube-paid-content",
        ])
        guard let device = j["device_code"] as? String, let user = j["user_code"] as? String else {
            throw Failure.http(status, (j["error"] as? String) ?? "")
        }
        return DeviceCode(deviceCode: device, userCode: user,
                          url: (j["verification_url"] as? String) ?? "youtube.com/activate",
                          expiresIn: (j["expires_in"] as? Double) ?? 1800,
                          interval: (j["interval"] as? Double) ?? 5)
    }

    static func poll(deviceCode: String, clientID: String, secret: String) async throws -> Poll {
        let (status, j) = try await post("https://www.youtube.com/o/oauth2/token", [
            "code": deviceCode, "client_id": clientID, "client_secret": secret,
            "grant_type": "http://oauth.net/grant_type/device/1.0",
        ])
        if let refresh = j["refresh_token"] as? String, let token = j["access_token"] as? String {
            return .done(refresh: refresh, token: token, expires: (j["expires_in"] as? Double) ?? 3600)
        }
        let error = j["error"] as? String ?? ""
        if error == "authorization_pending" || error == "slow_down" { return .pending }
        throw Failure.http(status, error == "access_denied" ? "Sign-in was declined." : error)
    }

    static func refresh(_ refresh: String, clientID: String, secret: String) async throws -> (String, Double) {
        let (status, j) = try await post("https://www.youtube.com/o/oauth2/token", [
            "refresh_token": refresh, "client_id": clientID, "client_secret": secret, "grant_type": "refresh_token",
        ])
        if let token = j["access_token"] as? String { return (token, (j["expires_in"] as? Double) ?? 3600) }
        if j["error"] as? String == "invalid_grant" { throw Failure.revoked }
        throw Failure.http(status, j["error"] as? String ?? "")
    }
}

/// One generic-password item in this app's keychain. Builds made without code
/// signing (simulator tests) have no keychain access, so there the token goes in
/// a file inside the app's own container instead, and the log says so.
enum Keychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "app.cleartube.account",
        kSecAttrAccount as String: "youtube",
    ]

    private static var fallbackFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("account.json")
    }

    static func read() -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: AnyObject?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        AutoTest.log("account: keychain read status \(status)")
        if status == errSecSuccess, let data = out as? Data { return data }
        if let f = fallbackFile, let data = try? Data(contentsOf: f) {
            AutoTest.log("account: using fallback file (unsigned build)")
            return data
        }
        return nil
    }

    static func write(_ data: Data) {
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = data
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let status = SecItemAdd(q as CFDictionary, nil)
        AutoTest.log("account: keychain write status \(status)")
        guard status != errSecSuccess, let f = fallbackFile else { return }
        try? FileManager.default.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: f, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        AutoTest.log("account: saved to fallback file (keychain unavailable)")
    }

    static func delete() {
        SecItemDelete(query as CFDictionary)
        if let f = fallbackFile { try? FileManager.default.removeItem(at: f) }
    }
}
