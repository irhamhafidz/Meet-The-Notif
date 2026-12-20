import Foundation
import AppKit

/// Follows macOS Do Not Disturb. macOS has no public read API for it that a plain app can use, so this
/// reads the "Toggling DND to Enabled/Disabled" lines that the system writes to its log, live.
/// It only reports changes made while the app runs, plus the last change found in the log at launch.
final class DNDWatcher {
    private static let marker = "Toggling DND to "
    private var stream: Process?
    private var buffer = ""
    private let onChange: @MainActor (Bool) -> Void

    init(onChange: @escaping @MainActor (Bool) -> Void) {
        self.onChange = onChange
    }

    func start() {
        // Don't leave the log stream running after the app quits.
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.stop()
        }
        // Live changes start right away; the initial state (last toggle from the last day) comes in parallel.
        startStreaming()
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let last = Self.lastLogged()
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let last { self?.onChange(last) }
                }
            }
        }
    }

    func stop() {
        stream?.terminate()
        stream = nil
    }

    private static func lastLogged() -> Bool? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["show", "--last", "1d", "--style", "compact",
                             "--predicate", "eventMessage CONTAINS \"\(marker)\""]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        guard (try? process.run()) != nil else { return nil }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        return text.components(separatedBy: "\n").compactMap(parse).last
    }

    private func startStreaming() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/log")
        process.arguments = ["stream", "--style", "compact",
                             "--predicate", "eventMessage CONTAINS \"\(Self.marker)\""]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = Pipe()
        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = String(decoding: handle.availableData, as: UTF8.self)
            guard !chunk.isEmpty else { return }
            self?.consume(chunk)
        }
        do {
            try process.run()
            stream = process
        } catch {
            NSLog("PeekDown: could not follow Do Not Disturb: %@", error.localizedDescription)
        }
    }

    private func consume(_ chunk: String) {
        buffer += chunk
        var lines = buffer.components(separatedBy: "\n")
        buffer = lines.removeLast()          // keep a partial line for the next chunk
        for line in lines {
            if let enabled = Self.parse(line) {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { self.onChange(enabled) }
                }
            }
        }
    }

    /// "... Toggling DND to Enabled" -> true, "... Toggling DND to Disabled" -> false.
    private static func parse(_ line: String) -> Bool? {
        guard let range = line.range(of: marker) else { return nil }
        let word = line[range.upperBound...].trimmingCharacters(in: .whitespaces).lowercased()
        if word.hasPrefix("enabled") { return true }
        if word.hasPrefix("disabled") { return false }
        return nil
    }
}
