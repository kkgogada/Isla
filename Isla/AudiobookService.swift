import AppKit
import AVFoundation
import Combine
import MediaPlayer
import SQLite3

struct Audiobook: Identifiable {
    /// Path of the file or folder relative to the library folder.
    let id: String
    var title: String
    var author: String
    var files: [URL]
    var artwork: NSImage?
    /// The series or folder the book sits in, for grouping the list.
    var group: String = ""
}

struct BookChapter: Identifiable {
    let id: Int
    var title: String
    var fileIndex: Int
    var start: Double
    var duration: Double
}

enum SleepMode: Equatable {
    case off
    case until(Date)
    case endOfChapter
}

/// A built-in audiobook player. It reads the audio files BookPlayer keeps on this Mac (or any
/// folder chosen in Settings) and plays them itself, so BookPlayer never has to be running.
/// Positions and speeds are remembered by Isla; BookPlayer's own data is only ever read.
final class AudiobookService: ObservableObject {
    enum LibraryStatus {
        case scanning
        case ready
        case empty
        case notFound
        /// macOS is blocking Isla from reading another app's files.
        case blocked
    }

    @Published private(set) var status: LibraryStatus = .scanning
    @Published private(set) var books: [Audiobook] = []
    @Published private(set) var current: Audiobook?
    @Published private(set) var chapters: [BookChapter] = []
    @Published private(set) var chapterIndex = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var speed: Float = 1
    @Published private(set) var sleep: SleepMode = .off
    @Published private(set) var time: Double = 0
    @Published private(set) var libraryURL: URL?

    /// Called just before a book starts playing, so other sources can be paused.
    var willPlay: () -> Void = {}

    /// The keyboard's media keys, routed by whoever owns all of Isla's players.
    var onRemotePlay: () -> Void = {}
    var onRemotePause: () -> Void = {}
    var onRemoteToggle: () -> Void = {}
    var onRemoteNext: () -> Void = {}
    var onRemotePrevious: () -> Void = {}
    private var autoplayWhenLoaded = false

    /// Makes Isla the app the play key talks to, even before anything has played.
    func activateRemoteCommands() {
        registerCommands()
        publishNowPlaying()
    }

    /// Plays the loaded book, or loads the last one and plays it. False if there is no last book.
    func resumeLast() -> Bool {
        if current != nil {
            if !isPlaying { play() }
            return true
        }
        guard let last = UserDefaults.standard.string(forKey: Prefs.lastBook), !isRemoved(id: last) else { return false }
        autoplayWhenLoaded = true
        reloadLibrary()
        return true
    }

    // MARK: Organising the list
    // Hiding, removing and compacting only change Isla's own list. Files and BookPlayer are never touched.

    @Published private(set) var hiddenKeys = Set(UserDefaults.standard.stringArray(forKey: Prefs.bookHidden) ?? [])
    @Published private(set) var removedKeys = Set(UserDefaults.standard.stringArray(forKey: Prefs.bookRemoved) ?? [])
    @Published private(set) var collapsedSeries = Set(UserDefaults.standard.stringArray(forKey: Prefs.bookCollapsed) ?? [])

    static func seriesKey(_ name: String) -> String { "series:" + name }

    /// The series a book id sits in, worked out from its path, for when the library isn't loaded.
    static func series(ofID id: String) -> String {
        (id as NSString).deletingLastPathComponent.split(separator: "/").joined(separator: " › ")
    }

    private func matches(_ keys: Set<String>, id: String, group: String) -> Bool {
        keys.contains(id) || (!group.isEmpty && keys.contains(Self.seriesKey(group)))
    }

    func isHidden(_ book: Audiobook) -> Bool { matches(hiddenKeys, id: book.id, group: book.group) }
    func isRemoved(_ book: Audiobook) -> Bool { matches(removedKeys, id: book.id, group: book.group) }
    func isRemoved(id: String) -> Bool { matches(removedKeys, id: id, group: Self.series(ofID: id)) }
    func isCollapsed(series name: String) -> Bool { collapsedSeries.contains(name) }

    func setHidden(_ hidden: Bool, book: Audiobook) {
        if hidden {
            hiddenKeys.insert(book.id)
        } else {
            hiddenKeys.remove(book.id)
            // Showing one book of a hidden series shows that book only.
            if !book.group.isEmpty, hiddenKeys.contains(Self.seriesKey(book.group)) {
                hiddenKeys.remove(Self.seriesKey(book.group))
                for other in books where other.group == book.group && other.id != book.id { hiddenKeys.insert(other.id) }
            }
        }
        saveOrganisation()
    }

    func setHidden(_ hidden: Bool, series name: String) {
        if hidden {
            hiddenKeys.insert(Self.seriesKey(name))
        } else {
            hiddenKeys.remove(Self.seriesKey(name))
            for book in books where book.group == name { hiddenKeys.remove(book.id) }
        }
        saveOrganisation()
    }

    func remove(book: Audiobook) {
        removedKeys.insert(book.id)
        saveOrganisation()
    }

    func remove(series name: String) {
        removedKeys.insert(Self.seriesKey(name))
        saveOrganisation()
    }

    func restoreRemoved() {
        removedKeys.removeAll()
        saveOrganisation()
    }

    func setCollapsed(_ collapsed: Bool, series names: [String]) {
        for name in names {
            if collapsed { collapsedSeries.insert(name) } else { collapsedSeries.remove(name) }
        }
        saveOrganisation()
    }

    private func saveOrganisation() {
        let defaults = UserDefaults.standard
        defaults.set(hiddenKeys.sorted(), forKey: Prefs.bookHidden)
        defaults.set(removedKeys.sorted(), forKey: Prefs.bookRemoved)
        defaults.set(collapsedSeries.sorted(), forKey: Prefs.bookCollapsed)
    }

    static let speeds: [Float] = [0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3]
    static let speedRange: ClosedRange<Float> = 0.5...4
    static let sleepChoices = [15, 30, 45, 60, 90, 120]
    static let rewindSeconds: Double = 15
    static let forwardSeconds: Double = 30
    private static let extensions: Set<String> = ["m4b", "m4a", "mp3", "flac", "aac", "wav", "aiff", "aif", "mp4", "caf"]
    private static let bookPlayerID = "com.tortugapower.audiobookplayer"

    private let player = AVPlayer()
    private var fileIndex = 0
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var lastSave = Date.distantPast
    private var loadGeneration = 0
    private var commandsRegistered = false
    private var seeds: [String: Seed] = [:]

    private struct Seed {
        var time: Double
        var speed: Float
        var title: String?
        var details: String?
        var lastPlayed: Double
        /// BookPlayer's own item type: 0 is a folder, 1 a book made of several files, 2 a single-file book.
        var type: Int
    }

    init() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.5, preferredTimescale: 600), queue: .main
        ) { [weak self] time in
            self?.tick(time.seconds)
        }
    }

    // MARK: Chapter helpers

    var currentChapter: BookChapter? { chapters.indices.contains(chapterIndex) ? chapters[chapterIndex] : nil }
    var chapterElapsed: Double { max(0, time - (currentChapter?.start ?? 0)) }
    var chapterDuration: Double { currentChapter?.duration ?? 0 }

    var sleepLabel: String? {
        switch sleep {
        case .off: return nil
        case .endOfChapter: return "End of chapter"
        case .until(let date): return formatClock(max(0, date.timeIntervalSinceNow))
        }
    }

    // MARK: Library

    private var libraryRequested = false

    func loadLibraryIfNeeded() {
        // Retry while blocked, so approving the macOS prompt takes effect the next time the tab opens.
        guard !libraryRequested || status == .blocked || status == .notFound else { return }
        reloadLibrary()
    }

    func reloadLibrary() {
        libraryRequested = true
        status = .scanning
        let custom = (UserDefaults.standard.string(forKey: Prefs.bookFolder) ?? "").trimmingCharacters(in: .whitespaces)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fm = FileManager.default
            var root: URL?
            var seeds: [String: Seed] = [:]
            if !custom.isEmpty, fm.fileExists(atPath: custom) {
                root = URL(fileURLWithPath: custom, isDirectory: true)
            } else {
                root = AudiobookService.findBookPlayerLibrary()
                if root != nil { seeds = AudiobookService.readBookPlayerProgress() }
            }
            var blocked = false
            if let root {
                do {
                    let names = try fm.contentsOfDirectory(atPath: root.path)
                    Diagnostics.note("books: folder lists \(names.count) entries: \(names.prefix(6))")
                } catch {
                    blocked = true
                    Diagnostics.note("books: cannot list folder: \(error.localizedDescription)")
                }
            }
            let found = root.map { AudiobookService.scan($0, seeds: seeds) } ?? []
            Diagnostics.note("books: library \(root?.path ?? "not found"), \(found.count) books, \(seeds.count) BookPlayer records")
            DispatchQueue.main.async {
                guard let self else { return }
                self.libraryURL = root
                self.seeds = seeds
                self.books = found
                self.status = root == nil ? .notFound : (blocked ? .blocked : (found.isEmpty ? .empty : .ready))
                self.loadArtwork()
                if self.current == nil,
                   let last = UserDefaults.standard.string(forKey: Prefs.lastBook),
                   let book = found.first(where: { $0.id == last }), !self.isRemoved(book) {
                    self.select(book, autoplay: self.autoplayWhenLoaded)
                }
                self.autoplayWhenLoaded = false
            }
        }
    }

    /// BookPlayer is an iPad app, so its container folder is usually named with a UUID.
    private static func findBookPlayerLibrary() -> URL? {
        let fm = FileManager.default
        let containers = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Containers", isDirectory: true)
        func library(in container: URL) -> URL? {
            let url = container.appendingPathComponent("Data/Documents/Processed", isDirectory: true)
            return fm.fileExists(atPath: url.path) ? url : nil
        }
        if let direct = library(in: containers.appendingPathComponent(bookPlayerID)) { return direct }
        let names = (try? fm.contentsOfDirectory(atPath: containers.path)) ?? []
        for name in names where name.count == 36 && name.contains("-") {
            let container = containers.appendingPathComponent(name, isDirectory: true)
            let metadata = container.appendingPathComponent(".com.apple.containermanagerd.metadata.plist")
            guard let info = NSDictionary(contentsOf: metadata),
                  (info["MCMMetadataIdentifier"] as? String) == bookPlayerID else { continue }
            if let found = library(in: container) { return found }
        }
        return nil
    }

    /// Every audio file is a book of its own, and folders are only groups (a series, a universe).
    /// The exception is a folder BookPlayer itself treats as one book split across several files.
    private static func scan(_ root: URL, seeds: [String: Seed]) -> [Audiobook] {
        var result: [Audiobook] = []
        collect(root, relative: "", seeds: seeds, into: &result, depth: 0)
        return result
    }

    private static func collect(_ folder: URL, relative: String, seeds: [String: Seed], into result: inout [Audiobook], depth: Int) {
        guard depth < 8 else { return }
        let fm = FileManager.default
        let entries = (try? fm.contentsOfDirectory(
            at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])) ?? []
        let group = relative.split(separator: "/").joined(separator: " › ")
        for entry in entries.sorted(by: { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }) {
            let name = entry.lastPathComponent
            let path = relative.isEmpty ? name : relative + "/" + name
            let isDirectory = (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) ?? false
            if isDirectory {
                if seeds[path]?.type == 1 {
                    var files: [URL] = []
                    if let walker = fm.enumerator(at: entry, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) {
                        for case let file as URL in walker where extensions.contains(file.pathExtension.lowercased()) {
                            files.append(file)
                        }
                    }
                    files.sort { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
                    guard !files.isEmpty else { continue }
                    result.append(Audiobook(
                        id: path, title: seeds[path]?.title ?? name, author: seeds[path]?.details ?? "",
                        files: files, artwork: nil, group: group))
                } else {
                    collect(entry, relative: path, seeds: seeds, into: &result, depth: depth + 1)
                }
            } else if extensions.contains(entry.pathExtension.lowercased()) {
                result.append(Audiobook(
                    id: path, title: seeds[path]?.title ?? entry.deletingPathExtension().lastPathComponent,
                    author: seeds[path]?.details ?? "", files: [entry], artwork: nil, group: group))
            }
        }
    }

    /// Reads titles and saved positions from BookPlayer's database, read-only, so a book can be
    /// picked up where BookPlayer left it the first time Isla plays it.
    private static func readBookPlayerProgress() -> [String: Seed] {
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Group Containers/group.\(bookPlayerID).files/BookPlayer.sqlite").path
        guard FileManager.default.fileExists(atPath: path) else { return [:] }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(db)
            return [:]
        }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        let query = "SELECT ZRELATIVEPATH, ZCURRENTTIME, ZSPEED, ZTITLE, ZDETAILS, ZLASTPLAYDATE, ZTYPE FROM ZLIBRARYITEM"
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK else { return [:] }
        defer { sqlite3_finalize(statement) }
        var result: [String: Seed] = [:]
        func text(_ column: Int32) -> String? {
            sqlite3_column_text(statement, column).map { String(cString: $0) }
        }
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let relativePath = text(0) else { continue }
            let speed = Float(sqlite3_column_double(statement, 2))
            result[relativePath] = Seed(
                time: sqlite3_column_double(statement, 1),
                speed: speed > 0 ? speed : 1,
                title: text(3),
                details: text(4),
                lastPlayed: sqlite3_column_double(statement, 5),
                type: Int(sqlite3_column_int(statement, 6)))
        }
        return result
    }

    private func loadArtwork() {
        for book in books where book.artwork == nil {
            guard let first = book.files.first else { continue }
            let id = book.id
            Task { [weak self] in
                let info = await AudiobookService.metadata(of: first)
                await MainActor.run {
                    guard let self, let index = self.books.firstIndex(where: { $0.id == id }) else { return }
                    if let image = info.artwork { self.books[index].artwork = image }
                    if self.books[index].author.isEmpty, let author = info.author { self.books[index].author = author }
                    if self.books[index].files.count == 1, self.seeds[id]?.title == nil, let title = info.title {
                        self.books[index].title = title
                    }
                    if self.current?.id == id {
                        self.current = self.books[index]
                        self.publishNowPlaying()
                    }
                }
            }
        }
    }

    private static func metadata(of url: URL) async -> (title: String?, author: String?, artwork: NSImage?) {
        let asset = AVURLAsset(url: url)
        var title: String?
        var author: String?
        var artwork: NSImage?
        let items = (try? await asset.load(.commonMetadata)) ?? []
        for item in items {
            guard let key = item.commonKey else { continue }
            if key == .commonKeyTitle {
                title = try? await item.load(.stringValue)
            } else if key == .commonKeyArtist {
                author = try? await item.load(.stringValue)
            } else if key == .commonKeyArtwork, artwork == nil {
                if let data = try? await item.load(.dataValue) { artwork = NSImage(data: data) }
            }
        }
        if artwork == nil {
            let folder = url.deletingLastPathComponent()
            for name in ["cover.jpg", "cover.png", "folder.jpg", "cover.jpeg"] {
                if let image = NSImage(contentsOf: folder.appendingPathComponent(name)) {
                    artwork = image
                    break
                }
            }
        }
        return (title, author, artwork)
    }

    // MARK: Loading a book

    func select(_ book: Audiobook, autoplay: Bool = true) {
        if current?.id == book.id {
            if autoplay, !isPlaying { play() }
            return
        }
        saveState()
        player.pause()
        isPlaying = false
        loadGeneration += 1
        let generation = loadGeneration
        current = book
        chapters = []
        chapterIndex = 0
        time = 0
        UserDefaults.standard.set(book.id, forKey: Prefs.lastBook)

        Task { [weak self] in
            let built = await AudiobookService.buildChapters(for: book)
            await MainActor.run {
                guard let self, self.loadGeneration == generation else { return }
                self.chapters = built
                let saved = self.savedState(for: book)
                self.speed = saved.speed
                self.open(file: min(saved.file, book.files.count - 1), at: saved.time, autoplay: autoplay)
            }
        }
    }

    private static func buildChapters(for book: Audiobook) async -> [BookChapter] {
        var result: [BookChapter] = []
        if book.files.count == 1, let url = book.files.first {
            let asset = AVURLAsset(url: url)
            let total = ((try? await asset.load(.duration)) ?? .zero).seconds
            var groups = (try? await asset.loadChapterMetadataGroups(
                bestMatchingPreferredLanguages: Locale.preferredLanguages)) ?? []
            let locales = (try? await asset.load(.availableChapterLocales)) ?? []
            if groups.isEmpty {
                // Many audiobooks tag their chapters with an undefined language, which the
                // preferred-language lookup skips.
                for locale in locales {
                    groups = (try? await asset.loadChapterMetadataGroups(
                        withTitleLocale: locale, containingItemsWithCommonKeys: [])) ?? []
                    if !groups.isEmpty { break }
                }
            }
            Diagnostics.note("books: '\(url.lastPathComponent)' chapter locales \(locales.map(\.identifier)) groups \(groups.count) duration \(Int(total))")
            for group in groups {
                var title: String?
                if let item = AVMetadataItem.metadataItems(from: group.items, filteredByIdentifier: .commonIdentifierTitle).first {
                    title = try? await item.load(.stringValue)
                }
                let start = group.timeRange.start.seconds
                let duration = group.timeRange.duration.seconds
                guard start.isFinite, duration.isFinite, duration > 0 else { continue }
                result.append(BookChapter(
                    id: result.count, title: title ?? "Chapter \(result.count + 1)",
                    fileIndex: 0, start: start, duration: duration))
            }
            if result.isEmpty {
                result = [BookChapter(id: 0, title: book.title, fileIndex: 0, start: 0, duration: total.isFinite ? total : 0)]
            }
        } else {
            for (index, url) in book.files.enumerated() {
                let asset = AVURLAsset(url: url)
                let duration = ((try? await asset.load(.duration)) ?? .zero).seconds
                result.append(BookChapter(
                    id: index, title: url.deletingPathExtension().lastPathComponent,
                    fileIndex: index, start: 0, duration: duration.isFinite ? duration : 0))
            }
        }
        return result
    }

    private func open(file index: Int, at position: Double, autoplay: Bool) {
        guard let book = current, book.files.indices.contains(index) else { return }
        fileIndex = index
        let item = AVPlayerItem(url: book.files[index])
        item.audioTimePitchAlgorithm = .timeDomain
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.fileEnded()
        }
        player.replaceCurrentItem(with: item)
        time = max(0, position)
        updateChapterIndex()
        player.seek(to: CMTime(seconds: time, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        if autoplay { play() } else { publishNowPlaying() }
    }

    private func fileEnded() {
        guard let book = current else { return }
        if sleep == .endOfChapter {
            sleep = .off
            pause()
            if fileIndex + 1 < book.files.count { open(file: fileIndex + 1, at: 0, autoplay: false) }
            return
        }
        if fileIndex + 1 < book.files.count {
            open(file: fileIndex + 1, at: 0, autoplay: true)
        } else {
            pause()
        }
    }

    // MARK: Transport

    func play() {
        guard current != nil, player.currentItem != nil else { return }
        willPlay()
        registerCommands()
        player.playImmediately(atRate: speed)
        isPlaying = true
        publishNowPlaying()
    }

    func pause() {
        player.pause()
        isPlaying = false
        saveState()
        publishNowPlaying()
    }

    func togglePlayPause() {
        if isPlaying { pause() } else { play() }
    }

    func skip(_ seconds: Double) {
        seek(toFileTime: time + seconds)
    }

    func seek(toChapterFraction fraction: Double) {
        guard let chapter = currentChapter else { return }
        seek(toFileTime: chapter.start + chapter.duration * min(max(fraction, 0), 1))
    }

    func jump(to chapter: BookChapter) {
        if chapter.fileIndex != fileIndex {
            open(file: chapter.fileIndex, at: chapter.start, autoplay: isPlaying)
        } else {
            seek(toFileTime: chapter.start + 0.05)
        }
    }

    func nextChapter() {
        guard chapters.indices.contains(chapterIndex + 1) else { return }
        jump(to: chapters[chapterIndex + 1])
    }

    func previousChapter() {
        // Like most players: go back to the start of this chapter first, then to the one before.
        if chapterElapsed > 4 || chapterIndex == 0 {
            if let chapter = currentChapter { jump(to: chapter) }
        } else {
            jump(to: chapters[chapterIndex - 1])
        }
    }

    func setSpeed(_ value: Float) {
        speed = value
        if isPlaying { player.rate = value }
        saveState()
        publishNowPlaying()
    }

    func setSleep(minutes: Int?) {
        sleep = minutes.map { .until(Date().addingTimeInterval(Double($0) * 60)) } ?? .off
    }

    /// Adds or removes minutes on the running sleep timer, or starts one if none is running.
    func adjustSleep(by minutes: Int) {
        if case .until(let date) = sleep {
            let adjusted = date.addingTimeInterval(Double(minutes) * 60)
            sleep = .until(max(adjusted, Date().addingTimeInterval(60)))
        } else if minutes > 0 {
            setSleep(minutes: minutes)
        }
    }

    /// Moves the speed by a small step, for values between the presets.
    func nudgeSpeed(by step: Float) {
        let target = ((speed + step) * 20).rounded() / 20
        setSpeed(min(max(target, AudiobookService.speedRange.lowerBound), AudiobookService.speedRange.upperBound))
    }

    func sleepAtEndOfChapter() {
        sleep = .endOfChapter
    }

    private func seek(toFileTime target: Double) {
        let length = player.currentItem?.duration.seconds ?? 0
        var clamped = max(0, target)
        if length.isFinite, length > 0 { clamped = min(clamped, max(0, length - 0.5)) }
        time = clamped
        updateChapterIndex()
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
        publishNowPlaying()
    }

    private func tick(_ seconds: Double) {
        guard seconds.isFinite, current != nil else { return }
        if isPlaying { time = seconds }
        let previous = chapterIndex
        updateChapterIndex()

        switch sleep {
        case .until(let date):
            if date.timeIntervalSinceNow <= 0 {
                sleep = .off
                pause()
            } else {
                objectWillChange.send()
            }
        case .endOfChapter:
            if chapterIndex != previous, isPlaying {
                sleep = .off
                pause()
            }
        case .off:
            break
        }

        if chapterIndex != previous { publishNowPlaying() }
        if isPlaying, Date().timeIntervalSince(lastSave) > 5 { saveState() }
    }

    private func updateChapterIndex() {
        guard !chapters.isEmpty else { return }
        var index = chapterIndex
        if let match = chapters.lastIndex(where: { $0.fileIndex == fileIndex && time >= $0.start - 0.01 }) {
            index = match
        } else if let first = chapters.firstIndex(where: { $0.fileIndex == fileIndex }) {
            index = first
        }
        if index != chapterIndex { chapterIndex = index }
    }

    // MARK: Saved positions

    private func savedState(for book: Audiobook) -> (file: Int, time: Double, speed: Float) {
        let all = UserDefaults.standard.dictionary(forKey: Prefs.bookStates) ?? [:]
        if let entry = all[book.id] as? [String: Any] {
            return (
                (entry["file"] as? Int) ?? 0,
                (entry["time"] as? Double) ?? 0,
                Float((entry["speed"] as? Double) ?? 1))
        }
        // First time in Isla: continue from where BookPlayer was.
        if book.files.count == 1, let seed = seeds[book.id] {
            return (0, seed.time, seed.speed)
        }
        var best: (file: Int, time: Double, speed: Float, played: Double)?
        for (index, url) in book.files.enumerated() {
            guard let root = libraryURL else { break }
            let relative = String(url.path.dropFirst(root.path.count + 1))
            guard let seed = seeds[relative], seed.lastPlayed > (best?.played ?? 0) else { continue }
            best = (index, seed.time, seed.speed, seed.lastPlayed)
        }
        if let best { return (best.file, best.time, best.speed) }
        return (0, 0, 1)
    }

    private func saveState() {
        guard let book = current, player.currentItem != nil else { return }
        lastSave = Date()
        var all = UserDefaults.standard.dictionary(forKey: Prefs.bookStates) ?? [:]
        all[book.id] = ["file": fileIndex, "time": time, "speed": Double(speed)]
        UserDefaults.standard.set(all, forKey: Prefs.bookStates)
    }

    func progress(of book: Audiobook) -> String? {
        let all = UserDefaults.standard.dictionary(forKey: Prefs.bookStates) ?? [:]
        guard let entry = all[book.id] as? [String: Any] else { return nil }
        let file = (entry["file"] as? Int) ?? 0
        let position = (entry["time"] as? Double) ?? 0
        if book.files.count > 1 { return "Part \(file + 1) of \(book.files.count)" }
        return position > 1 ? "At \(formatClock(position))" : nil
    }

    // MARK: System Now Playing (media keys, and Isla's own player card)

    private func registerCommands() {
        guard !commandsRegistered else { return }
        commandsRegistered = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.addTarget { [weak self] _ in
            self?.onRemotePlay()
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            self?.onRemotePause()
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.onRemoteToggle()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak self] _ in
            self?.onRemoteNext()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            self?.onRemotePrevious()
            return .success
        }
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: AudiobookService.forwardSeconds)]
        center.skipForwardCommand.addTarget { [weak self] _ in
            self?.skip(AudiobookService.forwardSeconds)
            return .success
        }
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: AudiobookService.rewindSeconds)]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            self?.skip(-AudiobookService.rewindSeconds)
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let self, let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.seek(toFileTime: (self.currentChapter?.start ?? 0) + event.positionTime)
            return .success
        }
    }

    /// Hidden mode: tell macOS nothing, so the book doesn't appear in Control Center's Now Playing.
    var concealed = false {
        didSet { if concealed != oldValue { publishNowPlaying() } }
    }

    /// True while Isla's Spotify page is the thing playing. macOS must then see Isla as playing,
    /// or headphone controls send "play" when you meant "pause".
    var otherPlayerActive = false {
        didSet { if otherPlayerActive != oldValue { publishNowPlaying() } }
    }

    /// What the Spotify page is playing, for macOS's Now Playing while it's the active player.
    func setOtherNowPlaying(title: String, artist: String, artwork: NSImage?, duration: Double, elapsed: Double) {
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: artist,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
        ]
        if duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = duration }
        if let artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artwork.size) { _ in artwork }
        }
        otherNowPlaying = title.isEmpty ? nil : info
        if otherPlayerActive { publishNowPlaying() }
    }

    private var otherNowPlaying: [String: Any]?

    /// Called when the hidden-mode headphone setting changes.
    func republishNowPlaying() { publishNowPlaying() }

    private func publishNowPlaying() {
        guard commandsRegistered else { return }
        if concealed {
            let center = MPNowPlayingInfoCenter.default()
            if Prefs.bool(Prefs.hiddenKeepControls) {
                // Stay macOS's current player so headphone buttons still reach Isla, but say nothing
                // about what's playing: no title, author or cover.
                let playing = isPlaying || otherPlayerActive
                center.nowPlayingInfo = [MPMediaItemPropertyTitle: "Isla",
                                         MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0]
                center.playbackState = playing ? .playing : .paused
            } else {
                // Fully out of Now Playing. macOS then sends headphone buttons to some other app.
                center.nowPlayingInfo = nil
                center.playbackState = .stopped
            }
            return
        }
        if otherPlayerActive, !isPlaying {
            // Spotify is what's playing: take the book's title and cover down so macOS (and the
            // closed notch) show the song.
            MPNowPlayingInfoCenter.default().nowPlayingInfo = otherNowPlaying
            MPNowPlayingInfoCenter.default().playbackState = .playing
            return
        }
        guard let book = current else {
            // Nothing loaded yet: stay registered so the play key reaches Isla, not Music.
            let center = MPNowPlayingInfoCenter.default()
            center.nowPlayingInfo = [MPMediaItemPropertyTitle: "Isla", MPNowPlayingInfoPropertyPlaybackRate: 0.0]
            center.playbackState = .paused
            return
        }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: currentChapter?.title ?? book.title,
            MPMediaItemPropertyArtist: book.author.isEmpty ? book.title : "\(book.title) · \(book.author)",
            MPMediaItemPropertyAlbumTitle: book.title,
            MPMediaItemPropertyPlaybackDuration: chapterDuration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: chapterElapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(speed) : 0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: Double(speed),
        ]
        if let image = book.artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }
}
