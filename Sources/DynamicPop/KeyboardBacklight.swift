import SwiftUI
import AppKit
import ObjectiveC

/// Keyboard backlight level, through the private CoreBrightness framework (no public API exists for it).
/// Works on MacBooks with a keyboard backlight. The app is not meant for the App Store because of this.
enum KeyboardBacklight {
    private static let keyboardID: UInt64 = 1

    private typealias GetFn = @convention(c) (AnyObject, Selector, UInt64) -> Float
    private typealias SetFn = @convention(c) (AnyObject, Selector, Float, UInt64) -> Void

    private static let client: NSObject? = {
        _ = dlopen("/System/Library/PrivateFrameworks/CoreBrightness.framework/CoreBrightness", RTLD_NOW)
        guard let cls = NSClassFromString("KeyboardBrightnessClient") as? NSObject.Type else { return nil }
        return cls.init()
    }()

    private static let objcMsgSend = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "objc_msgSend")

    /// Current level from 0 to 1, or nil when there is no keyboard backlight.
    static func level() -> Float? {
        guard let client, let fn = objcMsgSend else { return nil }
        let get = unsafeBitCast(fn, to: GetFn.self)
        let value = get(client, NSSelectorFromString("brightnessForKeyboard:"), keyboardID)
        return value >= 0 ? value : nil
    }

    static func set(_ value: Float) {
        guard let client, let fn = objcMsgSend else { return }
        let set = unsafeBitCast(fn, to: SetFn.self)
        set(client, NSSelectorFromString("setBrightness:forKeyboard:"), max(0, min(1, value)), keyboardID)
    }
}

/// Button in the monitor row: turns the keyboard backlight on or off. Reads the level each time it is drawn,
/// so it follows changes made with the keyboard keys too. No @State: the toolchain here has no SwiftUI macros.
struct KeyboardBacklightButton: View {
    var body: some View {
        let level = KeyboardBacklight.level()
        let on = (level ?? 0) > 0
        Button {
            let next: Float = (KeyboardBacklight.level() ?? 0) > 0 ? 0 : 1
            KeyboardBacklight.set(next)
        } label: {
            HStack(spacing: 8) {
                Image(systemName: on ? "keyboard.fill" : "keyboard")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(on ? Theme.accent : .white.opacity(0.7))
                    .frame(width: 34, height: 34)
                    .background(Circle().fill(.white.opacity(on ? 0.16 : 0.08)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Keyboard")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(level == nil ? "Not available" : (on ? "Backlight On" : "Backlight Off"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(on ? Theme.accent : .white.opacity(0.5))
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(level == nil)
        .help("Keyboard backlight")
    }
}
