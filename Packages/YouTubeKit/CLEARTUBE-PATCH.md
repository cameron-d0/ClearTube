# Local copy of YouTubeKit (MIT, Alexander Eichhorn)

Copied from https://github.com/alexeichhorn/YouTubeKit at commit
7618e15c0fe10c8b0aff86b7241cd90cbe447f35 (8 Dec 2026). Changes:

1. `Package.swift`: test target removed (tests are not shipped).
2. `SignatureSolver.swift`: one solver per player script, and the solver's
   "preprocessed player" cached in memory and in Caches/YouTubeKitPlayer.
   Apple TV apps run JavaScriptCore without JIT, and the Apple TV HD (A8) is
   slow, so the full parse of YouTube's ~3 MB player script should happen once
   per player version, not once per video per client.
3. `Extraction.swift`: uses `SignatureSolver.shared(js:)`.

To take a newer upstream version: copy its Sources over this folder and
re-apply 2 and 3 (search for "ClearTube patch").
