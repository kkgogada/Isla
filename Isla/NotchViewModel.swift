import AppKit
import Combine
import SwiftUI

enum NotchState {
    case closed
    case open
}

enum NotchTab: String, CaseIterable {
    case home
    case spotify
    case books
    case clipboard
    /// Read-only status cards from other apps (Project APEX). Shown only when turned on in Settings.
    case apps

    var symbol: String {
        switch self {
        case .home: return "house.fill"
        case .spotify: return "music.note.list"
        case .books: return "book.fill"
        case .clipboard: return "doc.on.clipboard.fill"
        case .apps: return "square.grid.2x2.fill"
        }
    }

    var title: String {
        switch self {
        case .home: return "Home"
        case .spotify: return "Spotify"
        case .books: return "Audiobooks"
        case .clipboard: return "Clipboard"
        case .apps: return "Apps"
        }
    }

    /// Home and the players sit left of the notch; the clipboard sits just right of it.
    static let listening: [NotchTab] = [.home, .spotify, .books]
    static let tools: [NotchTab] = [.clipboard]

    /// The tabs right of the notch, with Apps when it is turned on.
    static func tools(showApps: Bool) -> [NotchTab] { showApps ? tools + [.apps] : tools }

    var openSize: CGSize {
        switch self {
        case .home, .apps: return CGSize(width: 740, height: 236)
        case .books, .clipboard: return CGSize(width: 740, height: 300)
        case .spotify: return CGSize(width: 920, height: 600)
        }
    }
}

/// Something on the Home tab's player card.
enum PlayerSource: Equatable {
    /// Whatever other app macOS reports as playing (a browser, Music, …).
    case system
    case spotify
    case books
}

/// A short banner that drops out of the collapsed island (track change, charger, timer).
struct SneakContent: Equatable {
    let id = UUID()
    var symbol: String
    var title: String
    var subtitle: String?
    var tint: Color
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    static func == (lhs: SneakContent, rhs: SneakContent) -> Bool { lhs.id == rhs.id }
}

final class NotchViewModel: ObservableObject {
    /// The transparent window the island animates inside.
    static let canvasSize = CGSize(width: 1040, height: 700)
    static let spring = Animation.spring(response: 0.42, dampingFraction: 0.78)
    static let bounce = Animation.spring(response: 0.32, dampingFraction: 0.62)

    @Published private(set) var state: NotchState = .closed
    @Published private(set) var isHovering = false
    @Published var tab: NotchTab = .home
    @Published private(set) var sneak: SneakContent?
    @Published private(set) var deviceBanner: ConnectedDevice?
    @Published private(set) var level: LevelHUD?
    /// The one-line capture field is showing.
    @Published private(set) var capturing = false
    /// A full-screen app is in front: nothing drops out of the island unless you go to it.
    @Published var suppressed = false
    /// Hidden mode: the island shows nothing and reacts to nothing until the notch is double-clicked.
    @Published var hidden = Prefs.bool(Prefs.hiddenMode) {
        didSet {
            guard hidden != oldValue else { return }
            UserDefaults.standard.set(hidden, forKey: Prefs.hiddenMode)
            if hidden {
                sneakWork?.cancel()
                bannerWork?.cancel()
                levelWork?.cancel()
                sneak = nil
                deviceBanner = nil
                level = nil
            }
        }
    }
    /// Lets the result of something you just did yourself (a quick capture) show even in hidden mode.
    private var bypassQuiet = false
    @Published private var chosenSource: PlayerSource?
    /// Size of the hardware notch (or of the stand-in pill on displays without one).
    @Published var notchSize = CGSize(width: 190, height: 32)
    @Published var hasPhysicalNotch = true

    let media: NowPlayingService
    let timer: TimerService
    let battery: BatteryService
    let calendar: CalendarService
    let weather: WeatherService
    let audiobooks: AudiobookService
    let spotify: WebPlayer
    let clipboard: ClipboardStore
    let downloads: DownloadWatcher
    let appCards = AppCardStore()
    let capture: CaptureService
    let focus: FocusService

    var showSettings: () -> Void = {}
    /// Set by the app: turns a captured line with a time into a reminder.
    var addReminder: ((String, Date) -> IslaReminder)?
    var removeReminder: ((IslaReminder) -> Void)?
    /// True while the island has keyboard focus (typing in the web player), which keeps it open.
    var holdOpen: () -> Bool = { false }

    private var openWork: DispatchWorkItem?
    private var closeWork: DispatchWorkItem?
    private var sneakWork: DispatchWorkItem?
    private var bag = Set<AnyCancellable>()

    init(media: NowPlayingService, timer: TimerService, battery: BatteryService, calendar: CalendarService, weather: WeatherService,
         audiobooks: AudiobookService, spotify: WebPlayer, clipboard: ClipboardStore,
         downloads: DownloadWatcher, capture: CaptureService, focus: FocusService) {
        self.media = media
        self.timer = timer
        self.battery = battery
        self.calendar = calendar
        self.weather = weather
        self.audiobooks = audiobooks
        self.spotify = spotify
        self.clipboard = clipboard
        self.downloads = downloads
        self.capture = capture
        self.focus = focus

        // The collapsed island's size depends on these, so their changes must redraw it.
        downloads.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)
        calendar.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &bag)

        // The Home card follows whichever source most recently started playing.
        media.$isPlaying.removeDuplicates().sink { [weak self] playing in
            // macOS reports Isla's own audio a moment before it says whose it is; that isn't another app.
            guard let self, playing, !self.systemIsIsla,
                  !self.audiobooks.isPlaying, !self.spotify.isPlaying else { return }
            self.chosenSource = .system
        }.store(in: &bag)
        audiobooks.$isPlaying.removeDuplicates().sink { [weak self] playing in
            if playing { self?.chosenSource = .books }
        }.store(in: &bag)
        spotify.$isPlaying.removeDuplicates().sink { [weak self] playing in
            if playing { self?.chosenSource = .spotify }
        }.store(in: &bag)
    }

    // MARK: Sources

    /// True when the system-wide Now Playing entry is Isla's own audio (already shown as its own source).
    private var systemIsIsla: Bool { NowPlayingService.isIsla(media.bundleID) }

    var sources: [PlayerSource] {
        var list: [PlayerSource] = []
        if spotify.hasTrack { list.append(.spotify) }
        if audiobooks.current != nil { list.append(.books) }
        if media.hasTrack, !systemIsIsla { list.append(.system) }
        return list
    }

    var activeSource: PlayerSource? {
        let list = sources
        if let chosenSource, list.contains(chosenSource) { return chosenSource }
        return list.first
    }

    /// Steps to the next (+1) or previous (-1) source; returns false at either end.
    @discardableResult
    func stepSource(_ direction: Int) -> Bool {
        let list = sources
        guard list.count > 1, let active = activeSource, let index = list.firstIndex(of: active) else { return false }
        let target = index + direction
        guard list.indices.contains(target) else { return false }
        withAnimation(NotchViewModel.spring) { chosenSource = list[target] }
        Haptics.tap()
        return true
    }

    // MARK: Geometry

    /// Isla's own players count on their own word; macOS's report of them can lag or go missing.
    var showsMusic: Bool {
        media.showInIsland || spotify.isPlaying || audiobooks.isPlaying
    }

    /// Which of Isla's own players the closed notch should show, if the audio is Isla's.
    private var closedSource: PlayerSource? {
        if spotify.isPlaying { return .spotify }
        if audiobooks.isPlaying { return .books }
        guard systemIsIsla, let active = activeSource, active != .system else { return nil }
        return active
    }

    /// Artwork beside the closed notch. Isla's own players supply theirs directly; what macOS
    /// reports for Isla can lag behind or show the other player.
    var closedArtwork: NSImage? {
        switch closedSource {
        case .spotify: return spotify.artwork ?? media.artwork
        case .books: return audiobooks.current?.artwork ?? media.artwork
        default: return media.artwork
        }
    }

    var closedAccent: Color {
        closedSource == .spotify && spotify.artwork != nil ? spotify.accent : media.accent
    }

    var closedPlaying: Bool { spotify.isPlaying || audiobooks.isPlaying || media.isPlaying }
    /// A timed event starting within the next quarter of an hour.
    var upcomingEvent: DayEvent? {
        guard Prefs.bool(Prefs.eventCountdown) else { return nil }
        return calendar.upcoming(within: 15)
    }

    var showsDownload: Bool { downloads.isActive && Prefs.bool(Prefs.downloadIndicator) }

    var hasActivity: Bool {
        guard !suppressed, !hidden else { return false }
        return showsMusic || timer.isRunning || upcomingEvent != nil || showsDownload
    }
    var earWidth: CGFloat { notchSize.height + 12 }

    var closedSize: CGSize {
        var width = notchSize.width
        var height = notchSize.height
        if hasActivity { width += earWidth * 2 }
        if capturing {
            width = max(width, notchSize.width + earWidth * 2 + 200)
            height += 50
        } else if deviceBanner != nil {
            width = max(width, notchSize.width + earWidth * 2 + 110)
            height += 92
        } else if level != nil {
            width = max(width, notchSize.width + earWidth * 2 + 120)
            height += 30
        } else if sneak != nil {
            width = max(width, notchSize.width + earWidth * 2 + 36)
            height += 34
        }
        if isHovering, !hidden {
            width += 12
            height += 4
        }
        return CGSize(width: width, height: height)
    }

    var currentSize: CGSize { state == .open ? tab.openSize : closedSize }

    var topRadius: CGFloat { state == .open ? 14 : 6 }

    var bottomRadius: CGFloat {
        if state == .open { return 32 }
        if capturing { return 22 }
        if deviceBanner != nil { return 28 }
        if level != nil { return 18 }
        return sneak != nil ? 20 : (hasPhysicalNotch ? 11 : notchSize.height / 2)
    }

    // MARK: Open / close

    func open(tab: NotchTab? = nil) {
        openWork?.cancel()
        closeWork?.cancel()
        sneakWork?.cancel()
        guard state != .open || tab != nil else { return }
        let wasClosed = state == .closed
        withAnimation(NotchViewModel.spring) {
            if let tab { self.tab = tab }
            state = .open
            sneak = nil
            deviceBanner = nil
            capturing = false
        }
        if wasClosed {
            Haptics.thud()
            calendar.refresh()
            weather.refresh()
        }
    }

    func close() {
        openWork?.cancel()
        closeWork?.cancel()
        guard state == .open else { return }
        withAnimation(NotchViewModel.spring) { state = .closed }
    }

    func toggle() {
        if state == .open { close() } else { open() }
    }

    // MARK: Pointer

    func pointerEntered(draggingFiles: Bool) {
        closeWork?.cancel()
        guard !isHovering else { return }
        if hidden, state == .closed {
            // Hidden: no bounce, no haptic, no opening. Only a double-click opens it.
            isHovering = true
            return
        }
        withAnimation(NotchViewModel.bounce) { isHovering = true }
        guard state == .closed, !capturing else { return }

        // Dragging something across the notch doesn't open it.
        if draggingFiles { return }
        Haptics.tap()
        guard Prefs.bool(Prefs.hoverToOpen) else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isHovering, self.state == .closed else { return }
            self.open()
        }
        openWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.05, Prefs.double(Prefs.hoverDelay)), execute: work)
    }

    func pointerExited() {
        openWork?.cancel()
        guard isHovering else { return }
        withAnimation(NotchViewModel.spring) { isHovering = false }
        guard state == .open else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isHovering, !self.holdOpen() else { return }
            self.close()
        }
        closeWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: work)
    }

    // MARK: Banners

    // MARK: Quick capture

    func beginCapture() {
        openWork?.cancel()
        sneakWork?.cancel()
        bannerWork?.cancel()
        withAnimation(NotchViewModel.bounce) {
            state = .closed
            sneak = nil
            deviceBanner = nil
            capturing = true
        }
    }

    func endCapture(saving text: String?) {
        guard capturing else { return }
        withAnimation(NotchViewModel.spring) { capturing = false }
        guard let text else { return }
        bypassQuiet = true
        defer { bypassQuiet = false }
        // Every capture goes to Obsidian. One with a time or date also goes on the calendar,
        // and one with a clock time comes back in the notch as a reminder too.
        let problem = capture.save(text)
        var reminder: IslaReminder?
        if let found = ReminderService.parse(text), let addReminder {
            reminder = addReminder(found.text, found.due)
        }
        if Prefs.bool(Prefs.captureCalendar), let time = CaptureTime.parse(text) {
            let notes = "Added from Isla quick capture: \(text)"
            let result = calendar.addEvent(time, notes: notes)
            let wasSuppressed = suppressed
            suppressed = false
            switch result {
            case .success(let id):
                showSneak(SneakContent(
                    symbol: "calendar.badge.plus",
                    title: problem.map { "Added to Calendar · \(time.label) · \($0)" } ?? "Saved · Calendar \(time.label)",
                    subtitle: time.title, tint: problem == nil ? .green : .orange,
                    actionTitle: "Undo",
                    action: { [weak self] in
                        self?.calendar.removeEvent(id: id)
                        if let reminder { self?.removeReminder?(reminder) }
                    }), duration: 5)
            case .failure(let error):
                showSneak(SneakContent(
                    symbol: "exclamationmark.triangle.fill",
                    title: problem ?? "Saved · \(error.message)", subtitle: time.title, tint: .orange))
            }
            suppressed = wasSuppressed
            return
        }
        if let reminder {
            let wasSuppressed = suppressed
            suppressed = false
            let when = Calendar.current.isDateInToday(reminder.due)
                ? reminder.due.formatted(date: .omitted, time: .shortened)
                : reminder.due.formatted(.dateTime.weekday(.abbreviated).hour().minute())
            showSneak(SneakContent(symbol: "bell.fill", title: "Saved · Reminder \(when)", subtitle: reminder.text, tint: .yellow))
            suppressed = wasSuppressed
            return
        }
        let wasSuppressed = suppressed
        suppressed = false
        showSneak(SneakContent(
            symbol: problem == nil ? "checkmark.circle.fill" : "exclamationmark.triangle.fill",
            title: problem ?? "Saved to Obsidian", subtitle: problem == nil ? capture.noteName : nil,
            tint: problem == nil ? .green : .yellow))
        suppressed = wasSuppressed
    }

    private var bannerWork: DispatchWorkItem?

    /// The large connection banner (earbuds with per-bud battery, keyboards, speakers…).
    func showDevice(_ device: ConnectedDevice, duration: TimeInterval = 5) {
        guard state == .closed, !capturing, !suppressed, !hidden else { return }
        bannerWork?.cancel()
        sneakWork?.cancel()
        withAnimation(NotchViewModel.bounce) {
            sneak = nil
            deviceBanner = device
        }
        Haptics.thud()
        let work = DispatchWorkItem { [weak self] in
            withAnimation(NotchViewModel.spring) { self?.deviceBanner = nil }
        }
        bannerWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
    }

    /// Fills in battery levels on a banner that is already showing.
    func updateDevice(_ device: ConnectedDevice) {
        guard let current = deviceBanner, current.address == device.address else { return }
        withAnimation(.easeOut(duration: 0.6)) { deviceBanner = device }
    }

    private var levelWork: DispatchWorkItem?

    /// The volume / brightness bar. Shown even over a full-screen app, since you asked for it.
    func showLevel(_ value: LevelHUD) {
        guard state == .closed, !capturing, deviceBanner == nil, !hidden else { return }
        levelWork?.cancel()
        if level == nil {
            withAnimation(NotchViewModel.bounce) { level = value }
        } else {
            level = value
        }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(NotchViewModel.spring) { self?.level = nil }
        }
        levelWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4, execute: work)
    }

    /// Returns false if the banner couldn't be shown right now (island open, or busy).
    @discardableResult
    func showSneak(_ content: SneakContent, duration: TimeInterval = 2.6, evenInFullScreen: Bool = false) -> Bool {
        guard state == .closed, deviceBanner == nil, !capturing,
              bypassQuiet || (!hidden && (evenInFullScreen || !suppressed)) else { return false }
        sneakWork?.cancel()
        withAnimation(NotchViewModel.spring) { sneak = content }
        let work = DispatchWorkItem { [weak self] in
            withAnimation(NotchViewModel.spring) { self?.sneak = nil }
        }
        sneakWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + duration, execute: work)
        return true
    }
}
