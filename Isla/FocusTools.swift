import AppKit
import Carbon.HIToolbox
import Combine
import SwiftUI

// MARK: - Global hotkey

/// A system-wide keyboard shortcut. Uses the Carbon hotkey API, which needs no permission.
final class HotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private let handler: () -> Void

    init(keyCode: Int, modifiers: Int, handler: @escaping () -> Void) {
        self.handler = handler
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let callback: EventHandlerUPP = { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            DispatchQueue.main.async { hotKey.handler() }
            return noErr
        }
        InstallEventHandler(
            GetApplicationEventTarget(), callback, 1, &eventType,
            Unmanaged.passUnretained(self).toOpaque(), &handlerRef)
        let identifier = EventHotKeyID(signature: OSType(0x49534C41), id: 1)
        RegisterEventHotKey(UInt32(keyCode), UInt32(modifiers), identifier, GetApplicationEventTarget(), 0, &hotKeyRef)
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
    }
}

// MARK: - Quick capture to Obsidian

/// Appends captured lines to a note inside an Obsidian vault by writing the file directly,
/// so Obsidian does not have to open.
final class CaptureService: ObservableObject {
    @Published private(set) var vaultPath: String?

    var noteName: String {
        let name = (UserDefaults.standard.string(forKey: Prefs.captureNote) ?? "").trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "Isla Inbox" : name
    }

    init() {
        refresh()
    }

    /// Uses the vault chosen in Settings, otherwise the vault Obsidian opened most recently.
    func refresh() {
        let chosen = (UserDefaults.standard.string(forKey: Prefs.captureVault) ?? "")
        if !chosen.isEmpty, FileManager.default.fileExists(atPath: chosen) {
            vaultPath = chosen
            return
        }
        vaultPath = Self.recentObsidianVault()
    }

    private static func recentObsidianVault() -> String? {
        let config = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/obsidian/obsidian.json")
        guard let data = try? Data(contentsOf: config),
              let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let vaults = root["vaults"] as? [String: [String: Any]] else { return nil }
        let sorted = vaults.values.sorted {
            (($0["ts"] as? NSNumber)?.doubleValue ?? 0) > (($1["ts"] as? NSNumber)?.doubleValue ?? 0)
        }
        for vault in sorted {
            if let path = vault["path"] as? String, FileManager.default.fileExists(atPath: path) { return path }
        }
        return nil
    }

    /// Returns nil on success, or a short reason the line could not be saved.
    func save(_ text: String) -> String? {
        let line = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !line.isEmpty else { return "Nothing to save" }
        guard let vaultPath else { return "No Obsidian vault set" }
        let file = URL(fileURLWithPath: vaultPath, isDirectory: true).appendingPathComponent(noteName + ".md")
        let stamp = Date().formatted(.dateTime.year().month(.twoDigits).day(.twoDigits).hour().minute())
        let entry = "- \(line)  *(\(stamp))*\n"
        do {
            try NoteFile.append(entry, to: file)
            Diagnostics.note("capture: saved to \(file.path)")
            return nil
        } catch {
            Diagnostics.note("capture: failed \(error.localizedDescription)")
            return "Couldn't write to the vault"
        }
    }
}

// MARK: - Clipboard history

struct ClipItem: Identifiable, Equatable {
    let id = UUID()
    let text: String
    let date: Date
}

/// Remembers recent text copies in memory only; nothing is written to disk.
final class ClipboardStore: ObservableObject {
    @Published private(set) var items: [ClipItem] = []
    private var lastChange = NSPasteboard.general.changeCount
    private var timer: Timer?
    private let limit = 15

    func start() {
        let t = Timer(timeInterval: 0.7, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func check() {
        let board = NSPasteboard.general
        guard board.changeCount != lastChange else { return }
        lastChange = board.changeCount
        // Password managers mark what they copy; leave those out.
        let types = board.types?.map(\.rawValue) ?? []
        if types.contains("org.nspasteboard.ConcealedType") || types.contains("org.nspasteboard.TransientType") { return }
        guard let text = board.string(forType: .string),
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        items.removeAll { $0.text == text }
        items.insert(ClipItem(text: text, date: Date()), at: 0)
        if items.count > limit { items.removeLast(items.count - limit) }
    }

    func copy(_ item: ClipItem) {
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(item.text, forType: .string)
        lastChange = board.changeCount
        items.removeAll { $0.id == item.id }
        items.insert(ClipItem(text: item.text, date: Date()), at: 0)
    }

    func remove(_ item: ClipItem) {
        items.removeAll { $0.id == item.id }
    }

    func clear() {
        items.removeAll()
    }
}

// MARK: - Downloads

/// Notices browser downloads in progress in the Downloads folder.
final class DownloadWatcher: ObservableObject {
    @Published private(set) var activeBytes: Int64?
    let finished = PassthroughSubject<String, Never>()

    private var timer: Timer?
    private var inProgress: Set<String> = []
    private let folder = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
    private static let partial: Set<String> = ["crdownload", "download", "part", "opdownload"]

    var isActive: Bool { activeBytes != nil }

    var sizeText: String {
        guard let activeBytes else { return "" }
        // Binary units, to match what browsers show.
        return ByteCountFormatter.string(fromByteCount: activeBytes, countStyle: .binary)
    }

    func start() {
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.check() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private var knownFiles: Set<String>?
    private var reportedError = false

    private func check() {
        guard let folder else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            let keys: [URLResourceKey] = [.fileSizeKey, .contentModificationDateKey, .totalFileAllocatedSizeKey, .isDirectoryKey]
            let entries: [URL]
            do {
                // Hidden files are included: Chrome starts a download under a hidden temporary name.
                entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys, options: [])
            } catch {
                DispatchQueue.main.async {
                    guard let self, !self.reportedError else { return }
                    self.reportedError = true
                    Diagnostics.note("downloads: cannot read folder: \(error.localizedDescription)")
                }
                return
            }
            var partial: Set<String> = []
            var finishedNames: Set<String> = []
            var bytes: Int64 = 0
            for entry in entries {
                let name = entry.lastPathComponent
                let values = try? entry.resourceValues(forKeys: Set(keys))
                let isPartial = DownloadWatcher.partial.contains(entry.pathExtension.lowercased())
                    || name.hasPrefix(".com.google.Chrome.") || name.hasPrefix(".org.chromium.")
                if isPartial {
                    partial.insert(name)
                    // One download can briefly exist under two names; the largest is the real size.
                    bytes = max(bytes, Int64(values?.fileSize ?? 0))
                } else if !name.hasPrefix(".") {
                    finishedNames.insert(name)
                }
            }
            let found = partial
            let total = bytes
            let names = finishedNames
            DispatchQueue.main.async {
                guard let self else { return }
                self.inProgress = found
                let value: Int64? = found.isEmpty ? nil : total
                if self.activeBytes != value { self.activeBytes = value }
                // Anything that appears in the folder since the last look counts as a finished
                // download, which also covers files too small to ever be seen in progress.
                if let known = self.knownFiles {
                    let fresh = names.subtracting(known)
                    if fresh.count == 1, let name = fresh.first {
                        self.finished.send(name)
                    } else if fresh.count > 1 {
                        self.finished.send("\(fresh.count) files")
                    }
                } else {
                    Diagnostics.note("downloads: watching \(names.count) files")
                }
                self.knownFiles = names
            }
        }
    }
}

// MARK: - Focus sessions

/// A timed focus block: counts down beside the notch, can switch Do Not Disturb on through two
/// Shortcuts, and can start something to listen to. Ending the session undoes what it started.
final class FocusService: ObservableObject {
    static let onShortcut = "Isla Focus On"
    static let offShortcut = "Isla Focus Off"

    @Published private(set) var isActive = false
    /// Set when the Do Not Disturb shortcut could not be run (usually because it doesn't exist yet).
    @Published private(set) var shortcutProblem = false
    /// Minutes of focus finished today.
    @Published private(set) var todayMinutes = 0
    /// A session ended: its start, end and length in minutes.
    let completed = PassthroughSubject<(start: Date, end: Date, minutes: Int), Never>()
    private var startedAt: Date?
    private var plannedMinutes = 0

    private let timer: TimerService
    private let audiobooks: AudiobookService
    private let spotify: WebPlayer
    private var started: PlayerSource?
    private var changedDoNotDisturb = false
    private var bag = Set<AnyCancellable>()

    init(timer: TimerService, audiobooks: AudiobookService, spotify: WebPlayer) {
        self.timer = timer
        self.audiobooks = audiobooks
        self.spotify = spotify
        timer.finished.sink { [weak self] _ in self?.finish() }.store(in: &bag)
        todayMinutes = FocusService.totals()[FocusService.dayKey()] ?? 0
    }

    var remainingText: String { timer.text }

    private static func dayKey(_ date: Date = Date()) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    private static func totals() -> [String: Int] {
        UserDefaults.standard.dictionary(forKey: Prefs.focusTotals) as? [String: Int] ?? [:]
    }

    func start(minutes: Int) {
        if isActive { finish() }
        isActive = true
        startedAt = Date()
        plannedMinutes = minutes
        timer.start(minutes: minutes)

        if Prefs.bool(Prefs.focusDoNotDisturb) {
            changedDoNotDisturb = true
            runShortcut(FocusService.onShortcut)
        }
        switch UserDefaults.standard.string(forKey: Prefs.focusAudio) ?? "none" {
        case "book":
            if audiobooks.current != nil, !audiobooks.isPlaying {
                audiobooks.play()
                started = .books
            }
        case "spotify":
            if spotify.hasTrack, !spotify.isPlaying {
                spotify.togglePlayPause()
                started = .spotify
            }
        default:
            break
        }
    }

    /// Ends the session early.
    func stop() {
        timer.cancel()
        finish()
    }

    private func finish() {
        guard isActive else { return }
        isActive = false
        if let startedAt {
            let end = Date()
            let minutes = min(plannedMinutes, Int((end.timeIntervalSince(startedAt) / 60).rounded()))
            if minutes >= 1 {
                var all = FocusService.totals()
                let key = FocusService.dayKey()
                all[key, default: 0] += minutes
                // Keep a month of totals.
                if all.count > 31 { for old in all.keys.sorted().prefix(all.count - 31) { all[old] = nil } }
                UserDefaults.standard.set(all, forKey: Prefs.focusTotals)
                todayMinutes = all[key] ?? minutes
                completed.send((startedAt, end, minutes))
            }
        }
        startedAt = nil
        if changedDoNotDisturb {
            changedDoNotDisturb = false
            runShortcut(FocusService.offShortcut)
        }
        switch started {
        case .some(.books):
            if audiobooks.isPlaying { audiobooks.pause() }
        case .some(.spotify):
            if spotify.isPlaying { spotify.togglePlayPause() }
        default:
            break
        }
        started = nil
    }

    private func runShortcut(_ name: String) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            process.arguments = ["run", name]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            var failed = true
            if (try? process.run()) != nil {
                process.waitUntilExit()
                failed = process.terminationStatus != 0
            }
            Diagnostics.note("focus: shortcut '\(name)' \(failed ? "failed" : "ran")")
            DispatchQueue.main.async { self?.shortcutProblem = failed }
        }
    }
}

// MARK: - Keyboard media keys

/// Sees the keyboard's play / next / previous keys before macOS acts on them, so Isla can
/// answer the play key itself instead of macOS opening Music. Needs Accessibility permission.
final class MediaKeyTap: ObservableObject {
    enum Key {
        case play
        case next
        case previous
        case volumeUp
        case volumeDown
        case mute
        case brightnessUp
        case brightnessDown
    }

    @Published private(set) var isActive = false

    /// Return true to take the key; false lets macOS handle it as usual. `fine` is true while
    /// Option and Shift are held (quarter steps for volume and brightness).
    var handler: (Key, Bool) -> Bool = { _, _ in false }

    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var swallowed: Set<Int> = []
    private var retry: Timer?

    func start(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        if AXIsProcessTrustedWithOptions(options) {
            install()
            return
        }
        Diagnostics.note("media keys: waiting for Accessibility permission")
        retry?.invalidate()
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] timer in
            guard AXIsProcessTrusted() else { return }
            timer.invalidate()
            self?.install()
        }
        RunLoop.main.add(timer, forMode: .common)
        retry = timer
    }

    private func install() {
        guard tap == nil else { return }
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let owner = Unmanaged<MediaKeyTap>.fromOpaque(refcon).takeUnretainedValue()
            return owner.handle(type: type, event: event)
        }
        // 14 is the "system defined" event type that carries media keys.
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(1 << 14), callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque())
        else {
            Diagnostics.note("media keys: could not create the event tap; trying again shortly")
            // Right after the app is replaced or relaunched this can fail once; keep trying.
            retry?.invalidate()
            let timer = Timer(timeInterval: 3, repeats: false) { [weak self] _ in self?.install() }
            RunLoop.main.add(timer, forMode: .common)
            retry = timer
            return
        }
        tap = port
        let runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
        source = runLoopSource
        CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
        isActive = true
        Diagnostics.note("media keys: active")
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        let pass = Unmanaged.passUnretained(event)
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return pass
        }
        guard type.rawValue == 14, let nsEvent = NSEvent(cgEvent: event), nsEvent.subtype.rawValue == 8 else { return pass }
        let code = (nsEvent.data1 & 0xFFFF0000) >> 16
        let isDown = ((nsEvent.data1 & 0xFF00) >> 8) == 0xA
        let flags = event.flags
        let fine = flags.contains(.maskAlternate) && flags.contains(.maskShift)
        let key: Key
        switch code {
        case 0: key = .volumeUp
        case 1: key = .volumeDown
        case 2: key = .brightnessUp
        case 3: key = .brightnessDown
        case 7: key = .mute
        case 16: key = .play
        case 17, 19: key = .next
        case 18, 20: key = .previous
        default: return pass
        }
        // Volume and brightness act on every repeat while held; the rest act once per press.
        let repeats = code <= 3
        if isDown {
            if !repeats, swallowed.contains(code) { return nil }
            if handler(key, fine) {
                swallowed.insert(code)
                return nil
            }
            return pass
        }
        return swallowed.remove(code) != nil ? nil : pass
    }
}
