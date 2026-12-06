import AppKit
import SwiftUI
import WebKit

/// A web player (Spotify's) living inside the island instead of a browser tab. It uses the
/// system WebKit with Safari's identity, keeps its own persistent login, and keeps playing
/// while the island is collapsed.
final class WebPlayer: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let home: URL

    @Published private(set) var isLoading = false
    @Published private(set) var canGoBack = false
    @Published private(set) var failure: String?
    /// What the page is playing, read from its media session.
    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var artwork: NSImage?
    @Published private(set) var accent: Color = .white
    @Published private(set) var isPlaying = false
    @Published private(set) var duration: Double = 0
    private var positionBase: Double = 0
    private var positionStamp = Date()
    private var artworkURL = ""
    private var pollTimer: Timer?
    private var settleUntil = Date.distantPast
    /// Until this time, the page starting to play is something Isla (so, you) asked for.
    private var expectedStartUntil = Date.distantPast
    private var lastPlayingAt = Date.distantPast
    private var lastYield = Date.distantPast
    /// Set by the app: true while you're looking at this page in the island.
    var userPresent: () -> Bool = { false }
    /// Set by the app: true while some other audio (a browser video, an audiobook) is playing.
    var othersPlaying: () -> Bool = { false }
    private(set) var debugState = ""

    /// True from when you start Spotify until you pause it.
    private var wantPlaying = false
    private var loggedPlaying = false
    private var loggedTitle = ""
    /// When the page last loaded or played. A page left idle for hours loses its connection to
    /// Spotify and stops responding, so an idle page is reloaded before you need it.
    private var lastFreshAt = Date()
    private var wakeObserver: NSObjectProtocol?

    /// Reloads the page if it has sat unused for a while. Never while it's playing, starting, or on screen.
    func refreshIfStale(after age: TimeInterval, reason: String, evenIfVisible: Bool = false) {
        guard hasLoaded, !pagePlaying, !isLoading, pending == nil, evenIfVisible || !userPresent(),
              Date().timeIntervalSince(lastFreshAt) > age else { return }
        lastFreshAt = Date()
        Diagnostics.note("web: refreshing the page (\(reason))")
        if webView.url?.host == home.host { webView.reload() } else { webView.load(URLRequest(url: home)) }
    }

    /// Diagnostics: pretend the page has been idle for hours.
    func ageForTest() { lastFreshAt = .distantPast }

    private func watchForWake() {
        guard wakeObserver == nil else { return }
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            // The network takes a moment to come back after waking.
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) {
                self?.refreshIfStale(after: 0, reason: "the Mac woke up", evenIfVisible: true)
            }
        }
    }

    private var denyStartUntil = Date.distantPast
    private var lastDenied = Date.distantPast

    /// After a pause from the headphones, keep the page paused for a moment: the system can deliver
    /// the same button press to the page as well, which would start it again.
    func denyStarts(for seconds: TimeInterval = 3) {
        denyStartUntil = Date().addingTimeInterval(seconds)
        expectedStartUntil = .distantPast
    }

    private func expectStart(for seconds: TimeInterval = 6) {
        denyStartUntil = .distantPast
        expectedStartUntil = max(expectedStartUntil, Date().addingTimeInterval(seconds))
    }

    var hasTrack: Bool { !title.isEmpty }

    private(set) var hasLoaded = false
    private(set) var protectedPlayback = "untested"

    private(set) lazy var webView: WKWebView = makeWebView()

    /// Keeps the page in a window while the island is collapsed, so it is never treated as discarded.
    private lazy var parkingWindow: NSWindow = {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 900, height: 480),
            styleMask: [.borderless], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSView()
        return window
    }()

    init(home: URL) {
        self.home = home
    }

    private func makeWebView() -> WKWebView {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .default()
        // WKWebView's own user agent stops before Safari's "Version/… Safari/…" suffix; without it
        // sites take the app for Chrome and ask for a DRM system WebKit doesn't have.
        configuration.applicationNameForUserAgent = "Version/18.5 Safari/605.1.15"
        configuration.mediaTypesRequiringUserActionForPlayback = []
        // The page lives off screen most of the time. Without these, WebKit slows a hidden page's
        // timers right down, and the player isn't ready when you ask for it.
        for key in ["hiddenPageDOMTimerThrottlingEnabled", "pageVisibilityBasedProcessSuppressionEnabled"] {
            let setter = NSSelectorFromString("_set" + key.prefix(1).uppercased() + key.dropFirst() + ":")
            if configuration.preferences.responds(to: setter) {
                configuration.preferences.setValue(false, forKey: key)
            }
        }
        configuration.userContentController.addUserScript(WKUserScript(
            source: WebPlayer.bridgeScript, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let view = WKWebView(frame: CGRect(x: 0, y: 0, width: 900, height: 480), configuration: configuration)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.pageZoom = 0.8
        view.underPageBackgroundColor = .black
        return view
    }

    func loadIfNeeded() {
        guard !hasLoaded else { return }
        hasLoaded = true
        park()
        webView.load(URLRequest(url: home))
        startPolling()
        watchForWake()
    }

    // MARK: Media bridge

    /// Runs inside the page before its own scripts. It remembers the handlers the site registers
    /// for the hardware media keys, so Isla can press the same buttons, and reports what is playing.
    private static let bridgeScript = """
    (function () {
      if (window.__isla) { return; }
      var state = { handlers: {}, position: null, media: [] };
      window.__isla = state;
      var session = navigator.mediaSession;
      if (session) {
        var setHandler = session.setActionHandler.bind(session);
        session.setActionHandler = function (type, handler) {
          state.handlers[type] = handler;
          return setHandler(type, handler);
        };
        if (session.setPositionState) {
          var setPosition = session.setPositionState.bind(session);
          session.setPositionState = function (value) {
            state.position = value ? { duration: value.duration, position: value.position, rate: value.playbackRate || 1, at: Date.now() } : null;
            return setPosition(value);
          };
        }
      }
      var nativePlay = HTMLMediaElement.prototype.play;
      HTMLMediaElement.prototype.play = function () {
        if (state.media.indexOf(this) < 0) { state.media.push(this); }
        return nativePlay.apply(this, arguments);
      };
      function current() {
        var chosen = null;
        for (var i = 0; i < state.media.length; i++) {
          var element = state.media[i];
          // Muted or looping clips (previews, promo videos on the page) aren't the player.
          var audible = !element.muted && element.volume > 0 && !element.loop;
          if (!element.paused && !element.ended && audible) { return { element: element, playing: true }; }
          if (!chosen && !element.loop) { chosen = element; }
        }
        return { element: chosen, playing: false };
      }
      function progressSlider() {
        return document.querySelector('[data-testid="playback-progressbar"] input[type=range]');
      }
      window.__islaState = function () {
        var meta = session && session.metadata;
        var now = current();
        var playing = now.playing || (session && session.playbackState === 'playing' && state.media.length === 0);

        var duration = 0, position = 0;
        if (state.position && isFinite(state.position.duration)) {
          duration = state.position.duration;
          position = state.position.position + (playing ? (Date.now() - state.position.at) / 1000 * state.position.rate : 0);
        } else if (now.element && isFinite(now.element.duration)) {
          duration = now.element.duration;
          position = now.element.currentTime;
        } else {
          // Spotify reports neither; its own progress slider holds both, in milliseconds.
          var slider = progressSlider();
          if (slider && Number(slider.max) > 0) {
            duration = Number(slider.max) / 1000;
            position = Number(slider.value) / 1000;
          }
        }
        var art = '';
        if (meta && meta.artwork && meta.artwork.length) { art = meta.artwork[meta.artwork.length - 1].src; }
        return JSON.stringify({
          title: meta ? (meta.title || '') : '', artist: meta ? (meta.artist || '') : '', art: art,
          playing: !!playing, duration: duration, position: duration > 0 ? Math.min(position, duration) : position,
          handlers: Object.keys(state.handlers),
          debug: 'session ' + (session ? session.playbackState : '-') + ' | ' + state.media.map(function (e) {
            return e.tagName + (e.paused ? ' paused' : ' PLAYING') + (e.muted ? ' muted' : '') + (e.loop ? ' loop' : '')
              + ' vol ' + e.volume + ' dur ' + (isFinite(e.duration) ? Math.round(e.duration) : '?');
          }).join(', ')
        });
      };
      window.__islaAct = function (type, details) {
        var handler = state.handlers[type];
        if (handler) {
          var argument = details || {};
          argument.action = type;
          try { handler(argument); return 'handler'; } catch (error) { return 'error ' + error; }
        }
        if (type === 'seekto' && details && isFinite(details.seekTime)) {
          // No seek handler registered: move the page's own progress slider instead.
          var slider = progressSlider();
          if (slider) {
            var setter = Object.getOwnPropertyDescriptor(HTMLInputElement.prototype, 'value').set;
            setter.call(slider, String(Math.round(details.seekTime * 1000)));
            slider.dispatchEvent(new Event('input', { bubbles: true }));
            slider.dispatchEvent(new Event('change', { bubbles: true }));
            return 'slider';
          }
        }
        var now = current();
        if (type === 'pause') {
          var stopped = 0;
          state.media.forEach(function (e) { if (!e.paused) { e.pause(); stopped++; } });
          if (stopped) { return 'elements ' + stopped; }
        }
        if (now.element && type === 'pause') { now.element.pause(); return 'element'; }
        if (now.element && type === 'play') { now.element.play(); return 'element'; }
        return 'none';
      };
    })();
    """

    // MARK: Starting playback without the island open

    /// Spotify's daylist uses one link that resolves to each listener's own current daylist.
    static let daylist = URL(string: "https://open.spotify.com/playlist/37i9dQZF1EP6YuccBxUcC1")!

    private enum Pending {
        /// Getting the page playing: press play once it's ready, and if nothing starts, reload
        /// the page and press again, then fall back to the daylist.
        case resume(since: Date, pressedAt: Date?, reloaded: Bool)
        case playlist(deadline: Date)
    }

    /// Whether the page itself reported playing at the last check.
    private var pagePlaying = false
    private var pressInFlight = false
    /// True while Isla is working on getting Spotify to play.
    @Published private(set) var isStarting = false

    private var pending: Pending?

    /// Carries on with whatever Spotify had last. If the page has nothing to resume, plays the daylist.
    func resumeOrPlayDaylist() {
        guard !isPlaying else { return }
        loadIfNeeded()
        expectStart(for: 75)
        // Already working on it: a second press mustn't toggle it back off.
        if pending != nil { return }
        setPending(.resume(since: Date(), pressedAt: nil, reloaded: false))
        runPending()
    }

    func playDaylist() {
        hasLoaded = true
        park()
        startPolling()
        webView.load(URLRequest(url: WebPlayer.daylist))
        expectStart(for: 35)
        setPending(.playlist(deadline: Date().addingTimeInterval(25)))
    }

    private func setPending(_ value: Pending?) {
        pending = value
        let starting = value != nil
        if isStarting != starting { isStarting = starting }
    }

    private func runPending() {
        guard let pending else { return }
        switch pending {
        case .resume(let since, let pressedAt, let reloaded):
            let now = Date()
            if pagePlaying {
                setPending(nil)
                return
            }
            if let pressedAt {
                // Pressed play; give it time to start.
                guard now.timeIntervalSince(pressedAt) > (reloaded ? 10 : 5) else { return }
                retryStart(reloaded: reloaded, reason: "play was pressed but nothing started")
                return
            }
            // A page that has finished loading but still has no usable play button isn't going to grow one.
            guard now.timeIntervalSince(since) < (reloaded ? 25 : (isLoading ? 12 : 6)) else {
                retryStart(reloaded: reloaded, reason: "the page never became ready")
                return
            }
            guard !isLoading, !pressInFlight else { return }
            pressInFlight = true
            let script = """
            (function () {
              var button = document.querySelector('[data-testid="control-button-playpause"]');
              if (button && !button.disabled) { button.click(); return 'done'; }
              if (window.__isla && window.__isla.handlers.play && navigator.mediaSession.metadata) {
                window.__islaAct('play'); return 'done';
              }
              return 'wait';
            })()
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self else { return }
                self.pressInFlight = false
                guard (result as? String) == "done", case .resume(let since, nil, let reloaded) = self.pending else { return }
                Diagnostics.note("web: pressed play\(reloaded ? " after reloading" : "")")
                self.setPending(.resume(since: since, pressedAt: Date(), reloaded: reloaded))
            }
        case .playlist(let deadline):
            if pagePlaying || Date() > deadline {
                setPending(nil)
                return
            }
            let script = """
            (function () {
              if (location.pathname.indexOf('/playlist/') < 0) { return 'wait'; }
              var button = document.querySelector('[data-testid="action-bar-row"] [data-testid="play-button"]')
                || document.querySelector('main [data-testid="play-button"]');
              if (button) { button.click(); return 'done'; }
              return 'wait';
            })()
            """
            webView.evaluateJavaScript(script) { [weak self] result, _ in
                guard let self, (result as? String) == "done" else { return }
                Diagnostics.note("web: started playlist")
                if case .playlist = self.pending { self.setPending(nil) }
            }
        }
    }

    /// The page didn't start: first reload it and try again, then fall back to the daylist.
    private func retryStart(reloaded: Bool, reason: String) {
        if !reloaded {
            Diagnostics.note("web: \(reason); reloading the page and trying again")
            setPending(.resume(since: Date(), pressedAt: nil, reloaded: true))
            // Reload where it was, unless it has wandered off Spotify altogether.
            if webView.url?.host == home.host { webView.reload() } else { webView.load(URLRequest(url: home)) }
        } else {
            Diagnostics.note("web: \(reason) after a reload; starting the daylist")
            playDaylist()
        }
    }

    private func startPolling() {
        guard pollTimer == nil else { return }
        let timer = Timer(timeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
    }

    private func poll() {
        webView.evaluateJavaScript("window.__islaState ? window.__islaState() : ''") { [weak self] result, _ in
            guard let self, let text = result as? String, let data = text.data(using: .utf8),
                  let info = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            let newTitle = info["title"] as? String ?? ""
            let newArtist = info["artist"] as? String ?? ""
            let rawPlaying = info["playing"] as? Bool ?? false
            self.pagePlaying = rawPlaying
            var playing = rawPlaying && Date() > self.settleUntil
            self.debugState = info["debug"] as? String ?? ""
            let now = Date()
            if rawPlaying, now < self.denyStartUntil {
                playing = false
                if now.timeIntervalSince(self.lastDenied) > 0.8 {
                    self.lastDenied = now
                    Diagnostics.note("web: page restarted right after a pause; pausing it again")
                    self.act("pause")
                }
            }
            if playing, !self.isPlaying {
                // The page has started playing. If nobody asked for that (no command from Isla, the
                // page isn't on screen, it wasn't just between tracks), it's paused again: Spotify
                // only ever starts because you started it.
                // "Asked" lasts for the whole listening session: once you've started Spotify it may
                // stop and start by itself (between songs, around adverts) until you pause it.
                let asked = now < self.expectedStartUntil || self.userPresent()
                    || (self.wantPlaying && now.timeIntervalSince(self.lastPlayingAt) < 300)
                if !asked {
                    playing = false
                    self.pagePlaying = false
                    if now.timeIntervalSince(self.lastYield) > 2 {
                        self.lastYield = now
                        Diagnostics.note("web: page started without being asked (other audio playing: \(self.othersPlaying())); pausing it (\(self.debugState))")
                        self.act("pause")
                    }
                }
            }
            if playing {
                self.lastPlayingAt = now
                self.lastFreshAt = now
                self.wantPlaying = true
            }
            if rawPlaying != self.loggedPlaying || newTitle != self.loggedTitle {
                self.loggedPlaying = rawPlaying
                self.loggedTitle = newTitle
                Diagnostics.note("web: page playing=\(rawPlaying) '\(newTitle)' (\(self.debugState))")
            }
            self.refreshIfStale(after: 30 * 60, reason: "idle for half an hour")
            let newDuration = (info["duration"] as? NSNumber)?.doubleValue ?? 0
            if self.title != newTitle { self.title = newTitle }
            if self.artist != newArtist { self.artist = newArtist }
            if self.isPlaying != playing { self.isPlaying = playing }
            if abs(self.duration - newDuration) > 0.5 { self.duration = newDuration }
            self.positionBase = (info["position"] as? NSNumber)?.doubleValue ?? 0
            self.positionStamp = Date()
            self.loadArtwork(info["art"] as? String ?? "")
            self.runPending()
        }
    }

    private func loadArtwork(_ address: String) {
        guard address != artworkURL else { return }
        artworkURL = address
        guard let url = URL(string: address), !address.isEmpty else {
            artwork = nil
            accent = .white
            return
        }
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data, let image = NSImage(data: data) else { return }
            let tint = ArtworkColor.accent(from: image)
            DispatchQueue.main.async {
                guard let self, self.artworkURL == address else { return }
                self.artwork = image
                self.accent = tint
            }
        }.resume()
    }

    func elapsed(at date: Date = Date()) -> Double {
        var value = positionBase
        if isPlaying { value += date.timeIntervalSince(positionStamp) }
        return duration > 0 ? min(max(value, 0), duration) : max(value, 0)
    }

    private func act(_ type: String, details: String = "null") {
        webView.evaluateJavaScript("window.__islaAct ? window.__islaAct('\(type)', \(details)) : 'no bridge'") { result, _ in
            Diagnostics.note("web: \(type) -> \(String(describing: result))")
        }
    }

    func togglePlayPause() {
        Diagnostics.note("web: togglePlayPause (was \(isPlaying ? "playing" : "paused"))")
        if !isPlaying {
            expectStart(for: 75)
            // Watch that it really starts; if not, the page is reloaded and tried again.
            if pending == nil { setPending(.resume(since: Date(), pressedAt: Date(), reloaded: false)) }
        } else {
            wantPlaying = false
            setPending(nil)
        }
        act(isPlaying ? "pause" : "play")
        positionBase = elapsed()
        positionStamp = Date()
        isPlaying.toggle()
    }

    func next() {
        expectStart()
        act("nexttrack")
    }

    func previous() {
        expectStart()
        act("previoustrack")
    }

    /// Diagnostics: leave the page somewhere it can't play from, to test recovery.
    func breakForTest() { webView.load(URLRequest(url: URL(string: "about:blank")!)) }

    /// Diagnostics: what state the page's player is in.
    func probe() {
        let script = """
        (function () {
          var b = document.querySelector('[data-testid="control-button-playpause"]');
          var media = (window.__isla ? window.__isla.media : []);
          return ['ready ' + document.readyState, 'visibility ' + document.visibilityState,
            'button ' + (b ? (b.disabled ? 'disabled' : 'enabled') + ' "' + b.getAttribute('aria-label') + '"' : 'missing'),
            'media ' + media.length, 'handlers ' + (window.__isla ? Object.keys(window.__isla.handlers).join('/') : '-'),
            'metadata ' + !!(navigator.mediaSession && navigator.mediaSession.metadata),
            'url ' + location.pathname].join(' | ');
        })()
        """
        webView.evaluateJavaScript(script) { result, error in
            Diagnostics.note("web probe: \(result as? String ?? String(describing: error))")
        }
    }

    /// Diagnostics: press the page's own play button without Isla "asking", as if it started itself.
    func simulateSelfStart() {
        webView.evaluateJavaScript("(function(){var b=document.querySelector('[data-testid=\"control-button-playpause\"]'); if(b){b.click(); return 'clicked';} return 'no button';})()") { result, _ in
            Diagnostics.note("web: simulated self-start -> \(String(describing: result))")
        }
    }

    func seek(to seconds: Double) {
        act("seekto", details: "{seekTime: \(seconds)}")
        positionBase = seconds
        positionStamp = Date()
        objectWillChange.send()
    }

    func goHome() {
        hasLoaded = true
        startPolling()
        failure = nil
        webView.load(URLRequest(url: home))
    }

    func reload() {
        failure = nil
        if webView.url == nil { goHome() } else { webView.reload() }
    }

    func goBack() {
        if webView.canGoBack { webView.goBack() }
    }

    func pause() {
        guard hasLoaded, isPlaying else { return }
        Diagnostics.note("web: pause()")
        wantPlaying = false
        setPending(nil)
        act("pause")
        isPlaying = false
        expectedStartUntil = .distantPast
        lastPlayingAt = .distantPast
        // The page takes a moment to stop; don't read that lag as "started playing again".
        settleUntil = Date().addingTimeInterval(3)
    }

    /// Moves the page into `container`, or back to its off-screen parking window.
    func attach(to container: NSView) {
        guard webView.superview !== container else { return }
        // Opening the tab on a page that's sat idle: refresh it now so it responds to the first click.
        refreshIfStale(after: 10 * 60, reason: "tab opened after sitting idle", evenIfVisible: true)
        webView.removeFromSuperview()
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
    }

    func park() {
        guard let holder = parkingWindow.contentView, webView.superview !== holder else { return }
        webView.removeFromSuperview()
        webView.frame = holder.bounds
        webView.autoresizingMask = [.width, .height]
        holder.addSubview(webView)
    }

    // MARK: WKNavigationDelegate

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        isLoading = true
        failure = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        isLoading = false
        canGoBack = webView.canGoBack
        Diagnostics.note("web: loaded \(webView.url?.host ?? "?")\(webView.url?.path ?? "")")
        lastFreshAt = Date()
        let probe = "(function(){return [!!window.WebKitMediaKeys, !!navigator.requestMediaKeySystemAccess, navigator.userAgent].join(' | ')})()"
        webView.evaluateJavaScript(probe) { [weak self] result, _ in
            self?.protectedPlayback = (result as? String) ?? "probe failed"
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        canGoBack = webView.canGoBack
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        isLoading = false
        let code = (error as NSError).code
        if code != NSURLErrorCancelled && code != 102 {
            failure = error.localizedDescription
            Diagnostics.note("web: failed \(error.localizedDescription)")
        }
    }

    // MARK: WKUIDelegate

    /// Links and sign-in pages that ask for a new window open in the same page instead.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if navigationAction.targetFrame == nil {
            webView.load(navigationAction.request)
        }
        return nil
    }
}

/// Hosts the shared web view while its tab is on screen.
struct WebPlayerView: NSViewRepresentable {
    let player: WebPlayer

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.cornerRadius = 16
        container.layer?.masksToBounds = true
        container.layer?.backgroundColor = NSColor.black.cgColor
        player.loadIfNeeded()
        player.attach(to: container)
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        player.attach(to: container)
    }
}
