import AppKit
import Combine
import EventKit
import IOKit.ps
import SwiftUI

// MARK: - Timer

final class TimerService: ObservableObject {
    @Published private(set) var remaining = 0
    @Published private(set) var total = 0
    @Published private(set) var isRunning = false

    let finished = PassthroughSubject<Void, Never>()

    private var endDate: Date?
    private var ticker: Timer?

    var text: String { formatClock(Double(remaining)) }
    var progress: Double { total > 0 ? 1 - Double(remaining) / Double(total) : 0 }

    func start(minutes: Int) {
        let seconds = max(1, minutes) * 60
        total = seconds
        remaining = seconds
        endDate = Date().addingTimeInterval(Double(seconds))
        isRunning = true
        ticker?.invalidate()
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        ticker = t
    }

    func cancel() {
        ticker?.invalidate()
        ticker = nil
        endDate = nil
        isRunning = false
        remaining = 0
    }

    private func tick() {
        guard let endDate else { return }
        let left = Int(endDate.timeIntervalSinceNow.rounded(.up))
        if left <= 0 {
            cancel()
            finished.send()
        } else if left != remaining {
            remaining = left
        }
    }
}

// MARK: - Battery

final class BatteryService: ObservableObject {
    @Published private(set) var hasBattery = false
    @Published private(set) var percent = 100
    @Published private(set) var isPluggedIn = false
    @Published private(set) var isCharging = false

    enum Event {
        case pluggedIn(Int)
        case unplugged(Int)
        case low(Int)
    }

    let events = PassthroughSubject<Event, Never>()
    private var primed = false
    private var warnedLow = false

    var symbolName: String {
        if isCharging || isPluggedIn { return "battery.100.bolt" }
        switch percent {
        case 88...: return "battery.100"
        case 63...: return "battery.75"
        case 38...: return "battery.50"
        case 13...: return "battery.25"
        default: return "battery.0"
        }
    }

    func start() {
        refresh()
        let context = Unmanaged.passUnretained(self).toOpaque()
        let callback: IOPowerSourceCallbackType = { context in
            guard let context else { return }
            let service = Unmanaged<BatteryService>.fromOpaque(context).takeUnretainedValue()
            DispatchQueue.main.async { service.refresh() }
        }
        if let source = IOPSNotificationCreateRunLoopSource(callback, context)?.takeRetainedValue() {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        }
    }

    private func refresh() {
        guard
            let info = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
            let list = IOPSCopyPowerSourcesList(info)?.takeRetainedValue() as? [CFTypeRef]
        else { return }

        for source in list {
            guard
                let description = IOPSGetPowerSourceDescription(info, source)?.takeUnretainedValue() as? [String: Any],
                (description[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType
            else { continue }

            let current = (description[kIOPSCurrentCapacityKey] as? Int) ?? 0
            let maximum = (description[kIOPSMaxCapacityKey] as? Int) ?? 100
            let newPercent = maximum > 0 ? Int((Double(current) / Double(maximum) * 100).rounded()) : 0
            let plugged = (description[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
            let charging = (description[kIOPSIsChargingKey] as? Bool) ?? false

            let wasPlugged = isPluggedIn
            hasBattery = true
            percent = newPercent
            isPluggedIn = plugged
            isCharging = charging

            if primed, plugged != wasPlugged {
                events.send(plugged ? .pluggedIn(newPercent) : .unplugged(newPercent))
            }
            if plugged {
                warnedLow = false
            } else if primed, newPercent <= 20, !warnedLow {
                warnedLow = true
                events.send(.low(newPercent))
            }
            primed = true
            return
        }
    }
}

// MARK: - Calendar

struct DayEvent: Identifiable {
    let id: String
    let title: String
    let start: Date
    let end: Date
    let isAllDay: Bool
    let color: Color
    let joinURL: URL?
}

final class CalendarService: ObservableObject {
    @Published private(set) var authorized = false
    @Published private(set) var denied = false
    @Published private(set) var events: [DayEvent] = []
    /// Fires once per event, ten minutes before it starts and again when it starts.
    let reminder = PassthroughSubject<(event: DayEvent, starting: Bool), Never>()
    private var reminded: Set<String> = []
    private var refreshTimer: Timer?

    private let store = EKEventStore()
    private var observer: NSObjectProtocol?

    init() {
        let status = EKEventStore.authorizationStatus(for: .event)
        authorized = status == .fullAccess
        denied = status == .denied || status == .restricted
        observer = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged, object: store, queue: .main
        ) { [weak self] _ in
            self?.refresh()
        }
        let timer = Timer(timeInterval: 30, repeats: true) { [weak self] _ in
            self?.refresh()
            self?.checkReminders()
        }
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
    }

    /// The next timed event starting within `minutes`, if any.
    func upcoming(within minutes: Double, now: Date = Date()) -> DayEvent? {
        events.first { !$0.isAllDay && $0.start > now && $0.start.timeIntervalSince(now) <= minutes * 60 }
    }

    private func checkReminders() {
        let now = Date()
        for event in events where !event.isAllDay {
            let until = event.start.timeIntervalSince(now)
            if until > 0, until <= 600, !reminded.contains(event.id + "-soon") {
                reminded.insert(event.id + "-soon")
                reminder.send((event, false))
            } else if until <= 0, until > -60, !reminded.contains(event.id + "-now") {
                reminded.insert(event.id + "-now")
                reminder.send((event, true))
            }
        }
    }

    private static func meetingLink(for event: EKEvent) -> URL? {
        let hosts = ["zoom.us", "meet.google.com", "teams.microsoft.com", "teams.live.com", "webex.com", "whereby.com"]
        if let url = event.url, let host = url.host, hosts.contains(where: { host.contains($0) }) { return url }
        let text = [event.location, event.notes].compactMap { $0 }.joined(separator: " ")
        guard let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue) else { return nil }
        let matches = detector.matches(in: text, range: NSRange(text.startIndex..., in: text))
        for match in matches {
            if let url = match.url, let host = url.host, hosts.contains(where: { host.contains($0) }) { return url }
        }
        return nil
    }

    func requestAccess() {
        store.requestFullAccessToEvents { [weak self] granted, _ in
            DispatchQueue.main.async {
                self?.authorized = granted
                self?.denied = !granted
                self?.refresh()
            }
        }
    }

    /// Opens Notion Calendar if it is installed, otherwise the system Calendar.
    func openCalendarApp() {
        let candidates = ["com.cron.electron", "com.apple.iCal"]
        for id in candidates {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                return
            }
        }
    }

    // MARK: Adding events from quick capture

    /// Calendars Isla can add to, for the picker in Settings.
    var writableCalendars: [(id: String, title: String, account: String)] {
        guard authorized else { return [] }
        return store.calendars(for: .event)
            .filter(\.allowsContentModifications)
            .map { (id: $0.calendarIdentifier, title: $0.title, account: $0.source.title) }
            .sorted { ($0.account, $0.title) < ($1.account, $1.title) }
    }

    private var targetCalendar: EKCalendar? {
        let chosen = UserDefaults.standard.string(forKey: Prefs.captureCalendarID) ?? ""
        if !chosen.isEmpty, let calendar = store.calendar(withIdentifier: chosen), calendar.allowsContentModifications {
            return calendar
        }
        return store.defaultCalendarForNewEvents
    }

    /// Adds an event and returns its identifier, or a reason it couldn't.
    func addEvent(_ time: CaptureTime, notes: String) -> Result<String, CalendarWriteError> {
        guard authorized else { return .failure(.noAccess) }
        guard let calendar = targetCalendar else { return .failure(.noCalendar) }
        let event = EKEvent(eventStore: store)
        event.calendar = calendar
        event.title = time.title
        event.startDate = time.start
        event.endDate = time.end
        event.isAllDay = time.allDay
        event.notes = notes
        do {
            try store.save(event, span: .thisEvent, commit: true)
            Diagnostics.note("calendar: added '\(time.title)' \(time.allDay ? "all day" : "") \(time.start) to \(calendar.title)")
            refresh()
            return event.eventIdentifier.map { .success($0) } ?? .failure(.saveFailed)
        } catch {
            Diagnostics.note("calendar: couldn't add event: \(error.localizedDescription)")
            return .failure(.saveFailed)
        }
    }

    func removeEvent(id: String) {
        guard let event = store.event(withIdentifier: id) else { return }
        try? store.remove(event, span: .thisEvent, commit: true)
        refresh()
    }

    enum CalendarWriteError: Error {
        case noAccess, noCalendar, saveFailed

        var message: String {
            switch self {
            case .noAccess: return "Calendar access is off"
            case .noCalendar: return "No calendar to add to"
            case .saveFailed: return "Couldn't add to Calendar"
            }
        }
    }

    /// Whether macOS has any calendar account for Isla to read.
    var hasCalendars: Bool { authorized && !store.calendars(for: .event).isEmpty }

    /// The rest of today's events, soonest first.
    private let fetchQueue = DispatchQueue(label: "isla.calendar", qos: .userInitiated)

    /// Reads the rest of today's events off the main thread, so opening the island never waits on it.
    func refresh() {
        guard authorized else { return }
        let store = self.store
        fetchQueue.async { [weak self] in
            let now = Date()
            let calendar = Calendar.current
            guard let end = calendar.date(byAdding: .day, value: 1, to: calendar.startOfDay(for: now)) else { return }
            let predicate = store.predicateForEvents(withStart: now, end: end, calendars: nil)
            let upcoming = store.events(matching: predicate).sorted { $0.startDate < $1.startDate }
            let found = upcoming.prefix(3).enumerated().map { index, event in
                DayEvent(
                    id: "\(event.eventIdentifier ?? "\(index)")-\(Int(event.startDate.timeIntervalSince1970))",
                    title: event.title ?? "Event",
                    start: event.startDate,
                    end: event.endDate,
                    isAllDay: event.isAllDay,
                    color: Color(nsColor: event.calendar.color),
                    joinURL: CalendarService.meetingLink(for: event)
                )
            }
            DispatchQueue.main.async {
                guard let self else { return }
                // Publishing only real changes keeps the island from redrawing for nothing.
                let same = self.events.count == found.count && zip(self.events, found).allSatisfy {
                    $0.id == $1.id && $0.title == $1.title && $0.end == $1.end && $0.joinURL == $1.joinURL
                }
                if !same { self.events = found }
            }
        }
    }
}

// MARK: - Shelf

struct ShelfItem: Identifiable, Equatable {
    let url: URL
    var id: String { url.path }
    var name: String { url.lastPathComponent }
    var icon: NSImage { NSWorkspace.shared.icon(forFile: url.path) }
}

/// Files parked in the island. Only their locations are remembered; nothing is copied.
final class ShelfStore: ObservableObject {
    @Published private(set) var items: [ShelfItem] = []

    init() {
        let paths = UserDefaults.standard.stringArray(forKey: Prefs.shelfPaths) ?? []
        items = paths
            .filter { FileManager.default.fileExists(atPath: $0) }
            .map { ShelfItem(url: URL(fileURLWithPath: $0)) }
    }

    func add(_ url: URL) {
        guard url.isFileURL, !items.contains(where: { $0.url.path == url.path }) else { return }
        items.append(ShelfItem(url: url))
        save()
    }

    func add(providers: [NSItemProvider]) {
        for provider in providers where provider.canLoadObject(ofClass: URL.self) {
            _ = provider.loadObject(ofClass: URL.self) { [weak self] url, _ in
                guard let url else { return }
                DispatchQueue.main.async { self?.add(url) }
            }
        }
    }

    func remove(_ item: ShelfItem) {
        items.removeAll { $0.id == item.id }
        save()
    }

    func clear() {
        items.removeAll()
        save()
    }

    func open(_ item: ShelfItem) {
        NSWorkspace.shared.open(item.url)
    }

    func reveal(_ item: ShelfItem) {
        NSWorkspace.shared.activateFileViewerSelecting([item.url])
    }

    func airDropAll() {
        let urls = items.map(\.url)
        guard !urls.isEmpty, let service = NSSharingService(named: .sendViaAirDrop) else { return }
        NSApp.activate(ignoringOtherApps: true)
        service.perform(withItems: urls)
    }

    private func save() {
        UserDefaults.standard.set(items.map(\.url.path), forKey: Prefs.shelfPaths)
    }
}
