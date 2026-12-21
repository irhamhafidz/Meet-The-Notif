import Foundation
import CryptoKit

/// Reads and controls whatever the Mac itself reports as "Now Playing" (the same source as Control Center),
/// through the `nowplaying-cli` helper (Homebrew: `brew install nowplaying-cli`).
/// Works for any app that registers with macOS (browsers, Music, Spotify, ...), not just browser tabs.
enum NowPlaying {
    static let toolPath = "/opt/homebrew/bin/nowplaying-cli"

    static var isAvailable: Bool { FileManager.default.isExecutableFile(atPath: toolPath) }

    /// Reads the current Now Playing item. Completion runs on the main actor; nil when nothing is reported.
    static func read(completion: @escaping @MainActor (MediaState?) -> Void) {
        guard isAvailable else {
            deliver(nil, completion)
            return
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let output = run(["get-raw"])
            let state = parse(output)
            deliver(state, completion)
        }
    }

    /// Sends a control (togglePlayPause, seek <secs>, next, previous) without waiting for the result.
    static func send(_ args: [String]) {
        guard isAvailable else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            _ = run(args)
        }
    }

    // MARK: - Helpers

    private static func run(_ args: [String]) -> Data? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: toolPath)
        process.arguments = args
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        // The helper normally answers in well under a second. Don't let a stuck call hold the poll.
        DispatchQueue.global().asyncAfter(deadline: .now() + 5) {
            if process.isRunning { process.terminate() }
        }
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return process.terminationStatus == 0 ? data : nil
    }

    private static func parse(_ data: Data?) -> MediaState? {
        guard let data, !data.isEmpty,
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let title = json["kMRMediaRemoteNowPlayingInfoTitle"] as? String, !title.isEmpty
        else { return nil }

        let artist = (json["kMRMediaRemoteNowPlayingInfoArtist"] as? String) ?? ""
        let rate = (json["kMRMediaRemoteNowPlayingInfoPlaybackRate"] as? Double) ?? 0
        let elapsed = (json["kMRMediaRemoteNowPlayingInfoElapsedTime"] as? Double) ?? 0
        let duration = (json["kMRMediaRemoteNowPlayingInfoDuration"] as? Double) ?? 0

        let bundle = json["kMRMediaRemoteNowPlayingInfoClientBundleIdentifier"] as? String
        return MediaState(title: title,
                          artist: artist.isEmpty ? "Now Playing" : artist,
                          app: "Now Playing",
                          playing: rate > 0,
                          elapsed: elapsed,
                          duration: duration,
                          artworkPath: artworkFile(title: title,
                                                   base64: json["kMRMediaRemoteNowPlayingInfoArtworkData"] as? String),
                          isTrack: MediaState.looksLikeTrack(bundleID: bundle, app: "", title: title),
                          muted: false)
    }

    /// Saves the artwork once per track under Caches and returns its path (the island loads files).
    private static func artworkFile(title: String, base64: String?) -> String? {
        guard let base64, let bytes = Data(base64Encoded: base64) else { return nil }
        let digest = SHA256.hash(data: Data(title.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = caches.appendingPathComponent("PeekDown", isDirectory: true)
        let file = dir.appendingPathComponent("art-\(digest).jpg")
        if !FileManager.default.fileExists(atPath: file.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? bytes.write(to: file, options: .atomic)
        }
        return file.path
    }

    private static func deliver(_ state: MediaState?, _ completion: @escaping @MainActor (MediaState?) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { completion(state) }
        }
    }
}
