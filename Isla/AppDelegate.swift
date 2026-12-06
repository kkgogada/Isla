import AppKit
import Carbon.HIToolbox
import Combine
import ServiceManagement
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private let media = NowPlayingService()
    private let timer = TimerService()
    private let battery = BatteryService()
    private let calendar = CalendarService()
    private let shelf = ShelfStore()
    private let weather = WeatherService()
    private let audiobooks = AudiobookService()
    private let bluetooth = BluetoothService()
    private let clipboard = ClipboardStore()
    private let downloads = DownloadWatcher()
    private let capture = CaptureService()
    private var focus: FocusService!
    private var captureHotKey: HotKey?
    private let mediaKeys = MediaKeyTap()
    private let reminders = ReminderService()
    private let distractions = DistractionGuard()
    private let screenshots = ScreenshotWatcher()
    private var reminderQueue: [IslaReminder] = []
    private let spotify = WebPlayer(home: URL(string: "https://open.spotify.com/")!)

    private var model: NotchViewModel!
    private var notch: NotchWindowController!
    private var settingsWindow: NSWindow?
    private var bag = Set<AnyCancellable>()

    func applicationDidFinishLaunching(_ notification: Notification) {
        Prefs.registerDefaults()

        // The newest launch wins, so replacing or rebuilding the app never leaves two islands.
        if let id = Bundle.main.bundleIdentifier {
            for other in NSRunningApplication.runningApplications(withBundleIdentifier: id)
            where other.processIdentifier != ProcessInfo.processInfo.processIdentifier {
                other.terminate()
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    if !other.isTerminated { other.forceTerminate() }
                }
            }
        }

        focus = FocusService(timer: timer, audiobooks: audiobooks, spotify: spotify)
        model = NotchViewModel(media: media, timer: timer, battery: battery, calendar: calendar, shelf: shelf, weather: weather,
            audiobooks: audiobooks, spotify: spotify, clipboard: clipboard,
            downloads: downloads, capture: capture, focus: focus)
        model.showSettings = { [weak self] in self?.openSettings() }
        notch = NotchWindowController(model: model)
        notch.show()

        wireBanners()

        media.start()
        battery.start()
        calendar.refresh()
        weather.start()
        bluetooth.start()
        clipboard.start()
        if Prefs.bool(Prefs.downloadIndicator) { downloads.start() }
        // Control-Option-Space drops the capture field out of the notch from anywhere.
        captureHotKey = HotKey(keyCode: kVK_Space, modifiers: controlKey | optionKey) { [weak self] in
            guard let self else { return }
            if self.model.capturing { self.model.endCapture(saving: nil) } else { self.model.beginCapture() }
        }

        // One audio at a time: whichever source starts last pauses all the others, including
        // apps outside Isla (a browser tab, Music…).
        audiobooks.willPlay = { [weak self] in self?.pauseOthers(except: .books) }
        spotify.userPresent = { [weak self] in
            guard let self else { return false }
            return self.model.state == .open && self.model.tab == .spotify
        }
        spotify.othersPlaying = { [weak self] in
            guard let self else { return false }
            let outside = self.media.isPlaying && self.media.bundleID != nil
                && !NowPlayingService.isIsla(self.media.bundleID)
            return outside || self.audiobooks.isPlaying
        }
        spotify.$isPlaying
            .removeDuplicates()
            .sink { [weak self] playing in
                if playing { self?.pauseOthers(except: .spotify) }
            }
            .store(in: &bag)
        media.$isPlaying.combineLatest(media.$bundleID)
            .removeDuplicates { $0.0 == $1.0 && $0.1 == $1.1 }
            .sink { [weak self] playing, bundleID in
                guard let self, playing, let bundleID, !NowPlayingService.isIsla(bundleID) else { return }
                // Right after Isla starts something, macOS can still briefly report the app it
                // just paused as playing; that isn't a new start.
                guard Date().timeIntervalSince(self.lastIslaStart) > 2 else { return }
                Diagnostics.note("players: \(bundleID) started, pausing Isla's players")
                self.pauseOthers(except: .system)
            }
            .store(in: &bag)
        media.openSelf = { [weak self] in
            guard let self else { return }
            self.model.open(tab: self.audiobooks.isPlaying ? .books : .spotify)
        }
        // Media keys: remember which of Isla's players ran last, and send the play key there.
        // Each source is stamped whenever it starts or stops, so the stamp is the last moment it
        // was heard. The stamps are saved, so "the last thing" survives restarting Isla.
        audiobooks.$isPlaying.removeDuplicates().dropFirst().sink { playing in
            LastHeard.stamp(.books)
            if playing { UserDefaults.standard.set("books", forKey: Prefs.lastSource) }
        }.store(in: &bag)
        spotify.$isPlaying.removeDuplicates().dropFirst().sink { [weak self] playing in
            LastHeard.stamp(.spotify)
            self?.audiobooks.otherPlayerActive = playing
            if playing { UserDefaults.standard.set("spotify", forKey: Prefs.lastSource) }
        }.store(in: &bag)
        // While Spotify is the active player, macOS is told about the song, not the paused book.
        spotify.$title.combineLatest(spotify.$artwork, spotify.$isPlaying)
            .debounce(for: .milliseconds(200), scheduler: RunLoop.main)
            .sink { [weak self] _, _, _ in
                guard let self else { return }
                self.audiobooks.setOtherNowPlaying(
                    title: self.spotify.title, artist: self.spotify.artist, artwork: self.spotify.artwork,
                    duration: self.spotify.duration, elapsed: self.spotify.elapsed())
            }.store(in: &bag)
        media.$isPlaying.removeDuplicates().dropFirst().sink { [weak self] _ in
            // Only a real other app counts, and not the moment macOS reports Isla's own audio
            // before it says whose it is.
            guard let self, let id = self.media.bundleID, !NowPlayingService.isIsla(id),
                  !self.audiobooks.isPlaying, !self.spotify.isPlaying else { return }
            LastHeard.stamp(.outside)
        }.store(in: &bag)
        // Headphone and Control Center buttons. macOS doesn't always know Isla is playing (hidden
        // mode tells it nothing), and then sends "play" for a press that means "pause". So every
        // one of these is decided by what Isla is actually doing, not by which command arrived.
        audiobooks.onRemotePlay = { [weak self] in self?.handleRemote("play") }
        audiobooks.onRemotePause = { [weak self] in self?.handleRemote("pause") }
        audiobooks.onRemoteToggle = { [weak self] in self?.handleRemote("toggle") }
        audiobooks.onRemoteNext = { [weak self] in
            guard let self else { return }
            if self.lastSourceIsBooks { self.audiobooks.nextChapter() } else { self.spotify.next() }
        }
        audiobooks.onRemotePrevious = { [weak self] in
            guard let self else { return }
            if self.lastSourceIsBooks { self.audiobooks.previousChapter() } else { self.spotify.previous() }
        }
        audiobooks.activateRemoteCommands()

        // The keys themselves are also read directly, because macOS otherwise opens Music when
        // nothing has registered as playing.
        mediaKeys.handler = { [weak self] key, fine in
            guard let self else { return false }
            switch key {
            case .volumeUp, .volumeDown, .mute:
                // Hidden mode leaves these keys to macOS, so its own overlay shows as usual.
                guard Prefs.bool(Prefs.levelHUD), !self.model.hidden else { return false }
                let direction: Bool? = key == .mute ? nil : key == .volumeUp
                guard let level = SystemAudio.apply(up: direction, fine: fine) else { return false }
                self.model.showLevel(level)
                return true
            case .brightnessUp, .brightnessDown:
                guard Prefs.bool(Prefs.levelHUD), !self.model.hidden,
                      let level = DisplayBrightness.apply(up: key == .brightnessUp, fine: fine) else { return false }
                self.model.showLevel(level)
                return true
            case .play:
                Diagnostics.note("play key pressed")
                if self.audiobooks.isPlaying {
                    self.audiobooks.pause()
                    return true
                }
                if self.spotify.isPlaying {
                    self.spotify.pause()
                    return true
                }
                // Something outside Isla is playing, or is paused and still the current player
                // (a browser video, say): leave the key to macOS.
                let outsideIsla = self.media.hasTrack && self.media.bundleID != nil && !NowPlayingService.isIsla(self.media.bundleID)
                // Another app really is playing: macOS pauses it. (If macOS still lists Isla as playing
                // from before a restart, that's stale, and passing the key on would open Music.)
                if self.media.isPlaying, !NowPlayingService.isIsla(self.media.bundleID) { return false }
                // Nothing is playing. Isla always answers the key itself from here: left to macOS,
                // it opens Music whenever no other app claims it.
                let islaLast = max(LastHeard.time(.books), LastHeard.time(.spotify))
                if outsideIsla, LastHeard.time(.outside) > islaLast {
                    // Another app (a browser video, say) was heard more recently: resume that one.
                    Diagnostics.note("play key: resuming \(self.media.bundleID ?? "the other app")")
                    self.media.sendRaw("0")
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                        guard let self, !self.media.isPlaying, !self.audiobooks.isPlaying, !self.spotify.isPlaying,
                              !self.spotify.isStarting else { return }
                        // It didn't start (its tab may be gone): fall back to Isla's last.
                        Diagnostics.note("play key: the other app didn't start")
                        self.resumeLastPlayed()
                    }
                    return true
                }
                self.resumeLastPlayed()
                return true
            case .next:
                if self.audiobooks.isPlaying {
                    self.audiobooks.nextChapter()
                    return true
                }
                if self.spotify.isPlaying {
                    self.spotify.next()
                    return true
                }
                return false
            case .previous:
                if self.audiobooks.isPlaying {
                    self.audiobooks.previousChapter()
                    return true
                }
                if self.spotify.isPlaying {
                    self.spotify.previous()
                    return true
                }
                return false
            }
        }
        Diagnostics.note("—— Isla started (\(Bundle.main.bundlePath)) ——")
        mediaKeys.start(prompt: true)

        // Reminders: captured lines with a time drop back out of the notch when due. If the
        // island is busy (open, or showing something else), they wait and retry.
        model.addReminder = { [reminders] text, due in reminders.add(text, due: due) }
        audiobooks.concealed = model.hidden
        model.$hidden.removeDuplicates().sink { [weak self] hidden in
            self?.audiobooks.concealed = hidden
            Diagnostics.note("hidden mode: \(hidden)")
        }.store(in: &bag)
        model.removeReminder = { [reminders] reminder in reminders.remove(reminder) }
        reminders.fired.sink { [weak self] reminder in
            self?.reminderQueue.append(reminder)
            self?.deliverReminders()
        }.store(in: &bag)
        reminders.start()
        let reminderRetry = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.deliverReminders() }
        RunLoop.main.add(reminderRetry, forMode: .common)

        // Focus log in today's Obsidian daily note.
        focus.completed.sink { [weak self] session in
            guard let self, Prefs.bool(Prefs.focusLog), let vault = self.capture.vaultPath else { return }
            let times = "\(session.start.formatted(date: .omitted, time: .shortened))–\(session.end.formatted(date: .omitted, time: .shortened))"
            let total = self.focus.todayMinutes
            let totalText = total >= 60 ? "\(total / 60)h \(total % 60)m" : "\(total)m"
            DailyNote.append("- Focus \(session.minutes) min, \(times) (today: \(totalText))", vault: vault)
        }.store(in: &bag)

        // Distraction nudges during focus sessions.
        distractions.isFocusing = { [weak self] in self?.focus.isActive ?? false }
        distractions.hit.sink { [weak self] hit in
            guard let self else { return }
            let back = hit.returnTo
            self.model.showSneak(
                SneakContent(
                    symbol: "scope", title: "Focus · \(self.focus.remainingText) left", subtitle: hit.name, tint: .orange,
                    actionTitle: back == nil ? nil : "Back",
                    action: back.map { app in { _ = app.activate() } }),
                duration: 5, evenInFullScreen: true)
        }.store(in: &bag)
        distractions.start()

        // New screenshots land on the shelf.
        screenshots.captured.sink { [weak self] url in
            guard let self else { return }
            self.shelf.add(url)
            Diagnostics.note("screenshot: on shelf \(url.lastPathComponent) (shelf \(self.shelf.items.count))")
            self.model.showSneak(SneakContent(symbol: "camera.viewfinder", title: "Screenshot on the shelf", subtitle: nil, tint: .white))
        }.store(in: &bag)
        screenshots.start()

        // Sources that have been used before are made ready in the background.
        if UserDefaults.standard.string(forKey: Prefs.lastBook) != nil { audiobooks.loadLibraryIfNeeded() }
        if Prefs.bool(Prefs.spotifyUsed) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.spotify.loadIfNeeded() }
        }

        Diagnostics.start(
            status: { [weak self] in
                guard let self else { return [] }
                var lines: [String] = self.notch.diagnosticLines()
                lines.append("hidden \(self.model.hidden) | state \(self.model.state) hovering \(self.model.isHovering) tab \(self.model.tab) notch \(self.model.notchSize) physical \(self.model.hasPhysicalNotch) size \(self.model.currentSize)")
                lines.append("media title '\(self.media.title)' artist '\(self.media.artist)' playing \(self.media.isPlaying) duration \(self.media.duration) elapsed \(self.media.elapsed()) app \(self.media.bundleID ?? "-") artwork \(self.media.artwork != nil) island \(self.media.showInIsland) missing \(self.media.adapterMissing)")
                lines.append("battery \(self.battery.hasBattery) \(self.battery.percent)% plugged \(self.battery.isPluggedIn) | calendar authorized \(self.calendar.authorized) events \(self.calendar.events.count) | calendars \(self.calendar.hasCalendars) | weather \(self.weather.status) \(String(describing: self.weather.reading?.temperature)) | shelf \(self.shelf.items.count)")
                lines.append("books \(self.audiobooks.status) count \(self.audiobooks.books.count) current '\(self.audiobooks.current?.title ?? "-")' chapters \(self.audiobooks.chapters.count) at \(self.audiobooks.chapterIndex) time \(Int(self.audiobooks.time)) playing \(self.audiobooks.isPlaying) speed \(self.audiobooks.speed)")
                lines.append("mediaKeys active \(self.mediaKeys.isActive)")
                lines.append("focus \(self.focus.isActive) shortcutProblem \(self.focus.shortcutProblem) | vault \(self.capture.vaultPath ?? "-") | clipboard \(self.clipboard.items.count) | download \(self.downloads.sizeText) | upcoming \(self.model.upcomingEvent?.title ?? "-")")
                lines.append("sources \(self.model.sources) active \(String(describing: self.model.activeSource)) banner \(self.model.deviceBanner?.name ?? "-") | spotify track '\(self.spotify.title)' by '\(self.spotify.artist)' playing \(self.spotify.isPlaying) dur \(Int(self.spotify.duration)) | \(self.spotify.debugState)")
                lines.append("web loaded \(self.spotify.hasLoaded) loading \(self.spotify.isLoading) url \(self.spotify.hasLoaded ? (self.spotify.webView.url?.absoluteString ?? "-") : "-") failure \(self.spotify.failure ?? "-") probe \(self.spotify.protectedPlayback) | timer \(self.timer.isRunning)")
                return lines
            },
            snapshot: { [weak self] in self?.notch.snapshotPNG() },
            command: { [weak self] line in self?.runDiagnosticCommand(line) })
    }

    private func deliverReminders() {
        guard let next = reminderQueue.first else { return }
        let shown = model.showSneak(
            SneakContent(symbol: "bell.fill", title: next.text, subtitle: "Reminder", tint: .yellow),
            duration: 12, evenInFullScreen: true)
        if shown {
            Diagnostics.note("reminder: shown '\(next.text)' due \(next.due.formatted(date: .omitted, time: .standard))")
            reminderQueue.removeFirst()
            NSSound(named: "Ping")?.play()
            Haptics.thud()
        }
    }

    private var lastIslaStart = Date.distantPast

    private func pauseOthers(except source: PlayerSource) {
        if source != .system { lastIslaStart = Date() }
        if source != .books, audiobooks.isPlaying {
            Diagnostics.note("players: pausing audiobook for \(source)")
            audiobooks.pause()
        }
        if source != .spotify, spotify.isPlaying {
            Diagnostics.note("players: pausing Spotify for \(source)")
            spotify.pause()
        }
        if source != .system, media.isPlaying, let id = media.bundleID, !NowPlayingService.isIsla(id) {
            Diagnostics.note("players: pausing \(id) for \(source)")
            media.pause()
        }
    }

    /// Whether the audiobook, not Spotify, is what Isla played most recently.
    private var booksWereLast: Bool {
        let books = LastHeard.time(.books), spotify = LastHeard.time(.spotify)
        if books == spotify { return UserDefaults.standard.string(forKey: Prefs.lastSource) == "books" }
        return books > spotify
    }

    private var lastSourceIsBooks: Bool { booksWereLast && audiobooks.current != nil }

    /// The play key with nothing playing: the last book or Spotify, whichever ran most recently;
    /// failing both, Spotify's daylist.
    private var savedHeard: [LastHeard.Source: Double]?
    private var lastRemoteCommand = Date.distantPast
    private var lastRemotePause = Date.distantPast

    private func handleRemote(_ command: String) {
        let now = Date()
        // One press can arrive as two commands; act on the first only.
        guard now.timeIntervalSince(lastRemoteCommand) > 0.4 else {
            Diagnostics.note("remote: \(command) ignored (duplicate)")
            return
        }
        lastRemoteCommand = now
        let playing = audiobooks.isPlaying || spotify.isPlaying
        Diagnostics.note("remote: \(command) while \(playing ? "playing" : "paused")")
        if playing {
            // Any button press while Isla is playing pauses, including a "play" macOS sent
            // because it thought Isla was stopped.
            if audiobooks.isPlaying { audiobooks.pause() }
            if spotify.isPlaying { spotify.pause() }
            spotify.denyStarts()
            lastRemotePause = now
        } else if command == "pause" {
            spotify.denyStarts()
        } else if now.timeIntervalSince(lastRemotePause) > 1 {
            resumeLastPlayed()
        }
    }

    private func resumeLastPlayed() {
        let books = booksWereLast
        Diagnostics.note("resume: last heard \(books ? "audiobook" : "spotify")")
        if books, audiobooks.resumeLast() {
            spotify.denyStarts()
            return
        }
        pauseOthers(except: .spotify)
        spotify.resumeOrPlayDaylist()
    }

    private func runDiagnosticCommand(_ line: String) {
        let parts = line.split(separator: " ", maxSplits: 1).map(String.init)
        let argument = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "open":
            model.open(tab: NotchTab(rawValue: argument) ?? .home)
        case "close":
            model.close()
        case "hidden":
            model.hidden = argument != "off"
        case "book":
            if let index = Int(argument), audiobooks.books.indices.contains(index) {
                audiobooks.select(audiobooks.books[index], autoplay: false)
            }
        case "bookplay":
            audiobooks.play()
        case "bookpause":
            audiobooks.pause()
        case "bookskip":
            audiobooks.skip(Double(argument) ?? 30)
        case "booknext":
            audiobooks.nextChapter()
        case "bookspeed":
            audiobooks.setSpeed(Float(argument) ?? 1)
        case "bookfiles":
            for book in audiobooks.books.prefix(30) {
                Diagnostics.note("bookfile [\(book.group)] \(book.id) x\(book.files.count)")
            }
        case "shotinfo":
            Diagnostics.note(screenshots.summary)
            DispatchQueue.global().async {
                let lines = ScreenshotWatcher.describeLocation()
                DispatchQueue.main.async { lines.forEach(Diagnostics.note) }
            }
        case "tabstrip":
            let id = argument.isEmpty ? "com.google.Chrome" : argument
            DispatchQueue.global().async {
                let lines = AudibleTab.describe(bundleID: id)
                DispatchQueue.main.async { lines.forEach { Diagnostics.note("tabstrip: " + $0) } }
            }
        case "snapshot":
            Diagnostics.snapshotRequested = true
        case "remotetest":
            // Silently: play the book, send a system command the way headphones would, and report
            // whether Isla ended up paused. Then put the sound and the place in the book back.
            let command = argument.isEmpty ? "0" : argument
            let wasMuted = SystemAudio.current()?.muted ?? false
            let heard = LastHeard.snapshot()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { LastHeard.restore(heard) }
            let place = audiobooks.time
            SystemAudio.muteForTest(true)
            audiobooks.play()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
                guard let self else { return }
                Diagnostics.note("remotetest: sending \(command) while book playing=\(self.audiobooks.isPlaying)")
                self.media.sendRaw(command)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                guard let self else { return }
                Diagnostics.note("remotetest: result book playing=\(self.audiobooks.isPlaying) spotify playing=\(self.spotify.isPlaying)")
                if self.audiobooks.isPlaying { self.audiobooks.pause() }
                if self.spotify.isPlaying { self.spotify.pause() }
                self.audiobooks.skip(place - self.audiobooks.time)
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { SystemAudio.muteForTest(wasMuted) }
            }
        case "mute":
            SystemAudio.muteForTest(argument != "off")
        case "heard":
            if argument == "save" { savedHeard = LastHeard.snapshot() } else if let savedHeard { LastHeard.restore(savedHeard) }
        case "playkey":
            Diagnostics.note("test: play key → handled by Isla: \(mediaKeys.handler(.play, false))")
        case "spotifybreak":
            spotify.breakForTest()
        case "endtest":
            // Silently: start Spotify, jump to the last seconds of the song, and watch whether the
            // next one starts. Then pause and put the sound and "last heard" back.
            let wasMuted = SystemAudio.current()?.muted ?? false
            let heard = LastHeard.snapshot()
            SystemAudio.muteForTest(true)
            spotify.resumeOrPlayDaylist()
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                guard let self else { return }
                Diagnostics.note("endtest: playing=\(self.spotify.isPlaying), jumping to the end of '\(self.spotify.title)' (\(Int(self.spotify.duration))s)")
                self.spotify.seek(to: max(0, self.spotify.duration - 6))
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + (Double(argument) ?? 60)) { [weak self] in
                guard let self else { return }
                Diagnostics.note("endtest: result playing=\(self.spotify.isPlaying) on '\(self.spotify.title)'")
                self.spotify.pause()
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                    SystemAudio.muteForTest(wasMuted)
                    LastHeard.restore(heard)
                }
            }
        case "spotifystale":
            spotify.ageForTest()
        case "spotifyprobe":
            spotify.probe()
        case "lastheard":
            Diagnostics.note("last heard: books \(Int(-LastHeard.time(.books).timeIntervalSinceNow))s ago, spotify \(Int(-LastHeard.time(.spotify).timeIntervalSinceNow))s ago, outside \(Int(-LastHeard.time(.outside).timeIntervalSinceNow))s ago → \(booksWereLast ? "audiobook" : "spotify")")
        case "starttest":
            // Silently: ask Spotify to play the way the play key does, report how long it took,
            // then pause it and put the sound and "last heard" back.
            let wasMuted = SystemAudio.current()?.muted ?? false
            let heard = LastHeard.snapshot()
            SystemAudio.muteForTest(true)
            let began = Date()
            spotify.resumeOrPlayDaylist()
            var reported = false
            for i in 1...70 {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(i)) { [weak self] in
                    guard let self, !reported else { return }
                    if self.spotify.isPlaying || i == 70 {
                        reported = true
                        Diagnostics.note("starttest: playing=\(self.spotify.isPlaying) after \(Int(Date().timeIntervalSince(began)))s")
                        self.spotify.pause()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) {
                            SystemAudio.muteForTest(wasMuted)
                            LastHeard.restore(heard)
                        }
                    }
                }
            }
        case "spotifytoggle":
            spotify.togglePlayPause()
        case "spotifyselfstart":
            spotify.simulateSelfStart()
        case "opentest":
            // Opens and closes a few times at uneven intervals, timing main-thread stalls during each open.
            let tab = NotchTab(rawValue: argument) ?? .home
            for i in 0..<6 {
                let at = Double(i) * 2.37 + 0.4
                DispatchQueue.main.asyncAfter(deadline: .now() + at) { [weak self] in
                    HitchProbe.measure("open \(tab.rawValue) #\(i + 1)")
                    self?.model.open(tab: tab)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + at + 1.3) { [weak self] in self?.model.close() }
            }
        case "openremembered":
            media.openRememberedTab()
        case "opensource":
            Diagnostics.note("source: \(media.bundleID ?? "none") '\(media.title)'")
            media.openSourceApp()
        case "bookcompact":
            let names = Array(Set(audiobooks.books.map(\.group).filter { !$0.isEmpty }))
            audiobooks.setCollapsed(argument != "off", series: names)
        case "bookhide":
            if let index = Int(argument), audiobooks.books.indices.contains(index) {
                audiobooks.setHidden(!audiobooks.isHidden(audiobooks.books[index]), book: audiobooks.books[index])
            }
            Diagnostics.note("books: hidden \(audiobooks.hiddenKeys.sorted()) removed \(audiobooks.removedKeys.sorted())")
        case "booklist":
            for (index, book) in audiobooks.books.enumerated() {
                Diagnostics.note("book \(index): '\(book.title)' by '\(book.author)' files \(book.files.count) art \(book.artwork != nil)")
            }
        case "capture":
            if argument.isEmpty { model.beginCapture() } else { model.endCapture(saving: argument) }
        case "focus":
            if argument == "stop" { focus.stop() } else { focus.start(minutes: Int(argument) ?? 25) }
        case "sneak":
            model.showSneak(SneakContent(symbol: "calendar", title: argument, subtitle: "in 10 min", tint: .red), duration: 8)
        case "windows":
            for line in notch.describeWindows() { Diagnostics.note(line) }
        case "levels":
            let audio = SystemAudio.current()
            Diagnostics.note("levels: volume \(String(describing: audio?.volume)) muted \(String(describing: audio?.muted)) brightness \(String(describing: DisplayBrightness.current()))")
        case "hud":
            model.showLevel(LevelHUD(kind: argument == "sun" ? .brightness : .volume, value: 0.62))
        case "players":
            Diagnostics.note("players: book \(audiobooks.isPlaying) spotify \(spotify.isPlaying) system \(media.isPlaying) \(media.bundleID ?? "-")")
        case "spotifyplay":
            spotify.webView.evaluateJavaScript("window.__islaAct('play')") { _, _ in }
        case "notetest":
            do {
                try NoteFile.append("- appended by Isla", to: URL(fileURLWithPath: argument))
                Diagnostics.note("notetest: ok")
            } catch {
                Diagnostics.note("notetest: failed \(error.localizedDescription)")
            }
        case "dailytest":
            Diagnostics.note("dailytest: \(DailyNote.append("- Focus 25 min (test)", vault: argument) ? "ok" : "failed") at \(DailyNote.url(vault: argument).path)")
        case "remindtest":
            let due = Date().addingTimeInterval(Double(argument) ?? 15)
            reminders.add("Isla test reminder", due: due)
            Diagnostics.note("remindtest: due \(due.formatted(date: .omitted, time: .standard))")
        case "shotwatch":
            screenshots.overrideFolder = URL(fileURLWithPath: argument, isDirectory: true)
            Diagnostics.note("shotwatch: \(argument)")
        case "shotmake":
            // A small PNG marked the way macOS marks real screenshots.
            let file = URL(fileURLWithPath: argument)
            let image = NSImage(size: NSSize(width: 64, height: 40), flipped: false) { rect in
                NSColor.systemTeal.setFill()
                rect.fill()
                return true
            }
            if let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: file)
                let flag: [UInt8] = Array("bplist00\u{09}".utf8) + [0, 0, 0, 0, 0, 0, 1, 1, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9]
                _ = flag.withUnsafeBytes { setxattr(file.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, flag.count, 0, 0) }
                Diagnostics.note("shotmake: wrote \(file.lastPathComponent) marked \(ScreenshotWatcher.isScreenCapture(file))")
            }
        case "shelfdump":
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].path
            let items = shelf.items
            let marked = items.filter { $0.url.deletingLastPathComponent().path == desktop && ScreenshotWatcher.isScreenCapture($0.url) }
            Diagnostics.note("shelfdump: \(items.count) items, \(marked.count) Desktop screenshots, move setting \(Prefs.bool(Prefs.screenshotMove)), watcher baselined \(screenshots.isBaselined)")
            for (index, item) in items.enumerated() where index < 2 || index >= max(0, items.count - 3) {
                let created = (try? item.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                Diagnostics.note("shelfdump: #\(index + 1) \(item.url.path) exists \(FileManager.default.fileExists(atPath: item.url.path)) created \(created.map { $0.formatted(date: .abbreviated, time: .standard) } ?? "-")")
            }
        case "shelfprune":
            // Removes only entries that match every rule of the unintended batch:
            // within the first N positions, directly on the Desktop, marked as a screen capture,
            // and created before the cutoff. Everything else stays.
            let parts = argument.split(separator: " ")
            guard parts.count == 2, let limit = Int(parts[0]), let cutoff = Double(parts[1]) else { break }
            let desktop = FileManager.default.urls(for: .desktopDirectory, in: .userDomainMask)[0].path
            let cutoffDate = Date(timeIntervalSince1970: cutoff)
            var removed = 0
            var kept: [String] = []
            for (index, item) in shelf.items.enumerated() {
                let created = (try? item.url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantFuture
                let unintended = index < limit
                    && item.url.deletingLastPathComponent().path == desktop
                    && ScreenshotWatcher.isScreenCapture(item.url)
                    && created < cutoffDate
                if !unintended { kept.append(item.url.path) }
            }
            for item in shelf.items where !kept.contains(item.url.path) {
                shelf.remove(item)
                removed += 1
            }
            Diagnostics.note("shelfprune: removed \(removed), kept \(kept.count)")
            for path in kept { Diagnostics.note("shelfprune: kept \(path)") }
        case "shotmany":
            // Several marked files in one folder, for populated-folder tests.
            let parts = argument.split(separator: " ", maxSplits: 1).map(String.init)
            guard parts.count == 2, let count = Int(parts[0]) else { break }
            for index in 1...max(1, count) {
                let file = URL(fileURLWithPath: parts[1]).appendingPathComponent("Screenshot old \(index).png")
                try? Data([0x89, 0x50, 0x4E, 0x47]).write(to: file)
                let flag = Array("bplist00\u{09}".utf8)
                _ = flag.withUnsafeBytes { setxattr(file.path, "com.apple.metadata:kMDItemIsScreenCapture", $0.baseAddress, flag.count, 0, 0) }
            }
            Diagnostics.note("shotmany: wrote \(count) marked files in \(parts[1])")
        case "shelfremove":
            if let item = shelf.items.first(where: { $0.url.path == argument }) {
                shelf.remove(item)
                Diagnostics.note("shelfremove: removed (shelf \(shelf.items.count))")
            }
        case "shotreset":
            screenshots.overrideFolder = nil
        case "parse":
            if let time = CaptureTime.parse(argument) {
                Diagnostics.note("parse calendar: '\(time.title)' \(time.allDay ? "all day" : "timed") \(time.start.formatted(date: .abbreviated, time: .shortened)) → \(time.end.formatted(date: .abbreviated, time: .shortened)) [\(time.label)]")
            } else {
                Diagnostics.note("parse calendar: nothing")
            }
            if let result = ReminderService.parse(argument) {
                Diagnostics.note("parse: '\(result.text)' at \(result.due.formatted(date: .abbreviated, time: .shortened))")
            } else {
                Diagnostics.note("parse: no time found")
            }
        case "dailypath":
            if let vault = capture.vaultPath { Diagnostics.note("daily: \(DailyNote.url(vault: vault).path)") }
        case "nudge":
            distractions.hit.send(DistractionGuard.Hit(name: "youtube.com", returnTo: NSWorkspace.shared.frontmostApplication))
        case "remotetoggle":
            audiobooks.onRemoteToggle()
        case "source":
            model.stepSource(Int(argument) ?? 1)
        case "bt":
            let kinds: [String: ConnectedDevice.Kind] = [
                "airpods": .airpods, "pro": .airpodsPro, "max": .airpodsMax, "keyboard": .keyboard,
                "mouse": .mouse, "speaker": .speaker, "headphones": .headphones,
            ]
            let kind = kinds[argument] ?? .airpodsPro
            let buds = kind == .airpods || kind == .airpodsPro
            model.showDevice(ConnectedDevice(
                address: "test", name: buds ? "Test AirPods Pro" : "Test \(argument)", kind: kind,
                left: buds ? 82 : nil, right: buds ? 35 : nil, caseLevel: buds ? 64 : nil, single: buds ? nil : 71),
                duration: 12)
        case "js":
            spotify.webView.evaluateJavaScript(argument) { result, error in
                Diagnostics.note("js -> \(String(describing: result)) \(error?.localizedDescription ?? "")")
            }
        default:
            break
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        media.stop()
    }

    // MARK: Banners

    private func wireBanners() {
        media.trackChanged
            .debounce(for: .milliseconds(350), scheduler: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, Prefs.bool(Prefs.trackPeek) else { return }
                let tint: Color = Prefs.bool(Prefs.artworkTint) ? self.media.accent : .white
                self.model.showSneak(SneakContent(
                    symbol: "music.note", title: self.media.title, subtitle: self.media.artist, tint: tint))
            }
            .store(in: &bag)

        timer.finished
            .sink { [weak self] _ in
                NSSound(named: "Glass")?.play()
                Haptics.thud()
                self?.model.showSneak(
                    SneakContent(symbol: "scope", title: "Focus session finished", subtitle: nil, tint: .orange),
                    duration: 5)
            }
            .store(in: &bag)

        calendar.reminder
            .sink { [weak self] item in
                guard Prefs.bool(Prefs.eventCountdown) else { return }
                let minutes = max(1, Int((item.event.start.timeIntervalSinceNow / 60).rounded(.up)))
                let when = item.starting ? "now" : "in \(minutes) min"
                self?.model.showSneak(
                    SneakContent(symbol: "calendar", title: item.event.title, subtitle: when, tint: item.event.color),
                    duration: 5)
            }
            .store(in: &bag)

        downloads.finished
            .sink { [weak self] name in
                self?.model.showSneak(SneakContent(
                    symbol: "arrow.down.circle.fill", title: "Downloaded", subtitle: name, tint: .blue), duration: 4)
            }
            .store(in: &bag)

        bluetooth.connected
            .sink { [weak self] device in self?.model.showDevice(device) }
            .store(in: &bag)
        bluetooth.updated
            .sink { [weak self] device in self?.model.updateDevice(device) }
            .store(in: &bag)
        bluetooth.disconnected
            .sink { [weak self] device in
                self?.model.showSneak(SneakContent(
                    symbol: device.symbol, title: device.name, subtitle: "Disconnected", tint: .white))
            }
            .store(in: &bag)

        battery.events
            .sink { [weak self] event in
                guard let self, Prefs.bool(Prefs.batteryAlerts) else { return }
                switch event {
                case .pluggedIn(let percent):
                    self.model.showSneak(SneakContent(
                        symbol: "bolt.fill", title: "Charging", subtitle: "\(percent)%", tint: .green))
                case .unplugged(let percent):
                    self.model.showSneak(SneakContent(
                        symbol: "battery.75", title: "On battery", subtitle: "\(percent)%", tint: .white))
                case .low(let percent):
                    self.model.showSneak(
                        SneakContent(symbol: "battery.25", title: "Low battery", subtitle: "\(percent)%", tint: .red),
                        duration: 4)
                }
            }
            .store(in: &bag)
    }

    // MARK: Settings window

    @objc func openSettings() {
        model.close()
        if settingsWindow == nil {
            let window = NSWindow(contentViewController: NSHostingController(rootView: SettingsView(
                model: model,
                calendar: calendar,
                audiobooks: audiobooks,
                capture: capture,
                focus: focus,
                mediaKeys: mediaKeys,
                reminders: reminders,
                weatherChanged: { [weak self] in self?.weather.refresh(force: true) })))
            window.title = "Isla Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.center()
            settingsWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        settingsWindow?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: NotchViewModel
    @ObservedObject var calendar: CalendarService
    @ObservedObject var audiobooks: AudiobookService
    @ObservedObject var capture: CaptureService
    @ObservedObject var focus: FocusService
    @ObservedObject var mediaKeys: MediaKeyTap
    @ObservedObject var reminders: ReminderService
    var weatherChanged: () -> Void
    @AppStorage(Prefs.focusLog) private var focusLog = true
    @AppStorage(Prefs.distractionGuard) private var distractionGuard = true
    @AppStorage(Prefs.distractingSites) private var distractingSites = ""
    @AppStorage(Prefs.distractingApps) private var distractingApps = ""
    @AppStorage(Prefs.screenshotShelf) private var screenshotShelf = true
    @AppStorage(Prefs.screenshotMove) private var screenshotMove = false
    @AppStorage(Prefs.captureVault) private var captureVault = ""
    @AppStorage(Prefs.captureNote) private var captureNote = ""
    @AppStorage(Prefs.captureCalendar) private var captureCalendar = true
    @AppStorage(Prefs.hiddenKeepControls) private var hiddenKeepControls = true
    @AppStorage(Prefs.captureCalendarID) private var captureCalendarID = ""
    @AppStorage(Prefs.focusDoNotDisturb) private var focusDoNotDisturb = true
    @AppStorage(Prefs.focusAudio) private var focusAudio = "none"
    @AppStorage(Prefs.eventCountdown) private var eventCountdown = true
    @AppStorage(Prefs.downloadIndicator) private var downloadIndicator = true
    @AppStorage(Prefs.levelHUD) private var levelHUD = true
    @AppStorage(Prefs.bookFolder) private var bookFolder = ""
    @AppStorage(Prefs.weatherCity) private var weatherCity = ""
    @AppStorage(Prefs.weatherFahrenheit) private var fahrenheit = true
    @AppStorage(Prefs.hoverToOpen) private var hoverToOpen = true
    @AppStorage(Prefs.hoverDelay) private var hoverDelay = 0.22
    @AppStorage(Prefs.haptics) private var haptics = true
    @AppStorage(Prefs.trackPeek) private var trackPeek = true
    @AppStorage(Prefs.visualizer) private var visualizer = true
    @AppStorage(Prefs.artworkTint) private var artworkTint = true
    @AppStorage(Prefs.batteryAlerts) private var batteryAlerts = true
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled
    @State private var loginError: String?

    var body: some View {
        Form {
            Section("Hidden mode") {
                Toggle("Hide Isla until the notch is double-clicked", isOn: $model.hidden)
                Toggle("Keep headphone buttons working while hidden", isOn: $hiddenKeepControls)
                    .onChange(of: hiddenKeepControls) { _, _ in audiobooks.republishNowPlaying() }
                Text("On: AirPods and other headphone buttons still pause and resume Isla. Control Center's Now Playing then lists an entry named “Isla”, with no title or cover. Off: Isla stays out of Now Playing completely, and headphone buttons go to another app instead.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Text("Nothing shows beside or below the notch, and hovering, clicking once or swiping does nothing. Double-click the notch to open Isla; it hides again when you leave. Audio keeps playing and the play key still works. Reminders wait until hidden mode is off. Quick capture (⌃⌥Space) still works.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            Section("Opening") {
                Toggle("Open when the pointer rests on the notch", isOn: $hoverToOpen)
                if hoverToOpen {
                    Slider(value: $hoverDelay, in: 0.05...1.0) {
                        Text("Delay")
                    } minimumValueLabel: {
                        Text("Short")
                    } maximumValueLabel: {
                        Text("Long")
                    }
                }
                Toggle("Haptic feedback on the trackpad", isOn: $haptics)
                Text("You can always click the notch, or swipe down on it with two fingers. Swipe up to close.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Now Playing") {
                Toggle("Peek the title when the track changes", isOn: $trackPeek)
                Toggle("Show animated bars beside the notch", isOn: $visualizer)
                Toggle("Tint controls with the artwork colour", isOn: $artworkTint)
            }

            Section("Play key") {
                Label(
                    mediaKeys.isActive ? "Isla answers the play key" : "Waiting for Accessibility permission",
                    systemImage: mediaKeys.isActive ? "checkmark.circle.fill" : "exclamationmark.circle")
                if !mediaKeys.isActive {
                    Button("Open Accessibility Settings…") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                }
                Toggle("Show volume and brightness at the notch", isOn: $levelHUD)
                Text("With nothing playing, the play key resumes the last thing Isla played (Spotify or an audiobook), or starts your daylist. If another app is the current player, the key is left to it.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Focus sessions") {
                Toggle("Turn on Do Not Disturb during a session", isOn: $focusDoNotDisturb)
                Picker("Start playing", selection: $focusAudio) {
                    Text("Nothing").tag("none")
                    Text("The loaded audiobook").tag("book")
                    Text("Spotify, where it left off").tag("spotify")
                }
                if focusDoNotDisturb {
                    Text("Do Not Disturb is switched through two shortcuts in the Shortcuts app, named “Isla Focus On” and “Isla Focus Off”, each with a single Set Focus action.")
                        .font(.footnote)
                        .foregroundStyle(focus.shortcutProblem ? Color.orange : Color.secondary)
                    if focus.shortcutProblem {
                        Text("Isla couldn't run “Isla Focus On” last time. Check that both shortcuts exist.")
                            .font(.footnote)
                            .foregroundStyle(Color.orange)
                    }
                }
            }

            Section("During focus sessions") {
                Toggle("Log each session in today's Obsidian daily note", isOn: $focusLog)
                Toggle("Nudge me when I open a distraction", isOn: $distractionGuard)
                if distractionGuard {
                    TextField("Sites", text: $distractingSites, prompt: Text("youtube.com, reddit.com"), axis: .vertical)
                        .lineLimit(1...3)
                    TextField("Apps", text: $distractingApps, prompt: Text("Discord"))
                    Text("Comma-separated. Reading the browser's current site needs a one-time macOS approval per browser.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Reminders") {
                if reminders.pending.isEmpty {
                    Text("Capture a line with a clock time, like “email Dr. Lee at 4pm” or “stretch in 20m”, and it also comes back in the notch as a reminder.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(reminders.pending) { reminder in
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(reminder.text)
                                Text(reminder.due.formatted(.dateTime.weekday(.abbreviated).hour().minute()))
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Delete") { reminders.remove(reminder) }
                        }
                    }
                }
            }

            Section("Screenshots") {
                Toggle("Put new screenshots on the shelf", isOn: $screenshotShelf)
                Toggle("Move them into Pictures › Screenshots", isOn: $screenshotMove)
                    .disabled(!screenshotShelf)
            }

            Section("Quick capture") {
                LabeledContent("Vault") {
                    Text(capture.vaultPath.map { ($0 as NSString).abbreviatingWithTildeInPath } ?? "No Obsidian vault found")
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                Button("Choose Vault Folder…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = true
                    panel.canChooseFiles = false
                    panel.prompt = "Use Vault"
                    if panel.runModal() == .OK, let url = panel.url {
                        captureVault = url.path
                        capture.refresh()
                    }
                }
                TextField("Note", text: $captureNote, prompt: Text("Isla Inbox"))
                Text("Press ⌃⌥Space anywhere, type, press Return. Each capture is added as a line at the end of this note.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Toggle("Add captures with a time or date to Calendar", isOn: $captureCalendar)
                if captureCalendar {
                    if calendar.authorized {
                        Picker("Calendar", selection: $captureCalendarID) {
                            Text("Default calendar").tag("")
                            ForEach(calendar.writableCalendars, id: \.id) { item in
                                Text("\(item.title) (\(item.account))").tag(item.id)
                            }
                        }
                    } else {
                        Button("Allow Calendar Access") { calendar.requestAccess() }
                    }
                    Text("“Dinner with Sam tonight” becomes an 8 PM event, “call the dentist at 3pm Friday” a timed one, and “essay due Dec 5” an all-day one. Pick the Google calendar here so it also shows in Notion Calendar. Each one can be undone from the notch.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section("Beside the notch") {
                Toggle("Count down to the next calendar event", isOn: $eventCountdown)
                Toggle("Show downloads in progress", isOn: $downloadIndicator)
            }

            Section("Weather") {
                TextField("City", text: $weatherCity, prompt: Text("Use this Mac's location"))
                    .onSubmit(weatherChanged)
                Picker("Temperature", selection: $fahrenheit) {
                    Text("°F").tag(true)
                    Text("°C").tag(false)
                }
                .pickerStyle(.segmented)
                .onChange(of: fahrenheit) { _, _ in weatherChanged() }
                Text("Leave the city empty to use Location Services, or type one and press Return.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Calendar") {
                if calendar.authorized {
                    Label(calendar.hasCalendars ? "Reading your macOS calendar accounts" : "No calendar account found on this Mac",
                          systemImage: calendar.hasCalendars ? "checkmark.circle.fill" : "exclamationmark.circle")
                } else {
                    Button("Allow Calendar Access") { calendar.requestAccess() }
                }
                Button("Open Internet Accounts…") {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.Internet-Accounts-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
                Text("Isla shows the events Notion Calendar shows once the same Google account is added under Internet Accounts with Calendars switched on. Clicking an event opens Notion Calendar.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("Audiobooks") {
                LabeledContent("Library") {
                    Text(bookFolder.isEmpty ? "BookPlayer's books on this Mac" : (bookFolder as NSString).abbreviatingWithTildeInPath)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.secondary)
                }
                HStack {
                    Button("Choose Folder…") {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        panel.prompt = "Use Folder"
                        if panel.runModal() == .OK, let url = panel.url {
                            bookFolder = url.path
                            audiobooks.reloadLibrary()
                        }
                    }
                    if !bookFolder.isEmpty {
                        Button("Use BookPlayer's Library") {
                            bookFolder = ""
                            audiobooks.reloadLibrary()
                        }
                    }
                }
                if !audiobooks.removedKeys.isEmpty {
                    LabeledContent("Removed from the list") {
                        Button("Restore All") { audiobooks.restoreRemoved() }
                    }
                }
                Text("Isla plays these files itself and remembers your place. BookPlayer is not opened or changed. Hiding, removing and compacting books only changes Isla's list; no file is deleted.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section("General") {
                Toggle("Show charger and low-battery alerts", isOn: $batteryAlerts)
                Toggle("Open Isla at login", isOn: Binding(
                    get: { launchAtLogin },
                    set: { enabled in
                        do {
                            if enabled {
                                try SMAppService.mainApp.register()
                            } else {
                                try SMAppService.mainApp.unregister()
                            }
                            launchAtLogin = enabled
                            loginError = nil
                        } catch {
                            loginError = error.localizedDescription
                        }
                    }))
                if let loginError {
                    Text(loginError)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
                Button("Quit Isla") { NSApp.terminate(nil) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 500, height: 720)
    }
}

/// When each kind of audio was last heard, saved across launches.
enum LastHeard {
    enum Source: String, CaseIterable { case books, spotify, outside }

    private static func key(_ source: Source) -> String { "lastHeard." + source.rawValue }

    static func stamp(_ source: Source) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: key(source))
    }

    static func time(_ source: Source) -> Date {
        Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: key(source)))
    }

    static func snapshot() -> [Source: Double] {
        Dictionary(uniqueKeysWithValues: Source.allCases.map { ($0, UserDefaults.standard.double(forKey: key($0))) })
    }

    static func restore(_ values: [Source: Double]) {
        for (source, value) in values { UserDefaults.standard.set(value, forKey: key(source)) }
    }
}
