// DoomerFM: a menu bar player for YouTube work music.
// - A hidden WKWebView plays youtube.com.
// - Picks are scraped from the YouTube home feed, the liked videos, and the related list of the current video.
// - The picks are kept in a pool in UserDefaults, in YouTube recommendation order, newest first.
// - Saved items are a local list in UserDefaults.
import Cocoa
import SwiftUI
import WebKit

let safariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

struct Item: Codable, Hashable, Identifiable {
    var v: String, list: String, title: String, dur: String
    var id: String { v }
    var seconds: Int { dur.split(separator: ":").reduce(0) { $0 * 60 + (Int($1) ?? 0) } }
    var thumb: URL { URL(string: "https://i.ytimg.com/vi/\(v)/mqdefault.jpg")! }
    // ponytail: "a mix, or 20+ minutes long" is the whole taste filter. Rank by play history if picks feel off.
    var good: Bool { list.hasPrefix("RD") || seconds >= 20 * 60 }
    // A video without a playlist is played as the "RD" mix of that video, so similar music plays after it.
    var url: URL { URL(string: "https://www.youtube.com/watch?v=\(v)&list=\(list.isEmpty ? "RD" + v : list)")! }
}

// The page data (ytd-app data, or ytInitialData) has the full feed. A hidden page renders only a few items,
// so the DOM is only a fallback. The key names match the youtube.com data of 2026-12.
let scrapeJS = """
(() => {
  const cur = new URLSearchParams(location.search).get('v'), seen = new Set(), out = [];
  const text = t => t ? (t.simpleText ?? t.content ?? (t.runs || []).map(r => r.text).join('')) : '';
  const add = (v, list, title, dur) => {
    if (!v || !title || v === cur || seen.has(v)) return;
    seen.add(v);
    out.push({ v, list: list === 'LL' ? '' : (list || ''), title: title.trim().replace(/\\s+/g, ' '), dur: dur || '' });
  };
  const walk = o => {
    if (!o || typeof o !== 'object') return;
    if (Array.isArray(o)) { o.forEach(walk); return; }
    const lv = o.lockupViewModel;
    if (lv) {
      const s = JSON.stringify(lv);
      const v = (s.match(/"videoId":"([\\w-]{11})"/) || [])[1] || (lv.contentType?.includes('VIDEO') ? lv.contentId : '');
      add(v, lv.contentType?.includes('PLAYLIST') ? lv.contentId : '', text(lv.metadata?.lockupMetadataViewModel?.title),
          (s.match(/"text":"(\\d{1,2}(?::\\d{2}){1,2})"/) || [])[1]);
      return;
    }
    if (o.videoId && o.title) add(o.videoId, '', text(o.title), text(o.lengthText));
    if (o.playlistId && o.title && o.navigationEndpoint?.watchEndpoint?.videoId) add(o.navigationEndpoint.watchEndpoint.videoId, o.playlistId, text(o.title), '');
    for (const k in o) walk(o[k]);
  };
  walk(document.querySelector('ytd-app')?.data?.response || window.ytInitialData);
  for (const a of document.querySelectorAll('a[href*="/watch?v="]')) {
    const u = new URL(a.href, location.href);
    const box = a.closest('ytd-rich-item-renderer, yt-lockup-view-model, ytd-compact-video-renderer, ytd-video-renderer, ytd-playlist-video-renderer');
    if (!box) continue;
    const dur = [...box.querySelectorAll('*')].map(e => e.childElementCount ? '' : e.textContent.trim()).find(t => /^\\d{1,2}(:\\d{2}){1,2}$/.test(t));
    add(u.searchParams.get('v'), u.searchParams.get('list'), box.querySelector('#video-title, h3, [title]')?.textContent || '', dur);
  }
  return JSON.stringify(out);
})()
"""

let stateJS = """
(() => { const p = document.getElementById('movie_player'); if (!p?.getVideoData) return '{}';
  const d = p.getVideoData();
  return JSON.stringify({v: d.video_id || '', title: d.title || '', author: d.author || '', state: p.getPlayerState(),
    cur: p.getCurrentTime(), dur: p.getDuration(), vol: p.getVolume(), muted: p.isMuted()}) })()
"""

// The same method as the uBlock Origin "json-prune" scriptlet for YouTube:
// the ad fields are deleted from the player responses before the player reads them.
// A click on the "Skip" button is the fallback.
let adBlockJS = """
(() => {
  const keys = ['adPlacements', 'adSlots', 'playerAds', 'adBreakHeartbeatParams'];
  const strip = o => { if (o && typeof o === 'object') { for (const k of keys) delete o[k]; if (o.playerResponse) strip(o.playerResponse); } return o; };
  // The first video gets ytInitialPlayerResponse from a script assignment in the page, not from JSON.parse.
  let ipr;
  Object.defineProperty(window, 'ytInitialPlayerResponse', { configurable: true, get: () => ipr, set: v => { ipr = strip(v); } });
  const parse = JSON.parse;
  JSON.parse = function (...a) { return strip(parse.apply(this, a)); };
  const json = Response.prototype.json;
  Response.prototype.json = function () { return json.call(this).then(strip); };
  // Fallback for an ad that still plays: the ad is muted and moved to the end, and "Skip" is clicked.
  let muted = false;
  setInterval(() => {
    const p = document.getElementById('movie_player'), v = document.querySelector('#movie_player video');
    document.querySelector('.ytp-ad-skip-button, .ytp-ad-skip-button-modern, .ytp-skip-ad-button')?.click();
    if (!v) return;
    if (p.classList.contains('ad-showing')) { v.muted = muted = true; if (isFinite(v.duration)) v.currentTime = v.duration; }
    else if (muted) { v.muted = muted = false; }
  }, 300);
})();
"""

// A hidden WKWebView reports document.visibilityState "hidden", and YouTube does not start playback then.
let visibleJS = "Object.defineProperty(document, 'visibilityState', {get: () => 'visible'}); Object.defineProperty(document, 'hidden', {get: () => false});"

let signInURL = URL(string: "https://accounts.google.com/ServiceLogin?service=youtube&continue=https://www.youtube.com/")!

struct PlayerState: Decodable { var v = "", title = "", author = "", state = -1, cur = 0.0, dur = 0.0, vol = 100, muted = false }

final class Model: ObservableObject {
    @Published var now = PlayerState()
    @Published var picks: [Item] = []
    @Published var queue: [Item] = []
    @Published var saved: [Item] = (try? JSONDecoder().decode([Item].self, from: UserDefaults.standard.data(forKey: "saved") ?? Data())) ?? [] {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: "saved") }
    }
    // The IDs of the items shown as picks, so a refresh shows items that were not shown before.
    var shown = Set<String>()
    @Published var volume: Double = UserDefaults.standard.object(forKey: "volume") as? Double ?? 60 {
        didSet { UserDefaults.standard.set(volume, forKey: "volume"); applyVolume() }
    }
    var pool: [Item] = (try? JSONDecoder().decode([Item].self, from: UserDefaults.standard.data(forKey: "pool") ?? Data())) ?? []
    let player: WKWebView
    let scraper: WKWebView
    let likes: WKWebView
    var onTitle: (String) -> Void = { _ in }
    var pendingStart = false
    @Published var signedIn: Bool? = nil

    init() {
        let c = WKWebViewConfiguration()
        c.mediaTypesRequiringUserActionForPlayback = []
        c.userContentController.addUserScript(WKUserScript(source: visibleJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        if UserDefaults.standard.object(forKey: "blockAds") as? Bool ?? true {
            c.userContentController.addUserScript(WKUserScript(source: adBlockJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        }
        player = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 750), configuration: c)
        scraper = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 750))
        likes = WKWebView(frame: NSRect(x: 0, y: 0, width: 1100, height: 750))
        for w in [player, scraper, likes] { w.customUserAgent = safariUA }
        nextPicks()
        checkSignIn { [weak self] ok in
            guard let self else { return }
            if ok { loadFeeds() } else { openFull() }
        }
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.poll() }
        Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in self?.scrape() }
        Timer.scheduledTimer(withTimeInterval: 30 * 60, repeats: true) { [weak self] _ in self?.loadFeeds() }
    }

    // The LOGIN_INFO cookie of youtube.com is set only for a signed-in account.
    func checkSignIn(_ done: @escaping (Bool) -> Void = { _ in }) {
        WKWebsiteDataStore.default().httpCookieStore.getAllCookies { [weak self] cookies in
            let ok = cookies.contains { $0.name == "LOGIN_INFO" && $0.domain.hasSuffix("youtube.com") }
            self?.signedIn = ok
            done(ok)
        }
    }

    func loadFeeds() {
        scraper.load(URLRequest(url: URL(string: "https://www.youtube.com")!))
        likes.load(URLRequest(url: URL(string: "https://www.youtube.com/playlist?list=LL")!))
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in self?.scrape() }
    }

    var nothingLoaded: Bool { now.v.isEmpty }

    // Start-up diagnostics: the time from play() to each player state is written with NSLog.
    // Read it with: log show --last 10m --predicate 'process == "DoomerFM"' | grep start
    var startAt: Date?, startTarget = "", lastStartState = -9

    // Click feedback: `loading` is the clicked item, and `busy` is true until a new video plays.
    @Published var loading: Item?
    @Published var busy = false
    var busyFrom = "", busySince = Date()

    func markBusy() {
        busy = true; busyFrom = now.v; busySince = Date()
        // A fast poll until playback starts. The 1-second poll alone adds up to 1 second of delay.
        Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] t in
            guard let self, busy else { return t.invalidate() }
            if Date().timeIntervalSince(busySince) > 30 { busy = false; loading = nil; return t.invalidate() }
            poll()
        }
    }

    func play(_ i: Item) {
        startAt = Date(); startTarget = i.v; lastStartState = -9
        loading = i
        markBusy()
        player.load(URLRequest(url: i.url))
    }

    // The pool is in YouTube recommendation order, newest first. A random item of the top 10 keeps the start varied.
    func start() {
        if signedIn != true { return openFull() }
        if let i = pool.filter({ $0.good && $0.v != now.v }).prefix(5).randomElement() { return play(i) }
        // The pool is empty: the home feed is loaded in the hidden player, and poll() plays from it.
        pendingStart = true
        markBusy()
        player.load(URLRequest(url: URL(string: "https://www.youtube.com")!))
    }

    func playPause() {
        if nothingLoaded { return start() }
        player.evaluateJavaScript("(p => p.getPlayerState() === 1 ? p.pauseVideo() : p.playVideo())(document.getElementById('movie_player'))")
    }

    func restart() {
        player.evaluateJavaScript("(p => { p?.seekTo?.(0, true); p?.playVideo?.() })(document.getElementById('movie_player'))")
    }

    func next() {
        if nothingLoaded && queue.isEmpty { return start() }
        if let i = queue.first { queue.removeFirst(); return play(i) }
        markBusy()
        player.evaluateJavaScript("document.getElementById('movie_player')?.nextVideo()")
    }

    func applyVolume() {
        player.evaluateJavaScript("(p => { p?.unMute?.(); p?.setVolume?.(\(Int(volume))) })(document.getElementById('movie_player'))")
    }

    func poll() {
        if pendingStart {
            player.evaluateJavaScript(scrapeJS) { [weak self] r, _ in
                guard let self, pendingStart, let d = (r as? String)?.data(using: .utf8),
                      let i = (try? JSONDecoder().decode([Item].self, from: d))?.filter(\.good).prefix(10).randomElement() else { return }
                pendingStart = false
                play(i)
            }
        }
        // The sign-in window is closed after a sign-in, and playback starts.
        if window.isVisible && signedIn != true {
            checkSignIn { [weak self] ok in
                guard let self, ok, window.isVisible else { return }
                window.close()
                loadFeeds()
                start()
            }
        }
        player.evaluateJavaScript(stateJS) { [weak self] r, _ in
            guard let self, let s = (r as? String)?.data(using: .utf8),
                  let st = try? JSONDecoder().decode(PlayerState.self, from: s) else { return }
            now = st
            onTitle(st.title)
            // Autoplay does not occur in a hidden page. A loaded video in state -1 (unstarted) or 5 (cued) is started here.
            // This is for play(), Next, and the next video of a mix. State 2 (paused by the user) is not changed.
            if let a = startAt, st.v == startTarget, st.state != lastStartState {
                lastStartState = st.state
                NSLog("DoomerFM start: state %d after %.2fs", st.state, Date().timeIntervalSince(a))
                if st.state == 1 { startAt = nil }
            }
            if busy && st.state == 1 && (loading.map { st.v == $0.v } ?? (st.v != busyFrom)) { busy = false; loading = nil }
            if !st.v.isEmpty && (st.state == -1 || st.state == 5) { player.evaluateJavaScript("document.getElementById('movie_player')?.playVideo()") }
            if !st.v.isEmpty && (st.vol != Int(volume) || st.muted) { applyVolume() }
            // ponytail: the queue is checked once a second, so the last second of a video can be cut.
            let ending = st.state == 0 || (st.state == 1 && st.dur > 0 && st.dur - st.cur < 1.5)
            if ending && !queue.isEmpty { next() }
        }
    }

    func scrape() {
        // Picks are collected only from a signed-in session, so the picks follow the account.
        guard signedIn == true else { return }
        for w in [player, scraper, likes] {
            w.evaluateJavaScript(scrapeJS) { [weak self] r, _ in
                guard let self, let d = (r as? String)?.data(using: .utf8),
                      let found = try? JSONDecoder().decode([Item].self, from: d), !found.isEmpty else { return }
                // Only new items go to the front. Known items keep their position, so a repeated scrape
                // of the liked videos does not push the home feed back.
                let known = Set(pool.map(\.v))
                pool = Array((found.filter { !known.contains($0.v) } + pool).prefix(300))
                UserDefaults.standard.set(try? JSONEncoder().encode(pool), forKey: "pool")
                if picks.count < 10 { nextPicks() }
            }
        }
    }

    // The next 10 good items that were not shown, in YouTube recommendation order.
    // When all items were shown, the shown set is cleared and the list starts again.
    func nextPicks() {
        let ok = { (i: Item) in i.good && i.v != self.now.v && !self.queue.contains { $0.v == i.v } }
        if pool.filter({ ok($0) && !shown.contains($0.v) }).isEmpty { shown.removeAll() }
        picks = Array(pool.filter { ok($0) && !shown.contains($0.v) }.prefix(10))
        shown.formUnion(picks.map(\.v))
    }

    // The feeds are loaded again in the background, so the next refresh has new recommendations.
    func refresh() {
        nextPicks()
        if signedIn == true { loadFeeds() }
    }

    func isSaved(_ v: String) -> Bool { saved.contains { $0.v == v } }

    func toggleSave(_ i: Item) {
        if isSaved(i.v) { saved.removeAll { $0.v == i.v } } else { saved.insert(i, at: 0) }
    }

    func enqueue(_ i: Item) { if !queue.contains(where: { $0.v == i.v }) { queue.append(i) } }

    var nowItem: Item? {
        guard !now.v.isEmpty else { return nil }
        let t = Int(now.dur)
        return Item(v: now.v, list: "", title: now.title, dur: t >= 3600 ? String(format: "%d:%02d:%02d", t / 3600, t / 60 % 60, t % 60) : String(format: "%d:%02d", t / 60, t % 60))
    }

    lazy var window: NSWindow = {
        let w = NSWindow(contentRect: player.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        w.title = "Sign in to YouTube"
        w.contentView = player
        w.isReleasedWhenClosed = false
        w.center()
        return w
    }()

    func openFull() {
        if signedIn != true { player.load(URLRequest(url: signInURL)) }
        else if player.url == nil { player.load(URLRequest(url: URL(string: "https://www.youtube.com")!)) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

struct Thumb: View {
    let url: URL
    var body: some View {
        AsyncImage(url: url) { $0.resizable().aspectRatio(16 / 9, contentMode: .fill) } placeholder: { Color.gray.opacity(0.2) }
            .aspectRatio(16 / 9, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 6))
    }
}

struct OverlayButton: View {
    let icon: String, help: String, action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon).frame(width: 22, height: 22)
                .background(.black.opacity(0.6), in: Circle()).foregroundStyle(.white)
        }
        .buttonStyle(.plain).padding(4).help(help)
    }
}

// A dark layer with a spinner, on a thumbnail that is loading.
struct Spinner: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 6).fill(.black.opacity(0.5))
            ProgressView().controlSize(.small)
        }
    }
}

struct Row<Buttons: View>: View {
    let item: Item
    var loading = false
    @ViewBuilder let buttons: Buttons
    var body: some View {
        HStack(spacing: 8) {
            Thumb(url: item.thumb).overlay { if loading { Spinner() } }.frame(width: 56)
            Text(item.title).font(.caption).lineLimit(2)
            Spacer(minLength: 4)
            buttons
        }
        .buttonStyle(.plain)
    }
}

struct Panel: View {
    @ObservedObject var m: Model
    @State var tab = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                let v = m.loading?.v ?? m.now.v
                if !v.isEmpty {
                    Thumb(url: URL(string: "https://i.ytimg.com/vi/\(v)/mqdefault.jpg")!).frame(width: 96)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(m.loading?.title ?? (m.nothingLoaded ? "Nothing playing" : m.now.title)).font(.headline).lineLimit(2)
                    if m.busy {
                        HStack(spacing: 4) {
                            ProgressView().controlSize(.mini)
                            Text("Loading…").font(.caption).foregroundStyle(.secondary)
                        }
                    } else {
                        Text(m.now.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                if let i = m.nowItem {
                    Button { m.toggleSave(i) } label: { Image(systemName: m.isSaved(i.v) ? "bookmark.fill" : "bookmark") }
                        .buttonStyle(.plain).help(m.isSaved(i.v) ? "Remove from Saved" : "Save")
                }
            }

            HStack(spacing: 14) {
                Button(action: m.restart) { Image(systemName: "backward.end.fill").font(.title2) }
                    .help("Restart")
                    .disabled(m.nothingLoaded)
                Button(action: m.playPause) {
                    if m.busy { ProgressView().controlSize(.small).frame(width: 22, height: 22) }
                    else { Image(systemName: m.now.state == 1 ? "pause.fill" : "play.fill").font(.title2) }
                }
                    .help(m.now.state == 1 ? "Pause" : "Play")
                    .keyboardShortcut(.defaultAction)
                Button(action: m.next) { Image(systemName: "forward.fill").font(.title2) }
                    .help("Next")
                Image(systemName: "speaker.fill").foregroundStyle(.secondary)
                Slider(value: $m.volume, in: 0...100)
                    .accessibilityLabel("Volume")
                Image(systemName: "speaker.wave.3.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if m.signedIn != true {
                Button(action: m.openFull) { Text("Sign in to YouTube").frame(maxWidth: .infinity) }
                    .buttonStyle(.borderedProminent).controlSize(.large)
                Text("Your picks come from your YouTube recommendations and liked videos.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            Picker("", selection: $tab) {
                Text("Up next (\(m.queue.count))").tag(0)
                Text("Saved (\(m.saved.count))").tag(1)
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            if tab == 0 {
                HStack {
                    Text("Picks for you").font(.subheadline.bold())
                    Spacer()
                    Button(action: m.refresh) { Image(systemName: "arrow.clockwise") }
                        .buttonStyle(.plain)
                        .help("Refresh picks")
                }

                if m.picks.isEmpty {
                    Text("Press Play. Your picks appear here.")
                        .font(.caption).foregroundStyle(.secondary)
                }

                ScrollView(.horizontal, showsIndicators: true) {
                    LazyHStack(alignment: .top, spacing: 10) {
                        ForEach(m.picks) { i in
                            VStack(alignment: .leading, spacing: 4) {
                                Thumb(url: i.thumb)
                                    .overlay { if m.loading?.v == i.v { Spinner() } }
                                    .overlay(alignment: .topLeading) {
                                        OverlayButton(icon: m.isSaved(i.v) ? "bookmark.fill" : "bookmark", help: m.isSaved(i.v) ? "Remove from Saved" : "Save") { m.toggleSave(i) }
                                    }
                                    .overlay(alignment: .topTrailing) {
                                        let queued = m.queue.contains { $0.v == i.v }
                                        OverlayButton(icon: queued ? "checkmark" : "plus", help: "Add to queue") { m.enqueue(i) }
                                            .disabled(queued)
                                    }
                                Text(i.title).font(.caption).lineLimit(2)
                                Text(i.list.hasPrefix("RD") ? "Mix" : i.dur).font(.caption2).foregroundStyle(.secondary)
                            }
                            .frame(width: 150)
                            .contentShape(Rectangle())
                            .onTapGesture { m.play(i) }
                        }
                    }
                    .padding(.bottom, 8)
                }
            }

            if tab == 0 {
                if m.queue.isEmpty {
                    Text("Click + on a pick to add it here. The mix continues when the queue is empty.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Button("Clear") { m.queue.removeAll() }.buttonStyle(.link).font(.caption)
                }
                ForEach(Array(m.queue.enumerated()), id: \.element.id) { n, i in
                    Row(item: i, loading: m.loading?.v == i.v) {
                        Button { m.queue.remove(at: n); m.play(i) } label: { Image(systemName: "play.fill") }.help("Play now")
                        Button { m.queue.move(fromOffsets: [n], toOffset: 0) } label: { Image(systemName: "arrow.up.to.line") }
                            .help("Move to top").disabled(n == 0)
                        Button { m.queue.remove(at: n) } label: { Image(systemName: "xmark") }.help("Remove")
                    }
                }
            } else {
                if m.saved.isEmpty {
                    Text("Click the bookmark on a pick or on the current song to save it here.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(m.saved) { i in
                            Row(item: i, loading: m.loading?.v == i.v) {
                                Button { m.play(i) } label: { Image(systemName: "play.fill") }.help("Play now")
                                Button { m.enqueue(i) } label: { Image(systemName: "plus") }.help("Add to queue")
                                    .disabled(m.queue.contains { $0.v == i.v })
                                Button { m.toggleSave(i) } label: { Image(systemName: "xmark") }.help("Remove from Saved")
                            }
                        }
                    }
                }
                .frame(maxHeight: 240)
            }

            Divider()
            HStack {
                Button("Open YouTube", action: m.openFull)
                Spacer()
                Button("Quit") { NSApp.terminate(nil) }
            }
            .buttonStyle(.link)
        }
        .padding(14)
        .frame(width: 360)
    }
}

final class App: NSObject, NSApplicationDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let popover = NSPopover()
    let model = Model()

    func applicationDidFinishLaunching(_ n: Notification) {
        let host = NSHostingController(rootView: Panel(m: model))
        host.sizingOptions = .preferredContentSize
        popover.contentViewController = host
        popover.behavior = .transient

        // A vertical wheel event over a horizontal-only scroll view (the picks row) scrolls it sideways.
        NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { e in
            guard abs(e.scrollingDeltaY) > abs(e.scrollingDeltaX), let content = e.window?.contentView,
                  var v = content.hitTest(content.convert(e.locationInWindow, from: nil)) else { return e }
            while !(v is NSScrollView) { guard let s = v.superview else { return e }; v = s }
            let sv = v as! NSScrollView
            guard let doc = sv.documentView, doc.frame.width > sv.contentView.bounds.width,
                  doc.frame.height <= sv.contentView.bounds.height + 1 else { return e }
            let clip = sv.contentView
            let maxX = doc.frame.width - clip.bounds.width
            let step = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 10
            clip.scroll(to: NSPoint(x: min(max(clip.bounds.origin.x - step, 0), maxX), y: clip.bounds.origin.y))
            sv.reflectScrolledClipView(clip)
            return nil
        }

        let b = item.button!
        // ponytail: an SF Symbol, because a detailed picture cannot be read at 18 pt.
        b.image = NSImage(systemSymbolName: "headphones", accessibilityDescription: "DoomerFM")
        b.imagePosition = .imageLeading
        b.target = self
        b.action = #selector(click)
        b.sendAction(on: [.leftMouseUp, .rightMouseUp])

        model.onTitle = { [weak self] t in
            let s = t.count > 32 ? String(t.prefix(31)) + "…" : t
            if self?.item.button?.title != (s.isEmpty ? "" : " " + s) { self?.item.button?.title = s.isEmpty ? "" : " " + s }
        }
    }

    @objc func click() {
        if NSApp.currentEvent?.type == .rightMouseUp { return showMenu() }
        if popover.isShown { popover.performClose(nil); return }
        popover.show(relativeTo: item.button!.bounds, of: item.button!, preferredEdge: .minY)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showMenu() {
        let m = NSMenu()
        let ads = m.addItem(withTitle: "Block ads (restarts the player)", action: #selector(toggleAds), keyEquivalent: "")
        ads.target = self
        ads.state = UserDefaults.standard.object(forKey: "blockAds") as? Bool ?? true ? .on : .off
        m.addItem(.separator())
        m.addItem(withTitle: "Quit", action: #selector(NSApp.terminate(_:)), keyEquivalent: "q")
        item.menu = m
        item.button!.performClick(nil)
        item.menu = nil
    }

    // The user script list of a WKWebViewConfiguration is fixed at creation, so a change needs a restart.
    @objc func toggleAds() {
        let on = UserDefaults.standard.object(forKey: "blockAds") as? Bool ?? true
        UserDefaults.standard.set(!on, forKey: "blockAds")
        let p = Process()
        p.launchPath = "/usr/bin/open"
        p.arguments = ["-n", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
