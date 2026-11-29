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
          if (!element.paused && !element.ended) { return { element: element, playing: true }; }
          if (!chosen) { chosen = element; }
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
          handlers: Object.keys(state.handlers)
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
        case resume(deadline: Date)
        case playlist(deadline: Date)
    }

    private var pending: Pending?

    /// Carries on with whatever Spotify had last. If the page has nothing to resume, plays the daylist.
    func resumeOrPlayDaylist() {
        guard !isPlaying else { return }
        loadIfNeeded()
        pending = .resume(deadline: Date().addingTimeInterval(hasTrack ? 4 : 12))
        runPending()
    }

    func playDaylist() {
        hasLoaded = true
        park()
        startPolling()
        webView.load(URLRequest(url: WebPlayer.daylist))
        pending = .playlist(deadline: Date().addingTimeInterval(25))
    }

    private func runPending() {
        guard let pending else { return }
        switch pending {
        case .resume(let deadline):
            if isPlaying {
                self.pending = nil
            } else if Date() > deadline {
                Diagnostics.note("web: nothing to resume, starting daylist")
                playDaylist()
            } else {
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
                    guard let self, (result as? String) == "done" else { return }
                    Diagnostics.note("web: resumed")
                    if case .resume = self.pending { self.pending = nil }
                }
            }
        case .playlist(let deadline):
            if Date() > deadline {
                self.pending = nil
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
                if case .playlist = self.pending { self.pending = nil }
            }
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
            let playing = (info["playing"] as? Bool ?? false) && Date() > self.settleUntil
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
        act(isPlaying ? "pause" : "play")
        positionBase = elapsed()
        positionStamp = Date()
        isPlaying.toggle()
    }

    func next() { act("nexttrack") }

    func previous() { act("previoustrack") }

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
        act("pause")
        isPlaying = false
        // The page takes a moment to stop; don't read that lag as "started playing again".
        settleUntil = Date().addingTimeInterval(3)
    }

    /// Moves the page into `container`, or back to its off-screen parking window.
    func attach(to container: NSView) {
        guard webView.superview !== container else { return }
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
