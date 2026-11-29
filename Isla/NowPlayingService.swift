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
        Diagnostics.note("adapter update diff=\(isDiff) keys=\(payload.keys.sorted().joined(separator: ","))")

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
        if bundleID == Bundle.main.bundleIdentifier {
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
        Self.scriptQueue.async {
            let found = BrowserTab.reveal(bundleID: id, kind: kind, clues: clues)
            Diagnostics.note("source: \(id) tab for '\(needle)' \(found ? "found" : "not found, opening the app")")
            if !found { DispatchQueue.main.async { Self.activate(id) } }
        }
    }

    private static let scriptQueue = DispatchQueue(label: "isla.source-tab")

    private static func activate(_ id: String) {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
    }
}

/// Finds the browser tab a track is playing in and brings it forward. The tab titles are read
/// and matched here on the Mac; nothing about them is kept or sent anywhere.
enum BrowserTab {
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

    /// Sites that play video or music, for when the tab title doesn't name what's playing.
    private static let mediaSites = [
        "youtube.com", "youtu.be", "music.youtube.com", "crunchyroll.com", "netflix.com", "twitch.tv",
        "soundcloud.com", "open.spotify.com", "music.apple.com", "tv.apple.com", "primevideo.com",
        "amazon.com", "disneyplus.com", "hulu.com", "max.com", "hbomax.com", "peacocktv.com",
        "paramountplus.com", "vimeo.com", "bandcamp.com", "pandora.com", "deezer.com", "tidal.com",
        "audible.com", "podcasts.google.com", "pocketcasts.com", "dailymotion.com", "kick.com",
        "funimation.com", "hidive.com", "nebula.tv", "bilibili.com",
    ]

    /// The tab whose title holds the track title, then the album or show, then the artist; then the tab
    /// sharing most of the track title's words; then a tab on a video or music site, preferring one that's
    /// showing in its window. Case, accents and punctuation are ignored.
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
        let media = tabs.filter { tab in mediaSites.contains { tab.host == $0 || tab.host.hasSuffix("." + $0) } }
        if let pick = media.first(where: \.shown) ?? media.first {
            Diagnostics.note("source: matched by site among \(media.count) media tabs")
            return (pick.window, pick.tab)
        }
        return nil
    }

    static func normalized(_ text: String) -> String {
        text.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            .replacingOccurrences(of: "[^\\p{L}\\p{N}]+", with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
    }

    /// Runs a script with osascript: safe off the main thread, and it reports why it failed.
    private static func run(_ source: String) -> String? {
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
