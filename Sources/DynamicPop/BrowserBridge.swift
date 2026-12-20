import AppKit

/// Controls the <video> on the front tab of a running browser.
///
/// Uses osascript so macOS asks for Automation permission for the browser on first use.
/// Requires, once, in the browser:
///   - Chrome/Brave/Edge: View > Developer > "Allow JavaScript from Apple Events"
///   - Safari: Settings > Advanced > "Show features for web developers", then Develop > "Allow JavaScript from Apple Events"
enum BrowserBridge {
    enum Kind { case chromium, safari }

    struct Browser {
        let name: String
        let bundleID: String
        let kind: Kind
    }

    static let browsers: [Browser] = [
        Browser(name: "Google Chrome", bundleID: "com.google.Chrome", kind: .chromium),
        Browser(name: "Brave Browser", bundleID: "com.brave.Browser", kind: .chromium),
        Browser(name: "Microsoft Edge", bundleID: "com.microsoft.edgemac", kind: .chromium),
        Browser(name: "Safari", bundleID: "com.apple.Safari", kind: .safari),
    ]

    /// First browser that is already running. Never launches one, since `tell application` would.
    static func runningBrowser() -> Browser? {
        let running = Set(NSWorkspace.shared.runningApplications.compactMap { $0.bundleIdentifier })
        return browsers.first { running.contains($0.bundleID) }
    }

    /// Commands: "state", "toggle", "seek:<seconds>".
    /// Completion gets the script output on the main actor:
    ///   "playing|paused|<cur>|<duration>|<artwork url>|<muted 1|0>|<title>" for "state", "ok", "none", "no-browser", or "error: ...".
    /// Set from the last "state" result (main actor only): whether a playable video was found anywhere.
    private static var stateHasVideo = false
    private static var stateTicks = 0

    static func send(_ command: String, completion: @escaping @MainActor (String) -> Void) {
        guard let browser = runningBrowser() else {
            deliver("no-browser", completion)
            return
        }

        let js = script(for: command)
        let escaped = js
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")

        // Look through every window and tab, front first, for a playable video. The first hit wins.
        // Tabs that can't be scripted are skipped, so one bad tab doesn't stop the search.
        let search = """
        set r to "none"
        repeat with w in windows
        repeat with t in tabs of w
        try
        set r to %@
        if r is not "none" then return r
        on error
        end try
        end repeat
        end repeat
        return r
        """
        // Every tab costs a JavaScript run. While nothing is playing, the full search runs only every
        // fifth "state" poll; in between only the front tab is checked. Controls always search.
        stateTicks += 1
        let fullSearch = command != "state" || stateHasVideo || stateTicks % 5 == 1

        let source: String
        switch (browser.kind, fullSearch) {
        case (.safari, true):
            let call = "do JavaScript \"\(escaped)\" in t"
            source = "tell application \"Safari\"\n" + search.replacingOccurrences(of: "%@", with: call) + "\nend tell"
        case (.chromium, true):
            let call = "execute t javascript \"\(escaped)\""
            source = "tell application \"\(browser.name)\"\n" + search.replacingOccurrences(of: "%@", with: call) + "\nend tell"
        case (.safari, false):
            source = "tell application \"Safari\" to do JavaScript \"\(escaped)\" in current tab of front window"
        case (.chromium, false):
            source = "tell application \"\(browser.name)\" to tell active tab of front window to execute javascript \"\(escaped)\""
        }

        let completion: @MainActor (String) -> Void = { result in
            if command == "state" {
                stateHasVideo = !(result == "none" || result.hasPrefix("error") || result == "no-browser")
            }
            completion(result)
        }

        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", source]
            let stdout = Pipe()
            let stderr = Pipe()
            process.standardOutput = stdout
            process.standardError = stderr
            do {
                try process.run()
            } catch {
                deliver("error: \(error.localizedDescription)", completion)
                return
            }
            // A tab can block JavaScript (e.g. an alert()), which would hang osascript and stall every poll.
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) {
                if process.isRunning { process.terminate() }
            }
            let outData = stdout.fileHandleForReading.readDataToEndOfFile()
            let errData = stderr.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()

            let result: String
            if process.terminationStatus == 0 {
                result = String(decoding: outData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            } else {
                let message = String(decoding: errData, as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                result = "error: " + (message.isEmpty ? "osascript failed" : message)
            }
            deliver(result, completion)
        }
    }

    private static func deliver(_ text: String, _ completion: @escaping @MainActor (String) -> Void) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated { completion(text) }
        }
    }

    private static func script(for command: String) -> String {
        // Picks a real playback video: skips WebRTC streams (Meet, Zoom) and elements without a duration.
        // Prepended to every command so they all control the same element.
        let prelude = "function pickVideo(){return [].slice.call(document.querySelectorAll('video')).find(function(x){return !x.srcObject&&isFinite(x.duration)&&x.duration>0;})||null;}"
        return prelude + " " + body(for: command)
    }

    private static func body(for command: String) -> String {
        if command == "mute" {
            return #"(function(){var v=pickVideo();if(!v)return 'none';v.muted=!v.muted;return v.muted?'1':'0';})()"#
        }
        if command == "toggle" {
            return #"(function(){var v=pickVideo();if(!v)return 'none';if(v.paused){v.play();}else{v.pause();}return 'ok';})()"#
        }
        if command.hasPrefix("seek:"), let delta = Double(command.dropFirst(5)) {
            return #"(function(){var v=pickVideo();if(!v)return 'none';var t=v.currentTime+(\#(delta));v.currentTime=Math.max(0,isFinite(v.duration)?Math.min(v.duration,t):t);return 'ok';})()"#
        }
        // "state"
        // Thumbnail: YouTube's own frame image when on a watch page, else the video poster, else og:image.
        return #"(function(){var v=pickVideo();if(!v)return 'none';var m=document.querySelector("meta[property='og:image']");var id=(location.href.match(/[?&]v=([^&]+)/)||[])[1];var art=id?'https://i.ytimg.com/vi/'+id+'/hqdefault.jpg':(v.poster||(m?m.content:''));return [v.paused?'paused':'playing',v.currentTime,isFinite(v.duration)?v.duration:0,art,v.muted?'1':'0',document.title].join('|');})()"#
    }
}
