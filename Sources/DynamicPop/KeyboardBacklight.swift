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

/// Keeps the backlight state for the ring. Re-reads it every few seconds, so changes made with the keyboard keys show too.
final class BacklightModel: ObservableObject {
    static let shared = BacklightModel()

    @Published private(set) var on = false
    @Published private(set) var available = false
    private var timer: Timer?

    private init() {
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func refresh() {
        let level = KeyboardBacklight.level()
        available = level != nil
        on = (level ?? 0) > 0
    }

    func toggle() {
        guard available else { return }
        let next = !on
        KeyboardBacklight.set(next ? 1 : 0)
        on = next
    }
}

/// Ring in the monitor row with the keyboard icon in the middle. Green and full when the backlight is on,
/// empty and dim when it is off. Tapping it toggles the backlight; the ring animates between the two.
struct KeyboardBacklightButton: View {
    @ObservedObject private var model = BacklightModel.shared

    var body: some View {
        Button {
            model.toggle()
        } label: {
            VStack(spacing: 4) {
            ZStack {
                Circle().stroke(.white.opacity(0.12), lineWidth: 5)
                Circle()
                    .trim(from: 0, to: model.on ? 1 : 0)
                    .stroke(Theme.accent, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .animation(.easeInOut(duration: 0.6), value: model.on)
                Image(systemName: model.on ? "keyboard.fill" : "keyboard")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(model.on ? Theme.accent : .white.opacity(0.45))
                    .animation(.easeInOut(duration: 0.3), value: model.on)
            }
            .frame(width: 46, height: 46)
            Text("Backlight")
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(.white.opacity(0.7))
                .lineLimit(1)
                .fixedSize()
            }
        }
        .buttonStyle(.plain)
        .disabled(!model.available)
        .help("Keyboard backlight")
    }
}
