import AppKit
import SwiftUI

/// UserDefaults keys shared by the settings window and the notch.
enum Prefs {
    static let hoverToOpen = "hoverToOpen"
    static let hiddenMode = "hiddenMode"
    static let hiddenKeepControls = "hiddenKeepControls"
    static let hoverDelay = "hoverDelay"
    static let haptics = "haptics"
    static let trackPeek = "trackPeek"
    static let visualizer = "visualizer"
    static let artworkTint = "artworkTint"
    static let batteryAlerts = "batteryAlerts"
    static let weatherCity = "weatherCity"
    static let bookFolder = "bookFolder"
    static let lastBook = "lastBook"
    static let bookStates = "bookStates"
    static let bookHidden = "bookHidden"
    static let bookRemoved = "bookRemoved"
    static let bookCollapsed = "bookCollapsed"
    static let spotifyUsed = "spotifyUsed"
    static let lastSource = "lastSource"
    static let levelHUD = "levelHUD"
    static let reminders = "reminders"
    static let focusLog = "focusLog"
    static let focusTotals = "focusTotals"
    static let distractionGuard = "distractionGuard"
    static let distractingSites = "distractingSites"
    static let distractingApps = "distractingApps"
    static let captureVault = "captureVault"
    static let captureNote = "captureNote"
    static let captureCalendar = "captureCalendar"
    static let captureCalendarID = "captureCalendarID"
    static let focusDoNotDisturb = "focusDoNotDisturb"
    static let focusAudio = "focusAudio"
    static let eventCountdown = "eventCountdown"
    static let downloadIndicator = "downloadIndicator"
    static let weatherFahrenheit = "weatherFahrenheit"
    /// Shows the Apps tab with read-only status cards. Off by default.
    static let appCards = "appCards"
    /// Developer overrides for trying the card fixtures; no Settings UI. See README.
    static let appCardFolder = "appCardFolder"
    static let appCardClock = "appCardClock"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            hoverToOpen: true,
            hoverDelay: 0.22,
            haptics: true,
            trackPeek: true,
            visualizer: true,
            artworkTint: true,
            batteryAlerts: true,
            weatherCity: "",
            focusDoNotDisturb: true,
            levelHUD: true,
            focusLog: true,
            distractionGuard: true,
            distractingSites: "youtube.com, reddit.com, instagram.com, tiktok.com, x.com, twitter.com, netflix.com, twitch.tv",
            distractingApps: "Discord",
            captureCalendar: true,
            hiddenKeepControls: true,
            focusAudio: "none",
            eventCountdown: true,
            downloadIndicator: true,
            weatherFahrenheit: systemPrefersFahrenheit,
            appCards: false,
        ])
    }

    /// Follows the temperature unit chosen in System Settings, which can differ from the region's default.
    private static var systemPrefersFahrenheit: Bool {
        if let unit = UserDefaults.standard.string(forKey: "AppleTemperatureUnit") {
            return unit.lowercased().hasPrefix("f")
        }
        return UnitTemperature(forLocale: .current) == .fahrenheit
    }

    static func bool(_ key: String) -> Bool { UserDefaults.standard.bool(forKey: key) }
    static func double(_ key: String) -> Double { UserDefaults.standard.double(forKey: key) }
}

enum Haptics {
    static func tap() {
        guard Prefs.bool(Prefs.haptics) else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
    }

    static func thud() {
        guard Prefs.bool(Prefs.haptics) else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .now)
    }
}

/// Press feedback used by every control inside the island.
struct IslandButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.84 : 1)
            .opacity(configuration.isPressed ? 0.65 : 1)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
    }
}

func formatClock(_ seconds: Double) -> String {
    guard seconds.isFinite, seconds >= 0 else { return "0:00" }
    let total = Int(seconds.rounded(.down))
    let h = total / 3600
    let m = (total % 3600) / 60
    let s = total % 60
    if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
    return String(format: "%d:%02d", m, s)
}

enum ArtworkColor {
    /// A bright accent pulled from the artwork, weighted toward its saturated pixels.
    static func accent(from image: NSImage) -> Color {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return .white }
        let w = 16
        let h = 16
        guard let ctx = CGContext(
            data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .white }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        guard let raw = ctx.data else { return .white }
        let px = raw.bindMemory(to: UInt8.self, capacity: w * h * 4)

        var r = 0.0, g = 0.0, b = 0.0, total = 0.0
        for i in 0..<(w * h) {
            let pr = Double(px[i * 4]) / 255
            let pg = Double(px[i * 4 + 1]) / 255
            let pb = Double(px[i * 4 + 2]) / 255
            let mx = max(pr, pg, pb)
            let mn = min(pr, pg, pb)
            let sat = mx > 0 ? (mx - mn) / mx : 0
            let weight = 0.04 + sat * mx
            r += pr * weight
            g += pg * weight
            b += pb * weight
            total += weight
        }
        guard total > 0 else { return .white }
        let avg = NSColor(srgbRed: CGFloat(r / total), green: CGFloat(g / total), blue: CGFloat(b / total), alpha: 1)
        var hue: CGFloat = 0, sat: CGFloat = 0, bri: CGFloat = 0, alpha: CGFloat = 0
        avg.getHue(&hue, saturation: &sat, brightness: &bri, alpha: &alpha)
        if sat < 0.08 { return .white }
        return Color(hue: Double(hue), saturation: Double(min(max(sat, 0.35), 0.8)), brightness: Double(max(bri, 0.9)))
    }
}

/// A single line of text that slides sideways while the pointer rests on it, when it is too
/// long to fit. Text that fits never moves.
struct MarqueeText: View {
    var text: String
    var font: Font
    var color: Color

    @State private var textWidth: CGFloat = 0
    @State private var boxWidth: CGFloat = 0
    @State private var hovering = false

    private var overflow: CGFloat { max(0, textWidth - boxWidth) }
    private var sliding: Bool { hovering && overflow > 1 }

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(maxWidth: .infinity, alignment: .leading)
            .opacity(sliding ? 0 : 1)
            .background(GeometryReader { geo in
                Color.clear
                    .onAppear { boxWidth = geo.size.width }
                    .onChange(of: geo.size.width) { _, width in boxWidth = width }
            })
            .overlay(alignment: .leading) {
                Text(text)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .fixedSize()
                    .background(GeometryReader { geo in
                        Color.clear
                            .onAppear { textWidth = geo.size.width }
                            .onChange(of: geo.size.width) { _, width in textWidth = width }
                    })
                    .offset(x: sliding ? -overflow - 6 : 0)
                    .animation(
                        sliding
                            ? .linear(duration: max(1.2, Double(overflow) / 32)).delay(0.35).repeatForever(autoreverses: true)
                            : .easeOut(duration: 0.25),
                        value: sliding)
                    .opacity(sliding ? 1 : 0)
            }
            .clipped()
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
    }
}
