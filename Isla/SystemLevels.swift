import AppKit
import AudioToolbox
import Carbon.HIToolbox
import CoreAudio
import SwiftUI

/// What the volume / brightness bar at the notch shows.
struct LevelHUD: Equatable {
    enum Kind {
        case volume
        case brightness
    }

    var kind: Kind
    var value: Float
    var muted: Bool = false

    var symbol: String {
        switch kind {
        case .volume:
            if muted || value <= 0.001 { return "speaker.slash.fill" }
            if value < 0.34 { return "speaker.wave.1.fill" }
            if value < 0.67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        case .brightness:
            return value < 0.5 ? "sun.min.fill" : "sun.max.fill"
        }
    }
}

// MARK: - Output volume (Core Audio)

enum SystemAudio {
    private static var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    private static var muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute,
        mScope: kAudioDevicePropertyScopeOutput,
        mElement: kAudioObjectPropertyElementMain)

    private static func outputDevice() -> AudioDeviceID? {
        var device = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device)
        return status == noErr && device != 0 ? device : nil
    }

    /// Current volume and mute state, or nil if this output has no adjustable volume.
    static func current() -> (volume: Float, muted: Bool)? {
        guard let device = outputDevice(), AudioObjectHasProperty(device, &volumeAddress) else { return nil }
        var settable: DarwinBoolean = false
        guard AudioObjectIsPropertySettable(device, &volumeAddress, &settable) == noErr, settable.boolValue else { return nil }
        var volume = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(device, &volumeAddress, 0, nil, &size, &volume) == noErr else { return nil }
        var muted = UInt32(0)
        size = UInt32(MemoryLayout<UInt32>.size)
        if AudioObjectHasProperty(device, &muteAddress) {
            AudioObjectGetPropertyData(device, &muteAddress, 0, nil, &size, &muted)
        }
        return (volume, muted != 0)
    }

    private static func set(volume: Float) {
        guard let device = outputDevice() else { return }
        var value = Float32(min(max(volume, 0), 1))
        AudioObjectSetPropertyData(device, &volumeAddress, 0, nil, UInt32(MemoryLayout<Float32>.size), &value)
    }

    /// Diagnostics: silence the output for a test, returning whether it was already muted.
    static func muteForTest(_ muted: Bool) { set(muted: muted) }

    private static func set(muted: Bool) {
        guard let device = outputDevice(), AudioObjectHasProperty(device, &muteAddress) else { return }
        var value = UInt32(muted ? 1 : 0)
        AudioObjectSetPropertyData(device, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &value)
    }

    /// Applies a volume key press. Nil means the output can't be adjusted, so the key should
    /// go to macOS instead.
    static func apply(up: Bool?, fine: Bool) -> LevelHUD? {
        guard let state = current() else { return nil }
        guard let up else {
            set(muted: !state.muted)
            return LevelHUD(kind: .volume, value: state.volume, muted: !state.muted)
        }
        // Same steps as macOS: sixteenths, or quarter steps with Option-Shift held.
        let step: Float = fine ? 1.0 / 64.0 : 1.0 / 16.0
        let target = ((state.volume + (up ? step : -step)) / step).rounded() * step
        let clamped = min(max(target, 0), 1)
        set(volume: clamped)
        if state.muted, up { set(muted: false) }
        return LevelHUD(kind: .volume, value: clamped, muted: state.muted && !up)
    }
}

// MARK: - Built-in display brightness

/// The built-in screen's brightness, through the DisplayServices framework macOS itself uses.
/// If it isn't available, the brightness keys are left to macOS.
enum DisplayBrightness {
    private typealias Getter = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    private typealias Setter = @convention(c) (UInt32, Float) -> Int32

    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    private static let getter: Getter? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }
        .map { unsafeBitCast($0, to: Getter.self) }
    private static let setter: Setter? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }
        .map { unsafeBitCast($0, to: Setter.self) }

    private static func builtInDisplay() -> CGDirectDisplayID? {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else { return nil }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &displays, &count) == .success else { return nil }
        return displays.first { CGDisplayIsBuiltin($0) != 0 }
    }

    static func current() -> Float? {
        guard let getter, let display = builtInDisplay() else { return nil }
        var value: Float = 0
        return getter(display, &value) == 0 ? value : nil
    }

    static func apply(up: Bool, fine: Bool) -> LevelHUD? {
        guard let setter, let display = builtInDisplay(), let now = current() else { return nil }
        let step: Float = fine ? 1.0 / 64.0 : 1.0 / 16.0
        let target = min(max(((now + (up ? step : -step)) / step).rounded() * step, 0), 1)
        guard setter(display, target) == 0 else { return nil }
        return LevelHUD(kind: .brightness, value: target)
    }
}

// MARK: - Paste

enum Paster {
    /// Sends Command-V to whatever app has the keyboard. Needs Accessibility permission.
    static func pasteIntoFrontApp() {
        guard AXIsProcessTrusted() else { return }
        let source = CGEventSource(stateID: .combinedSessionState)
        let down = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: true)
        let up = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(kVK_ANSI_V), keyDown: false)
        down?.flags = .maskCommand
        up?.flags = .maskCommand
        down?.post(tap: .cghidEventTap)
        up?.post(tap: .cghidEventTap)
    }
}

// MARK: - The bar

struct LevelRow: View {
    let level: LevelHUD

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: level.symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 20)
                .contentTransition(.symbolEffect(.replace))
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.white.opacity(0.18))
                    Capsule()
                        .fill(level.muted ? Color.white.opacity(0.35) : Color.white)
                        .frame(width: max(0, geo.size.width * CGFloat(level.value)))
                }
            }
            .frame(height: 6)
            Text(level.muted ? "Muted" : "\(Int((level.value * 100).rounded()))")
                .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 40, alignment: .trailing)
        }
        .animation(.spring(response: 0.25, dampingFraction: 0.85), value: level.value)
    }
}
