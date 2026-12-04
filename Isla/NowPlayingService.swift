import AppKit
import Combine
import SwiftUI

/// System-wide Now Playing (Spotify, Apple Music, browsers, anything that shows up in
/// Control Center), read through the bundled mediaremote-adapter. The adapter runs inside
/// /usr/bin/perl, which macOS still allows to talk to MediaRemote on 15.4 and later.
final class NowPlayingService: ObservableObject {
    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var artwork: NSImage?
    @Published private(set) var accent: Color = .white
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var bundleID: String?
    @Published private(set) var appIcon: NSImage?
    @Published private(set) var appName: String?
    @Published private(set) var shuffleMode = 1
    @Published private(set) var repeatMode = 1
    /// Whether the collapsed island should show the music activity.
    @Published private(set) var showInIsland = false
    @Published private(set) var adapterMissing = false

    /// Called when the artwork is clicked while Isla itself is the app that is playing.
    var openSelf: () -> Void = {}

    /// Fires when a different track starts.
    let trackChanged = PassthroughSubject<Void, Never>()

    var hasTrack: Bool { !title.isEmpty }

    private var elapsedBase: Double = 0
    private var elapsedStamp = Date()
    private var rate: Double = 1

    private var process: Process?
    private var stopped = false
    private var buffer = Data()
    private var state: [String: Any] = [:]
    private var decodedArtwork: NSImage?
    private var decodedAccent: Color = .white
    private let parseQueue = DispatchQueue(label: "isla.nowplaying.parse")
    private let commandQueue = DispatchQueue(label: "isla.nowplaying.command")
    private var hideWork: DispatchWorkItem?

    private var scriptPath: String? { Bundle.main.path(forResource: "mediaremote-adapter", ofType: "pl") }
    private var libraryPath: String? { Bundle.main.path(forResource: "MediaRemoteAdapter", ofType: "dylib") }

    // MARK: Lifecycle

    func start() {
        guard let script = scriptPath, let lib = libraryPath else {
            adapterMissing = true
            return
        }
        stopped = false
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        p.arguments = [script, lib, "stream", "--micros", "--debounce=60"]
        let pipe = Pipe()
        p.standardOutput = pipe
        if Diagnostics.isEnabled {
            let errors = Pipe()
            p.standardError = errors
            errors.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                if data.isEmpty {
                    handle.readabilityHandler = nil
                } else {
                    Diagnostics.note("adapter stderr: \(String(decoding: data.prefix(400), as: UTF8.self))")
                }
            }
        } else {
            p.standardError = FileHandle.nullDevice
        }
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            self.parseQueue.async { self.consume(data) }
        }
        p.terminationHandler = { [weak self] finished in
            Diagnostics.note("adapter stream exited with status \(finished.terminationStatus)")
            pipe.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard let self, !self.stopped else { return }
                self.parseQueue.async {
                    self.buffer.removeAll()
                    self.state.removeAll()
                }
                self.start()
            }
        }
        do {
            try p.run()
            process = p
            Diagnostics.note("adapter stream started, pid \(p.processIdentifier)")
        } catch {
            Diagnostics.note("adapter failed to launch: \(error)")
            adapterMissing = true
        }
    }

    func stop() {
        stopped = true
        process?.terminate()
        process = nil
    }

    // MARK: Stream parsing (parseQueue)

    private func consume(_ data: Data) {
        buffer.append(data)
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = buffer.subdata(in: buffer.startIndex..<newline)
            buffer.removeSubrange(buffer.startIndex...newline)
            if !line.isEmpty { handle(line: line) }
        }
    }

    private func handle(line: Data) {
        guard
            let object = try? JSONSerialization.jsonObject(with: line),
            let root = object as? [String: Any],
            let payload = root["payload"] as? [String: Any]
        else { return }
        let isDiff = (root["diff"] as? Bool) ?? false
        if payload.keys.contains("playing") || payload.keys.contains("bundleIdentifier") {
            Diagnostics.note("adapter: playing=\(String(describing: payload["playing"])) app=\(String(describing: payload["bundleIdentifier"]))")
        }

        if !isDiff { state.removeAll() }
        for (key, value) in payload {
            if value is NSNull { state[key] = nil } else { state[key] = value }
        }

        if payload.keys.contains("artworkData") || !isDiff {
            if let base64 = state["artworkData"] as? String,
               let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
               let image = NSImage(data: data) {
                decodedArtwork = image
                decodedAccent = ArtworkColor.accent(from: image)
            } else {
                decodedArtwork = nil
                decodedAccent = .white
            }
        }

        func number(_ key: String) -> Double? { (state[key] as? NSNumber)?.doubleValue }

        let snapshot = Snapshot(
            title: state["title"] as? String ?? "",
            artist: state["artist"] as? String ?? "",
            album: state["album"] as? String ?? "",
            playing: (state["playing"] as? Bool) ?? false,
            duration: (number("durationMicros") ?? 0) / 1_000_000,
            elapsed: (number("elapsedTimeMicros") ?? 0) / 1_000_000,
            stamp: number("timestampEpochMicros").map { Date(timeIntervalSince1970: $0 / 1_000_000) },
            rate: number("playbackRate") ?? 1,
            bundleID: (state["parentApplicationBundleIdentifier"] as? String) ?? (state["bundleIdentifier"] as? String),
            shuffle: Int(number("shuffleMode") ?? 1),
            repeatMode: Int(number("repeatMode") ?? 1),
            artwork: decodedArtwork,
            accent: decodedAccent
        )
        DispatchQueue.main.async { [weak self] in self?.apply(snapshot) }
    }

    private struct Snapshot {
        var title: String
        var artist: String
        var album: String
        var playing: Bool
        var duration: Double
        var elapsed: Double
        var stamp: Date?
        var rate: Double
        var bundleID: String?
        var shuffle: Int
        var repeatMode: Int
        var artwork: NSImage?
        var accent: Color
    }

    // MARK: State (main thread)

    private func apply(_ s: Snapshot) {
        let isNewTrack = !s.title.isEmpty && (s.title != title || s.artist != artist)

        if title != s.title { title = s.title }
        if artist != s.artist { artist = s.artist }
        if album != s.album { album = s.album }
        if isPlaying != s.playing { isPlaying = s.playing }
        if duration != s.duration { duration = s.duration }
        if shuffleMode != s.shuffle { shuffleMode = s.shuffle }
        if repeatMode != s.repeatMode { repeatMode = s.repeatMode }
        if artwork !== s.artwork {
            artwork = s.artwork
            accent = s.accent
        }
        elapsedBase = s.elapsed
        elapsedStamp = s.stamp ?? Date()
        rate = s.rate > 0 ? s.rate : 1

        if bundleID != s.bundleID {
            bundleID = s.bundleID
            if let id = s.bundleID, let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                appIcon = NSWorkspace.shared.icon(forFile: url.path)
                appName = FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
            } else {
                appIcon = nil
                appName = nil
            }
        }

        updateIslandVisibility()
        if isNewTrack && s.playing { trackChanged.send() }
        updateTabTracking()
    }

    private func updateIslandVisibility() {
        if !hasTrack {
            hideWork?.cancel()
            hideWork = nil
            if showInIsland { showInIsland = false }
        } else if isPlaying {
            hideWork?.cancel()
            hideWork = nil
            if !showInIsland { showInIsland = true }
        } else if showInIsland, hideWork == nil {
            // Keep a paused track around for a while, then step out of the way.
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hideWork = nil
                if !self.isPlaying { self.showInIsland = false }
            }
            hideWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 45, execute: work)
        }
    }

    /// Playback position right now, extrapolated from the last report.
    func elapsed(at date: Date = Date()) -> Double {
        var value = elapsedBase
        if isPlaying { value += date.timeIntervalSince(elapsedStamp) * rate }
        value = max(value, 0)
        return duration > 0 ? min(value, duration) : value
    }

    // MARK: Commands

    private func run(_ arguments: [String]) {
        guard let script = scriptPath, let lib = libraryPath else { return }
        Diagnostics.note("media: command \(arguments.joined(separator: " "))")
        commandQueue.async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
            p.arguments = [script, lib] + arguments
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do {
                try p.run()
                p.waitUntilExit()
            } catch {}
        }
    }

    func togglePlayPause() {
        let position = elapsed()
        run(["send", "2"])
        elapsedBase = position
        elapsedStamp = Date()
        isPlaying.toggle()
        updateIslandVisibility()
    }

    /// Whether a bundle id is Isla's own audio. The Spotify page's sound is briefly reported under
    /// WebKit's helper process before macOS attributes it to Isla.
    static func isIsla(_ id: String?) -> Bool {
        guard let id else { return false }
        return id == Bundle.main.bundleIdentifier || id.hasPrefix("com.apple.WebKit.")
    }

    /// Diagnostics: send a raw command (0 play, 1 pause, 2 toggle) to whichever app macOS has as Now Playing.
    func sendRaw(_ command: String) { run(["send", command]) }

    /// Pauses whatever app macOS reports as playing (kMRPause).
    func pause() {
        guard isPlaying else { return }
        let position = elapsed()
        run(["send", "1"])
        elapsedBase = position
        elapsedStamp = Date()
        isPlaying = false
        updateIslandVisibility()
    }

    func next() { run(["send", "4"]) }

    func previous() { run(["send", "5"]) }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        run(["seek", String(Int(clamped * 1_000_000))])
        elapsedBase = clamped
        elapsedStamp = Date()
        objectWillChange.send()
    }

    func toggleShuffle() {
        let target = shuffleMode == 1 ? 3 : 1
        run(["shuffle", String(target)])
        shuffleMode = target
    }

    func cycleRepeat() {
        // off -> playlist -> track -> off
        let target: Int
        switch repeatMode {
        case 1: target = 3
        case 3: target = 2
        default: target = 1
        }
        run(["repeat", String(target)])
        repeatMode = target
    }

    /// Goes to where the audio is coming from: Isla's own tab, the browser tab that's playing it,
    /// or the app. Browser tabs are found by matching the track title against tab titles.
    func openSourceApp() {
        if Self.isIsla(bundleID) {
            openSelf()
            return
        }
        guard let id = bundleID else { return }
        let needle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let kind = DistractionGuard.browsers[id], !needle.isEmpty else {
            Self.activate(id)
            return
        }
        let clues = [needle, album, artist]
        let remembered = rememberedTab?.bundleID == id ? rememberedTab : nil
        Self.scriptQueue.async {
            // 1. The tab the browser itself marks as playing sound: exact, whatever its title says.
            // 2. The tab Isla saw playing this track (for when it's paused and the mark is gone).
            // 3. A tab whose title matches the track.
            var how = "not found, opening the app"
            if AudibleTab.reveal(bundleID: id, clues: clues) {
                how = "found the tab playing sound"
            } else if let remembered, BrowserTab.reveal(bundleID: id, tabID: remembered.tabID) {
                how = "found the tab that was playing it"
            } else if BrowserTab.reveal(bundleID: id, kind: kind, clues: clues) {
                how = "found by title"
            }
            Diagnostics.note("source: \(id) '\(needle)': \(how)")
            if how.hasPrefix("not found") { DispatchQueue.main.async { Self.activate(id) } }
        }
    }

    /// Diagnostics: go to the remembered tab directly, as happens when the audio is paused.
    func openRememberedTab() {
        guard let remembered = rememberedTab else {
            Diagnostics.note("source: no remembered tab")
            return
        }
        Self.scriptQueue.async {
            let found = BrowserTab.reveal(bundleID: remembered.bundleID, tabID: remembered.tabID)
            Diagnostics.note("source: remembered tab \(remembered.tabID) \(found ? "selected" : "not found")")
        }
    }

    private static let scriptQueue = DispatchQueue(label: "isla.source-tab")

    private static func activate(_ id: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }

    /// The browser tab last seen playing sound, so paused audio can still find its tab.
    private var rememberedTab: (bundleID: String, tabID: String, title: String)?
    private var tabTimer: Timer?

    /// While a Chromium browser is playing, keep noting which tab the sound comes from.
    private func updateTabTracking() {
        let tracking = isPlaying && bundleID.map { DistractionGuard.browsers[$0] == "chrome" } == true
        if tracking, tabTimer == nil {
            let t = Timer(timeInterval: 4, repeats: true) { [weak self] _ in self?.notePlayingTab() }
            RunLoop.main.add(t, forMode: .common)
            tabTimer = t
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in self?.notePlayingTab() }
        } else if !tracking, let timer = tabTimer {
            timer.invalidate()
            tabTimer = nil
        }
    }

    private func notePlayingTab() {
        guard isPlaying, let id = bundleID, DistractionGuard.browsers[id] == "chrome" else { return }
        let known = rememberedTab
        Self.scriptQueue.async { [weak self] in
            let tabs = AudibleTab.playing(bundleID: id)
            guard tabs.count == 1 else {
                if tabs.count > 1 { Diagnostics.note("source: \(tabs.count) tabs are playing sound; not remembering one") }
                return
            }
            // Same tab as last time: nothing to look up.
            if known?.bundleID == id, known?.title == tabs[0].name { return }
            guard let tabID = BrowserTab.tabID(bundleID: id, accessibilityName: tabs[0].name) else {
                Diagnostics.note("source: saw the playing tab but couldn't get its id")
                return
            }
            DispatchQueue.main.async {
                self?.rememberedTab = (id, tabID, tabs[0].name)
                Diagnostics.note("source: remembered the playing tab (\(tabID))")
            }
        }
    }
}

/// Finds the browser tab a track is playing in and brings it forward. The tab titles are read
/// and matched here on the Mac; nothing about them is kept or sent anywhere.
enum BrowserTab {
    /// Selects the tab with this id (Chrome, Brave, Edge, Arc), wherever it is.
    static func reveal(bundleID id: String, tabID: String) -> Bool {
        guard Int(tabID) != nil else { return false }
        let script = """
        tell application id "\(id)"
            repeat with w in windows
                set i to 0
                repeat with t in tabs of w
                    set i to i + 1
                    if (id of t as text) is "\(tabID)" then
                        try
                            set minimized of w to false
                        end try
                        try
                            set active tab index of w to i
                        on error
                            tell t to select
                        end try
                        set index of w to 1
                        activate
                        return "found"
                    end if
                end repeat
            end repeat
        end tell
        return "missing"
        """
        return run(script) == "found"
    }

    /// The id of the tab whose title starts this accessibility name (Chrome appends notes such as
    /// "- Audio playing" to it). Nil when no tab fits, or two different tabs fit equally well.
    static func tabID(bundleID id: String, accessibilityName name: String) -> String? {
        let script = """
        set out to ""
        set sep to tab
        set nl to linefeed
        tell application id "\(id)"
            repeat with w in windows
                try
                    repeat with t in tabs of w
                        set out to out & (id of t as text) & sep & (title of t) & nl
                    end repeat
                end try
            end repeat
        end tell
        return out
        """
        guard let listing = run(script) else { return nil }
        var best: (id: String, length: Int)?
        var tie = false
        for line in listing.split(separator: "\n") {
            let parts = line.split(separator: "\t", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let title = String(parts[1])
            guard !title.isEmpty, name.hasPrefix(title) else { continue }
            if title.count > (best?.length ?? 0) {
                best = (String(parts[0]), title.count)
                tie = false
            } else if title.count == best?.length {
                tie = true
            }
        }
        return tie ? nil : best?.id
    }

    static func reveal(bundleID id: String, kind: String, clues: [String]) -> Bool {
        let safari = kind == "safari"
        let list = """
        set out to ""
        set sep to tab
        set nl to linefeed
        tell application id "\(id)"
            set wi to 0
            repeat with w in windows
                set wi to wi + 1
                try
                    set shown to \(safari ? "index of current tab of w" : "active tab index of w")
                    set ti to 0
                    repeat with t in tabs of w
                        set ti to ti + 1
                        set out to out & wi & sep & ti & sep & (ti = shown) & sep & (URL of t) & sep & (\(safari ? "name" : "title") of t) & nl
                    end repeat
                end try
            end repeat
        end tell
        return out
        """
        guard let listing = run(list) else { return false }
        let tabs: [Tab] = listing.split(separator: "\n").compactMap { line in
            let parts = line.split(separator: "\t", maxSplits: 4, omittingEmptySubsequences: false)
            guard parts.count == 5, let w = Int(parts[0]), let t = Int(parts[1]) else { return nil }
            return Tab(window: w, tab: t, shown: parts[2] == "true",
                       host: URL(string: String(parts[3]))?.host?.lowercased() ?? "", title: String(parts[4]))
        }
        guard let match = bestTab(tabs, clues: clues) else {
            Diagnostics.note("source: no match among \(tabs.count) tabs")
            return false
        }
        let select = safari ? """
            tell application id "\(id)"
                set w to window \(match.window)
                set current tab of w to tab \(match.tab) of w
                set index of w to 1
                activate
            end tell
            return "found"
            """ : """
            tell application id "\(id)"
                set w to window \(match.window)
                try
                    set minimized of w to false
                end try
                try
                    set active tab index of w to \(match.tab)
                on error
                    tell tab \(match.tab) of w to select
                end try
                set index of w to 1
                activate
            end tell
            return "found"
            """
        return run(select) == "found"
    }

    struct Tab {
        var window: Int
        var tab: Int
        var shown: Bool
        var host: String
        var title: String
    }

    /// The tab whose title holds the track title, then the album or show, then the artist; then the tab
    /// sharing most of the track title's words. Case, accents and punctuation are ignored.
    static func bestTab(_ tabs: [Tab], clues: [String]) -> (window: Int, tab: Int)? {
        let titles = tabs.map { normalized($0.title) }
        for clue in clues.map(normalized) where clue.count >= 3 {
            if let index = titles.firstIndex(where: { $0.contains(clue) }) {
                return (tabs[index].window, tabs[index].tab)
            }
        }
        let words: Set<String> = Set(normalized(clues.first ?? "").split(separator: " ").map(String.init).filter { $0.count > 2 })
        if words.count >= 2 {
            var best: (index: Int, score: Double)?
            for (index, title) in titles.enumerated() {
                let have: Set<String> = Set(title.split(separator: " ").map(String.init))
                let score = Double(words.intersection(have).count) / Double(words.count)
                if score >= 0.6, score > (best?.score ?? 0) { best = (index, score) }
            }
            if let best { return (tabs[best.index].window, tabs[best.index].tab) }
        }
        return nil
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Runs a script with osascript: safe off the main thread, and it reports why it failed.
    static func run(_ source: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", source]
        let output = Pipe(), errors = Pipe()
        process.standardOutput = output
        process.standardError = errors
        do { try process.run() } catch { return nil }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let problem = String(data: errors.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            Diagnostics.note("source: script failed: \(problem.trimmingCharacters(in: .whitespacesAndNewlines))")
            return nil
        }
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines)
    }
}

/// Finds the tab a Chromium browser marks as playing sound (the speaker icon), through Accessibility.
/// Chrome names that tab "<title> - Audio playing" for screen readers, which pins down the exact tab
/// even when its title says nothing about what's playing.
enum AudibleTab {
    private static let marker = try! NSRegularExpression(pattern: "\\s*[-–]\\s*(audio playing|playing audio)\\b", options: .caseInsensitive)

    struct Tab {
        let window: AXUIElement
        let element: AXUIElement
        /// The page title, without Chrome's notes.
        let title: String
        /// The whole accessibility name, notes included.
        var name: String = ""
    }

    /// Every tab currently marked as playing sound, in every window Accessibility can see.
    static func playing(bundleID id: String) -> [Tab] {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { return [] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        AXUIElementSetMessagingTimeout(root, 1)
        var found: [Tab] = []
        for window in children(root, attribute: kAXWindowsAttribute) {
            var inWindow: [Tab] = []
            collect(window, window: window, depth: 0, into: &inWindow)
            // Full-screen Chrome shows a second copy of the tab strip: the same tab can appear twice.
            var seen = Set<String>()
            found += inWindow.filter { seen.insert($0.title).inserted }
        }
        return found
    }

    /// Selects the playing tab (the one best matching the track when several are) and brings its window forward.
    static func reveal(bundleID id: String, clues: [String]) -> Bool {
        let tabs = playing(bundleID: id)
        guard !tabs.isEmpty else { return false }
        var pick = tabs[0]
        if tabs.count > 1 {
            let listed = tabs.enumerated().map { (window: 1, tab: $0.offset, title: $0.element.title) }
            let candidates = listed.map { BrowserTab.Tab(window: $0.window, tab: $0.tab, shown: false, host: "", title: $0.title) }
            if let best = BrowserTab.bestTab(candidates, clues: clues) { pick = tabs[best.tab] }
        }
        AXUIElementPerformAction(pick.element, kAXPressAction as CFString)
        AXUIElementSetAttributeValue(pick.window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        AXUIElementPerformAction(pick.window, kAXRaiseAction as CFString)
        AXUIElementSetAttributeValue(pick.window, kAXMainAttribute as CFString, kCFBooleanTrue)
        DispatchQueue.main.async {
            NSRunningApplication.runningApplications(withBundleIdentifier: id).first?.activate()
        }
        return true
    }

    /// Diagnostics: the tab strip as Accessibility reports it.
    static func describe(bundleID id: String) -> [String] {
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else { return ["no \(id)"] }
        let root = AXUIElementCreateApplication(app.processIdentifier)
        var lines: [String] = []
        for window in children(root, attribute: kAXWindowsAttribute) {
            var tabs: [Tab] = []
            collectAll(window, depth: 0, into: &tabs, window: window)
            let marked = tabs.filter { marker.firstMatch(in: $0.title, range: NSRange($0.title.startIndex..., in: $0.title)) != nil }
            lines.append("window: \(tabs.count) tabs, \(marked.count) marked as playing sound")
        }
        let playingNow = playing(bundleID: id)
        lines.append("playing tabs: \(playingNow.count): " + playingNow.map { "'\($0.title)' (\(string($0.element, kAXRoleAttribute) ?? "?")/\(string($0.element, kAXSubroleAttribute) ?? "-"))" }.joined(separator: ", "))
        return lines
    }

    // MARK: Walking the window

    private static let skipped: Set<String> = ["AXWebArea", "AXScrollArea", "AXTable", "AXOutline", "AXList"]

    private static func collect(_ element: AXUIElement, window: AXUIElement, depth: Int, into found: inout [Tab]) {
        guard depth < 14 else { return }
        let role = string(element, kAXRoleAttribute) ?? ""
        if skipped.contains(role) { return }
        if role == "AXRadioButton" || role == "AXTab" {
            for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, "AXHelp"] {
                guard let text = string(element, attribute) else { continue }
                let range = NSRange(text.startIndex..., in: text)
                if let match = marker.firstMatch(in: text, range: range), let cut = Range(match.range, in: text) {
                    found.append(Tab(window: window, element: element, title: String(text[..<cut.lowerBound]), name: text))
                    return
                }
            }
            return
        }
        for child in children(element, attribute: kAXChildrenAttribute) {
            collect(child, window: window, depth: depth + 1, into: &found)
        }
    }

    private static func collectAll(_ element: AXUIElement, depth: Int, into tabs: inout [Tab], window: AXUIElement) {
        guard depth < 14 else { return }
        let role = string(element, kAXRoleAttribute) ?? ""
        if skipped.contains(role) { return }
        if role == "AXRadioButton" || role == "AXTab" {
            tabs.append(Tab(window: window, element: element, title: string(element, kAXTitleAttribute) ?? ""))
            return
        }
        for child in children(element, attribute: kAXChildrenAttribute) {
            collectAll(child, depth: depth + 1, into: &tabs, window: window)
        }
    }

    private static func children(_ element: AXUIElement, attribute: String) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return [] }
        return (value as? [AXUIElement]) ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }
}
