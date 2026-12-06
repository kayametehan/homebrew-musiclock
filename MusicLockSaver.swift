import ScreenSaver
import SwiftUI
import AppKit
import Combine
import CoreGraphics

struct LyricLine: Identifiable, Equatable {
    let id = UUID()
    let time: TimeInterval
    let text: String
    let isSynchronized: Bool

    init(time: TimeInterval, text: String, isSynchronized: Bool = true) {
        self.time = time
        self.text = text
        self.isSynchronized = isSynchronized
    }
}

struct ControlFramePreferenceKey: PreferenceKey {
    static let defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

final class SaverMusicManager: ObservableObject {
    @Published var title: String = "Müzik Bekleniyor"
    @Published var artist: String = "Apple Music veya Spotify"
    @Published var album: String = ""
    @Published var artwork: NSImage? = nil
    @Published var isPlaying: Bool = false
    @Published var position: TimeInterval = 0
    @Published var duration: TimeInterval = 1
    @Published var lyrics: [LyricLine] = []
    @Published var activeLineIndex: Int = 0
    @Published var isLyricsLoading: Bool = false
    @Published var lyricsRequestFailed: Bool = false
    @Published var ambientBreath: Bool = false
    @Published var themeIndex: Int = {
        let savedIndex = UserDefaults.standard.integer(forKey: "MusicLockThemeIndex")
        return (savedIndex % 5 + 5) % 5
    }()
    @Published var hoveredControl: String? = nil
    @Published var pressedControl: String? = nil
    @Published var isSaverActive: Bool = false
    @Published var bridgeConnected: Bool = false
    @Published var bridgeLastUpdate: Date = .distantPast
    @Published var mediaSource: String = ""

    var controlFrames: [String: CGRect] = [:]

    private var pollTimer: Timer?
    private var tickTimer: Timer?
    private var lyricsTask: URLSessionDataTask?
    private var isFetchingNowPlaying = false
    private var syncedPosition: TimeInterval = 0
    private var lastSyncDate: Date = Date()
    private var currentTrackKey: String = ""
    private var loadedArtKey: String = ""
    private var isFetchingArt: Bool = false
    private var artRequestSeq: Int = 0
    private var wasMouseDown: Bool = false
    private var lastActionDate: Date = .distantPast

    private lazy var noCacheSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 4.0
        return URLSession(configuration: cfg)
    }()

    init() {
        fetchFromBridge()

        let poll = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.fetchFromBridge()
        }
        RunLoop.main.add(poll, forMode: .common)
        self.pollTimer = poll

        let tick = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.advanceClockAndTrackCursor()
        }
        RunLoop.main.add(tick, forMode: .common)
        self.tickTimer = tick
    }

    deinit {
        pollTimer?.invalidate()
        tickTimer?.invalidate()
        lyricsTask?.cancel()
    }

    private func advanceClockAndTrackCursor() {
        let currentPos: TimeInterval
        if isPlaying {
            let elapsed = Date().timeIntervalSince(lastSyncDate)
            currentPos = min(duration, syncedPosition + max(0, elapsed))
        } else {
            currentPos = syncedPosition
        }
        if abs(position - currentPos) >= 0.05 {
            position = currentPos
        }
        updateActiveLine(for: currentPos)

        let isDown = (NSEvent.pressedMouseButtons & 1) != 0 || CGEventSource.buttonState(.hidSystemState, button: .left)
        guard isSaverActive else {
            wasMouseDown = isDown
            if hoveredControl != nil {
                hoveredControl = nil
            }
            return
        }

        let loc = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main {
            let pt = CGPoint(x: loc.x - screen.frame.minX, y: screen.frame.maxY - loc.y)
            let hitEntry = controlFrames.first(where: { $0.value.insetBy(dx: -4, dy: -4).contains(pt) })
            let hitID = hitEntry?.key

            if hoveredControl != hitID {
                withAnimation(.easeOut(duration: 0.12)) {
                    hoveredControl = hitID
                }
            }

            if isDown && !wasMouseDown, let entry = hitEntry {
                if entry.key == "progressBar" {
                    let ratio = max(0, min(1, Double((pt.x - entry.value.minX) / max(entry.value.width, 1))))
                    seekTo(ratio * duration)
                } else if entry.key.hasPrefix("lyric_") {
                    if let idx = Int(entry.key.replacingOccurrences(of: "lyric_", with: "")),
                       lyrics.indices.contains(idx) {
                        if lyrics[idx].isSynchronized {
                            seekTo(lyrics[idx].time)
                        }
                    }
                } else {
                    triggerControl(entry.key)
                }
            }
            wasMouseDown = isDown
        }
    }

    func seekTo(_ targetSeconds: TimeInterval) {
        guard targetSeconds.isFinite else { return }
        let now = Date()
        guard now.timeIntervalSince(lastActionDate) > 0.12 else { return }
        lastActionDate = now

        let clamped = max(0, min(duration - 0.5, targetSeconds))
        syncedPosition = clamped
        lastSyncDate = now
        position = clamped
        updateActiveLine(for: clamped)

        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clamped)
        guard let request = bridgeRequest(path: "/seek/\(formatted)") else { return }
        noCacheSession.dataTask(with: request).resume()
    }

    func triggerControl(_ cmd: String) {
        let now = Date()
        guard now.timeIntervalSince(lastActionDate) > 0.15 else { return }
        lastActionDate = now

        withAnimation(.spring(response: 0.2, dampingFraction: 0.72)) {
            pressedControl = cmd
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            withAnimation(.easeOut(duration: 0.14)) {
                self?.pressedControl = nil
            }
        }

        if cmd == "theme" {
            let nextTheme = ((themeIndex % 5) + 1) % 5
            UserDefaults.standard.set(nextTheme, forKey: "MusicLockThemeIndex")
            controlFrames.removeAll()
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                themeIndex = nextTheme
            }
            return
        }

        switch cmd {
        case "forward":
            let newPos = min(duration - 1, position + 10)
            syncedPosition = max(0, newPos)
            lastSyncDate = Date()
            position = syncedPosition
            updateActiveLine(for: syncedPosition)
        case "rewind":
            let newPos = max(0, position - 10)
            syncedPosition = newPos
            lastSyncDate = Date()
            position = newPos
            updateActiveLine(for: syncedPosition)
        case "playpause":
            syncedPosition = position
            lastSyncDate = Date()
            isPlaying.toggle()
        default:
            break
        }

        guard let request = bridgeRequest(path: "/control/\(cmd)") else { return }
        noCacheSession.dataTask(with: request).resume()
    }

    func fetchFromBridge() {
        guard !isFetchingNowPlaying,
              let req = bridgeRequest(path: "/nowplaying") else { return }
        isFetchingNowPlaying = true

        noCacheSession.dataTask(with: req) { [weak self] data, response, _ in
            guard let self = self else { return }
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let json: [String: Any]?
            if let data = data, let statusCode = statusCode, (200..<300).contains(statusCode) {
                json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            } else {
                json = nil
            }

            DispatchQueue.main.async {
                self.isFetchingNowPlaying = false
                guard let json = json else {
                    self.bridgeConnected = false
                    return
                }
                self.bridgeConnected = true
                self.bridgeLastUpdate = Date()

                let t = (json["title"] as? String) ?? ""
                guard !t.isEmpty else {
                    self.clearCurrentTrack()
                    return
                }

                let a = (json["artist"] as? String) ?? ""
                let alb = (json["album"] as? String) ?? ""
                let playing = (json["playing"] as? Bool) ?? false
                let rawPosition = (json["position"] as? Double) ?? 0
                let rawDuration = (json["duration"] as? Double) ?? 1
                let dur = rawDuration.isFinite ? max(rawDuration, 1) : 1
                let rawTimestamp = (json["timestamp"] as? Double) ?? 0
                let ts = rawTimestamp.isFinite ? rawTimestamp : 0
                let rawPos = rawPosition.isFinite ? max(0, min(dur, rawPosition)) : 0
                let reportedArtKey = (json["artKey"] as? String) ?? ""
                let artKey = reportedArtKey.isEmpty ? "\(t)||\(a)||\(alb)" : reportedArtKey
                let artReadyKey = (json["artReadyKey"] as? String) ?? ""
                self.mediaSource = (json["source"] as? String) ?? ""

                let transitDelay = ts > 0 ? max(0, min(0.25, Date().timeIntervalSince1970 - ts)) : 0.0
                let exactPos = playing ? min(dur, rawPos + transitDelay) : rawPos

                if artKey != self.currentTrackKey {
                    self.lyricsTask?.cancel()
                    self.lyricsTask = nil
                    self.currentTrackKey = artKey
                    self.loadedArtKey = ""
                    self.isFetchingArt = false
                    self.artRequestSeq += 1
                    self.controlFrames = self.controlFrames.filter { !$0.key.hasPrefix("lyric_") }
                    withAnimation(.easeInOut(duration: 0.3)) {
                        self.artwork = nil
                    }
                    self.lyrics = []
                    self.activeLineIndex = 0
                    self.isLyricsLoading = true
                    self.lyricsRequestFailed = false
                    if let cachedArtwork = self.readArtworkCache(expectedKey: artKey) {
                        self.loadedArtKey = artKey
                        self.artwork = cachedArtwork
                    }
                    self.fetchLyrics(title: t, artist: a, duration: dur, trackKey: artKey)
                }

                self.title = t
                self.artist = a
                self.album = alb
                self.duration = dur

                if Date().timeIntervalSince(self.lastActionDate) > 0.55 {
                    let wasPlaying = self.isPlaying
                    self.isPlaying = playing
                    if !playing || !wasPlaying || abs(exactPos - self.position) > 0.08 {
                        self.syncedPosition = exactPos
                        self.lastSyncDate = Date()
                        self.position = exactPos
                    }
                    self.updateActiveLine(for: self.position)
                }

                if !artReadyKey.isEmpty && artReadyKey == self.currentTrackKey && self.loadedArtKey != artReadyKey && !self.isFetchingArt {
                    self.fetchArtworkFromBridge(expectedKey: artReadyKey)
                }
            }
        }.resume()
    }

    private func bridgeRequest(path: String) -> URLRequest? {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = 27491
        components.path = path
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return request
    }

    private func clearCurrentTrack() {
        guard !currentTrackKey.isEmpty
                || title != "Müzik Bekleniyor"
                || artist != "Apple Music veya Spotify"
                || !album.isEmpty
                || artwork != nil
                || !lyrics.isEmpty
                || isPlaying
                || position != 0
                || duration != 1 else { return }
        currentTrackKey = ""
        lyricsTask?.cancel()
        lyricsTask = nil
        loadedArtKey = ""
        isFetchingArt = false
        artRequestSeq += 1
        controlFrames = controlFrames.filter { !$0.key.hasPrefix("lyric_") }
        title = "Müzik Bekleniyor"
        artist = "Apple Music veya Spotify"
        album = ""
        withAnimation(.easeInOut(duration: 0.3)) {
            artwork = nil
        }
        lyrics = []
        activeLineIndex = 0
        isLyricsLoading = false
        lyricsRequestFailed = false
        isPlaying = false
        position = 0
        syncedPosition = 0
        duration = 1
        lastSyncDate = Date()
        mediaSource = ""
    }

    private func artworkCacheURL(for key: String) -> URL? {
        guard let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else {
            return nil
        }
        let encoded = Data(key.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        let directory = base.appendingPathComponent("MusicLock", isDirectory: true)
            .appendingPathComponent("Artwork", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent(encoded).appendingPathExtension("data")
    }

    private func readArtworkCache(expectedKey: String) -> NSImage? {
        guard let url = artworkCacheURL(for: expectedKey),
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data) else {
            return nil
        }
        return image
    }

    private func writeArtworkCache(img: NSImage, key: String) {
        guard let tiff = img.tiffRepresentation,
              let bitmap = NSBitmapImageRep(data: tiff),
              let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.88]),
              let url = artworkCacheURL(for: key) else {
            return
        }
        try? data.write(to: url, options: .atomic)
    }

    private func fetchArtworkFromBridge(expectedKey: String) {
        isFetchingArt = true
        artRequestSeq += 1
        let reqSeq = artRequestSeq
        let stamp = Int(Date().timeIntervalSince1970 * 1000000)
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = 27491
        components.path = "/artwork"
        components.queryItems = [
            URLQueryItem(name: "key", value: expectedKey),
            URLQueryItem(name: "t", value: String(stamp))
        ]
        guard let url = components.url else {
            isFetchingArt = false
            return
        }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")

        noCacheSession.dataTask(with: req) { [weak self] data, response, _ in
            guard let self = self else { return }
            let headerKey = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "X-Art-Key")?.removingPercentEncoding ?? ""

            DispatchQueue.main.async {
                guard reqSeq == self.artRequestSeq else { return }
                self.isFetchingArt = false
                guard self.currentTrackKey == expectedKey else { return }
                guard !headerKey.isEmpty && headerKey == expectedKey else { return }
                guard let data = data, !data.isEmpty, let img = NSImage(data: data) else { return }

                self.loadedArtKey = expectedKey
                withAnimation(.easeInOut(duration: 0.3)) {
                    self.artwork = img
                }
                self.writeArtworkCache(img: img, key: expectedKey)
            }
        }.resume()
    }

    private func fetchLyrics(title: String, artist: String, duration: Double, trackKey: String) {
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = readLyricsCache(title: title, artist: cleanArtist, duration: duration) {
            DispatchQueue.main.async {
                guard self.currentTrackKey == trackKey else { return }
                self.lyrics = cached.lines
                self.activeLineIndex = 0
                self.isLyricsLoading = false
                self.lyricsRequestFailed = false
                self.updateActiveLine(for: self.position)
            }
            return
        }

        var comp = URLComponents(string: "https://lrclib.net/api/get")!
        comp.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: cleanArtist),
            URLQueryItem(name: "duration", value: String(Int(duration)))
        ]
        guard let url = comp.url else {
            isLyricsLoading = false
            return
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("MusicLockSaver/6.6", forHTTPHeaderField: "User-Agent")

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            var lines: [LyricLine] = []

            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let hasSuccessfulStatus = statusCode.map { (200..<300).contains($0) } ?? false
            var requestFailed = error != nil
                || statusCode == nil
                || (!hasSuccessfulStatus && statusCode != 404)
            let json = data.flatMap { payload -> [String: Any]? in
                guard hasSuccessfulStatus else { return nil }
                return try? JSONSerialization.jsonObject(with: payload) as? [String: Any]
            }

            if hasSuccessfulStatus && json == nil {
                requestFailed = true
            }

            if let json = json {
                if let synced = json["syncedLyrics"] as? String, !synced.isEmpty {
                    lines = self.parseLRC(synced)
                } else if let plain = json["plainLyrics"] as? String, !plain.isEmpty {
                    lines = plain.components(separatedBy: .newlines)
                        .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                        .map { LyricLine(time: 0, text: $0, isSynchronized: false) }
                }
                self.writeLyricsCache(
                    title: title,
                    artist: artist,
                    duration: duration,
                    lines: lines,
                    requestFailed: requestFailed
                )
            } else if statusCode == 404 {
                self.writeLyricsCache(
                    title: title,
                    artist: artist,
                    duration: duration,
                    lines: [],
                    requestFailed: false
                )
            }

            DispatchQueue.main.async {
                guard self.currentTrackKey == trackKey else { return }
                self.lyricsTask = nil
                self.lyrics = lines
                self.activeLineIndex = 0
                self.isLyricsLoading = false
                self.lyricsRequestFailed = requestFailed
                self.updateActiveLine(for: self.position)
            }
        }
        lyricsTask = task
        task.resume()
    }

    private func parseLRC(_ lrc: String) -> [LyricLine] {
        var result: [LyricLine] = []
        let pattern = #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        for line in lrc.components(separatedBy: .newlines) {
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            let matches = regex.matches(in: line, range: range)
            guard let lastMatch = matches.last else { continue }
            let text = ns.substring(from: NSMaxRange(lastMatch.range)).trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty else { continue }

            for match in matches {
                guard let minutes = Double(ns.substring(with: match.range(at: 1))),
                      let seconds = Double(ns.substring(with: match.range(at: 2))),
                      seconds < 60 else { continue }
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let digits = ns.substring(with: match.range(at: 3))
                    fraction = (Double(digits) ?? 0) / pow(10, Double(digits.count))
                }
                result.append(LyricLine(time: minutes * 60 + seconds + fraction, text: text))
            }
        }
        return result.sorted { $0.time < $1.time }
    }

    private func lyricsCacheDirectory() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        let directory = base.appendingPathComponent("MusicLock", isDirectory: true)
            .appendingPathComponent("Lyrics", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private func lyricsCacheURL(title: String, artist: String, duration: Double) -> URL? {
        guard let directory = lyricsCacheDirectory() else { return nil }
        let identity = "\(title.lowercased())|\(artist.lowercased())|\(Int(duration))"
        let encoded = Data(identity.utf8).base64EncodedString()
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "=", with: "")
        return directory.appendingPathComponent(encoded).appendingPathExtension("json")
    }

    private func readLyricsCache(title: String, artist: String, duration: Double) -> (lines: [LyricLine], failed: Bool)? {
        guard let url = lyricsCacheURL(title: title, artist: artist, duration: duration),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedAt = json["savedAt"] as? Double,
              Date().timeIntervalSince1970 - savedAt < 7 * 24 * 60 * 60,
              let entries = json["lines"] as? [[String: Any]] else {
            return nil
        }

        let lines = entries.compactMap { entry -> LyricLine? in
            guard let text = entry["text"] as? String,
                  !text.isEmpty else { return nil }
            let time = (entry["time"] as? Double) ?? 0
            let synchronized = (entry["synchronized"] as? Bool) ?? false
            return LyricLine(time: time, text: text, isSynchronized: synchronized)
        }
        let failed = (json["failed"] as? Bool) ?? false
        return (lines, failed)
    }

    private func writeLyricsCache(title: String, artist: String, duration: Double, lines: [LyricLine], requestFailed: Bool) {
        guard let url = lyricsCacheURL(title: title, artist: artist, duration: duration) else { return }
        let entries: [[String: Any]] = lines.map {
            ["time": $0.time, "text": $0.text, "synchronized": $0.isSynchronized]
        }
        let json: [String: Any] = [
            "savedAt": Date().timeIntervalSince1970,
            "lines": entries,
            "failed": requestFailed
        ]
        if let data = try? JSONSerialization.data(withJSONObject: json) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func updateActiveLine(for t: TimeInterval) {
        guard !lyrics.isEmpty else { return }
        guard lyrics.allSatisfy(\.isSynchronized) else {
            if activeLineIndex != 0 {
                activeLineIndex = 0
            }
            return
        }
        let idx = lyrics.lastIndex(where: { $0.time <= t - 0.12 }) ?? 0
        if activeLineIndex != idx {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                activeLineIndex = idx
            }
        }
    }
}

struct LiveEqualizerView: View {
    let isPlaying: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.14)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(0..<3, id: \.self) { idx in
                    let wave = abs(sin(t * (3.6 + Double(idx) * 1.1) + Double(idx) * 1.4))
                    let barHeight: CGFloat = isPlaying ? (4 + CGFloat(wave) * 10) : 4
                    Capsule()
                        .fill(Color.white.opacity(isPlaying ? 0.85 : 0.35))
                        .frame(width: 2.5, height: barHeight)
                        .animation(.easeInOut(duration: 0.14), value: barHeight)
                }
            }
            .frame(width: 14, height: 14, alignment: .bottom)
        }
    }
}

struct VinylDiscView: View {
    let artwork: NSImage?
    let size: CGFloat
    let isPlaying: Bool

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            let angle = isPlaying ? (context.date.timeIntervalSinceReferenceDate * 42).truncatingRemainder(dividingBy: 360) : 0
            ZStack {
                Circle()
                    .fill(
                        AngularGradient(
                            colors: [
                                Color(white: 0.08),
                                Color(white: 0.22),
                                Color(white: 0.07),
                                Color(white: 0.20),
                                Color(white: 0.08)
                            ],
                            center: .center
                        )
                    )
                    .frame(width: size, height: size)

                Circle()
                    .stroke(Color.white.opacity(0.08), lineWidth: 1)
                    .frame(width: size * 0.82, height: size * 0.82)

                Circle()
                    .stroke(Color.white.opacity(0.06), lineWidth: 1)
                    .frame(width: size * 0.64, height: size * 0.64)

                if let artwork = artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .aspectRatio(1, contentMode: .fill)
                        .frame(width: size * 0.36, height: size * 0.36)
                        .clipShape(Circle())
                }

                Circle()
                    .fill(Color.black)
                    .frame(width: size * 0.06, height: size * 0.06)
            }
            .rotationEffect(.degrees(angle))
            .shadow(color: .black.opacity(0.45), radius: 18, x: 8, y: 8)
        }
    }
}

struct TransportControlsView: View {
    @ObservedObject var player: SaverMusicManager
    let width: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            transportBtn(id: "rewind", systemName: "gobackward.10", iconSize: 16, isPrimary: false)
            Spacer()
            transportBtn(id: "prev", systemName: "backward.fill", iconSize: 18, isPrimary: false)
            Spacer()
            transportBtn(id: "playpause", systemName: player.isPlaying ? "pause.fill" : "play.fill", iconSize: 20, isPrimary: true)
            Spacer()
            transportBtn(id: "next", systemName: "forward.fill", iconSize: 18, isPrimary: false)
            Spacer()
            transportBtn(id: "forward", systemName: "goforward.10", iconSize: 16, isPrimary: false)
        }
        .frame(width: width)
    }

    @ViewBuilder
    private func transportBtn(id: String, systemName: String, iconSize: CGFloat, isPrimary: Bool) -> some View {
        let isHovered = player.hoveredControl == id
        let isPressed = player.pressedControl == id
        let btnSize: CGFloat = isPrimary ? 46 : 36
        let baseFill = isPrimary ? 0.14 : 0.0
        let hoverFill = isPrimary ? 0.25 : 0.14
        let pressFill = isPrimary ? 0.36 : 0.26

        Image(systemName: systemName)
            .font(.system(size: iconSize, weight: .semibold))
            .foregroundStyle(.white.opacity(isPrimary ? 1.0 : (isHovered ? 0.96 : 0.68)))
            .offset(x: (id == "playpause" && !player.isPlaying) ? 1.5 : 0)
            .frame(width: btnSize, height: btnSize)
            .background(
                Circle()
                    .fill(Color.white.opacity(isPressed ? pressFill : (isHovered ? hoverFill : baseFill)))
            )
            .scaleEffect(isPressed ? 0.88 : (isHovered ? 1.12 : 1.0))
            .background(
                GeometryReader { g in
                    Color.clear.preference(
                        key: ControlFramePreferenceKey.self,
                        value: [id: g.frame(in: .named("SaverRoot")).insetBy(dx: -6, dy: -6)]
                    )
                }
            )
    }
}

struct ThemePillButton: View {
    @ObservedObject var player: SaverMusicManager

    var body: some View {
        let mode = (player.themeIndex % 5 + 5) % 5
        let icon = mode == 0
            ? "square.split.2x1"
            : (mode == 1
                ? "opticaldisc"
                : (mode == 2
                    ? "rectangle.portrait"
                    : (mode == 3 ? "sparkles" : "text.alignleft")))
        let label = mode == 0
            ? "Klasik"
            : (mode == 1
                ? "Plak"
                : (mode == 2
                    ? "Poster"
                    : (mode == 3 ? "Aurora" : "Minimal")))
        let isHovered = player.hoveredControl == "theme"
        let isPressed = player.pressedControl == "theme"

        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
            Text(label)
                .font(.system(size: 13, weight: .semibold))
        }
        .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.72))
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(
            Capsule()
                .fill(Color.white.opacity(isPressed ? 0.28 : (isHovered ? 0.18 : 0.10)))
        )
        .scaleEffect(isPressed ? 0.94 : (isHovered ? 1.05 : 1.0))
        .background(
            GeometryReader { g in
                Color.clear.preference(
                    key: ControlFramePreferenceKey.self,
                    value: ["theme": g.frame(in: .named("SaverRoot"))]
                )
            }
        )
    }
}

struct SaverMusicView: View {
    @ObservedObject var player: SaverMusicManager
    let isPreview: Bool

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 850
            let mode = (player.themeIndex % 5 + 5) % 5

            ZStack {
                Color.black

                if let artwork = player.artwork {
                    Image(nsImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width * 1.24, height: geo.size.height * 1.24)
                        .scaleEffect(isPreview ? 1.0 : (player.ambientBreath ? 1.06 : 1.0))
                        .blur(radius: isPreview ? 28 : 115)
                        .saturation(1.32)
                        .brightness(-0.10)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                        .transition(.opacity)
                } else {
                    LinearGradient(
                        colors: [Color(white: 0.14), Color(white: 0.05)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                    .transition(.opacity)
                }

                LinearGradient(
                    stops: [
                        .init(color: .black.opacity(0.52), location: 0.0),
                        .init(color: .black.opacity(0.24), location: 0.32),
                        .init(color: .black.opacity(0.26), location: 0.72),
                        .init(color: .black.opacity(0.58), location: 1.0)
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                )

                if isPreview {
                    VStack(spacing: 10) {
                        artworkTile(size: min(150, geo.size.height * 0.55), cornerRadius: 12)
                        Text(player.title)
                            .font(.system(size: 13, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .contentTransition(.opacity)
                            .animation(.easeInOut(duration: 0.22), value: player.title)
                    }
                    .padding()
                } else {
                    Group {
                        if mode == 2 || isCompact {
                            posterModeView(geo: geo)
                        } else if mode == 1 {
                            vinylModeView(geo: geo)
                        } else if mode == 3 {
                            auroraModeView(geo: geo)
                        } else if mode == 4 {
                            minimalModeView(geo: geo)
                        } else {
                            classicModeView(geo: geo)
                        }
                    }
                    .padding(.top, geo.size.height * 0.21)
                    .padding(.bottom, geo.size.height * 0.16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)

                    VStack {
                        HStack {
                            ThemePillButton(player: player)
                            Spacer()
                            if isPreview == false {
                                HStack(spacing: 7) {
                                    Circle()
                                        .fill(player.bridgeConnected ? Color.green.opacity(0.82) : Color.red.opacity(0.82))
                                        .frame(width: 7, height: 7)
                                    Text(player.bridgeConnected ? "Bağlı" : "Bağlantı yok")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.white.opacity(0.58))
                                    if !player.mediaSource.isEmpty {
                                        Text(player.mediaSource)
                                            .font(.system(size: 10, weight: .bold))
                                            .foregroundStyle(.white.opacity(0.42))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(Capsule().fill(Color.white.opacity(0.08)))
                            }
                        }
                        Spacer()
                    }
                    .padding(.top, 56)
                    .padding(.leading, 44)
                    .padding(.trailing, 44)
                }
            }
            .coordinateSpace(name: "SaverRoot")
            .onPreferenceChange(ControlFramePreferenceKey.self) { frames in
                player.controlFrames = frames
            }
        }
        .onAppear {
            withAnimation(.easeInOut(duration: 14).repeatForever(autoreverses: true)) {
                player.ambientBreath = true
            }
        }
    }

    @ViewBuilder
    private func classicModeView(geo: GeometryProxy) -> some View {
        let artSize = min(300, geo.size.height * 0.33)
        HStack(alignment: .center, spacing: 68) {
            playerColumn(artSize: artSize, centered: false, showVinyl: false)
            lyricsColumn(geo: geo)
        }
    }

    @ViewBuilder
    private func vinylModeView(geo: GeometryProxy) -> some View {
        let artSize = min(260, geo.size.height * 0.30)
        HStack(alignment: .center, spacing: 60) {
            playerColumn(artSize: artSize, centered: false, showVinyl: true)
            lyricsColumn(geo: geo)
        }
    }

    @ViewBuilder
    private func posterModeView(geo: GeometryProxy) -> some View {
        let artSize = min(260, geo.size.height * 0.27)
        let barWidth = artSize + 50
        VStack(spacing: 12) {
            artworkTile(size: artSize, cornerRadius: 20)

            VStack(spacing: 4) {
                Text(player.title)
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.22), value: player.title)

                Text(player.album.isEmpty ? player.artist : "\(player.artist) — \(player.album)")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
                    .lineLimit(1)
                    .contentTransition(.opacity)
                    .animation(.easeInOut(duration: 0.22), value: player.artist + player.album)
            }
            .frame(width: artSize + 80)

            progressBar(width: barWidth)

            TransportControlsView(player: player, width: barWidth)

            posterLyricsPanel(width: min(640, geo.size.width * 0.6))
        }
    }

    @ViewBuilder
    private func auroraModeView(geo: GeometryProxy) -> some View {
        let artSize = min(220, geo.size.height * 0.25)
        ZStack {
            LinearGradient(
                colors: [
                    .cyan.opacity(0.12),
                    .blue.opacity(0.08),
                    .purple.opacity(0.14),
                    .clear
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .blur(radius: 60)

            HStack(alignment: .center, spacing: min(56, geo.size.width * 0.05)) {
                VStack(alignment: .leading, spacing: 14) {
                    artworkTile(size: artSize, cornerRadius: artSize * 0.18)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(player.title)
                            .font(.system(size: 24, weight: .heavy))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Text(player.album.isEmpty ? player.artist : "\(player.artist) — \(player.album)")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.68))
                            .lineLimit(1)
                    }
                    .frame(width: artSize)

                    progressBar(width: artSize)
                    TransportControlsView(player: player, width: artSize)
                }

                lyricsColumn(geo: geo)
                    .frame(width: min(560, geo.size.width * 0.43))
            }
            .padding(.horizontal, 32)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func minimalModeView(geo: GeometryProxy) -> some View {
        let barWidth = min(520, geo.size.width * 0.62)
        VStack(alignment: .leading, spacing: 22) {
            Text(player.title)
                .font(.system(size: min(46, geo.size.height * 0.055), weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.65)

            Text(player.artist)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white.opacity(0.64))
                .lineLimit(1)

            minimalLyricsPanel(width: barWidth)

            progressBar(width: barWidth)
            TransportControlsView(player: player, width: barWidth)
        }
        .frame(width: barWidth, alignment: .leading)
    }

    @ViewBuilder
    private func minimalLyricsPanel(width: CGFloat) -> some View {
        let indices = visibleLyricIndices(limit: 3)
        VStack(alignment: .leading, spacing: 10) {
            if indices.isEmpty {
                Text(
                    player.isLyricsLoading
                        ? "Sözler yükleniyor…"
                        : (player.lyricsRequestFailed ? "Sözlere ulaşılamıyor" : "Söz bulunamadı")
                )
                .font(.system(size: 16, weight: .medium))
                .foregroundStyle(.white.opacity(0.48))
            } else {
                ForEach(indices, id: \.self) { index in
                    let isActive = index == player.activeLineIndex
                    Text(player.lyrics[index].text)
                        .font(.system(size: isActive ? 24 : 17, weight: isActive ? .bold : .medium))
                        .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.38))
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .animation(.easeInOut(duration: 0.22), value: player.activeLineIndex)
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: ControlFramePreferenceKey.self,
                                    value: ["lyric_\(index)": g.frame(in: .named("SaverRoot"))]
                                )
                            }
                        )
                }
            }
        }
        .frame(width: width, height: 110, alignment: .leading)
    }

    @ViewBuilder
    private func posterLyricsPanel(width: CGFloat) -> some View {
        let indices = visibleLyricIndices(limit: 5)
        let isSynchronized = player.lyrics.first?.isSynchronized ?? false

        VStack(spacing: 4) {
            if indices.isEmpty {
                Text(
                    player.isLyricsLoading
                        ? "Sözler yükleniyor…"
                        : (player.lyricsRequestFailed ? "Sözlere şu anda ulaşılamıyor" : "Bu parça için söz bulunamadı")
                )
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            } else {
                ForEach(indices, id: \.self) { index in
                    let isActive = index == player.activeLineIndex
                    Text(player.lyrics[index].text)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(isActive ? 1.0 : (isSynchronized ? 0.46 : 0.72)))
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.22), value: player.lyrics[index].text)
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: ControlFramePreferenceKey.self,
                                    value: ["lyric_\(index)": g.frame(in: .named("SaverRoot"))]
                                )
                            }
                        )
                }
            }
        }
        .frame(width: width, height: 110, alignment: .center)
        .padding(.top, 2)
    }

    @ViewBuilder
    private func artworkTile(size: CGFloat, cornerRadius: CGFloat) -> some View {
        Group {
            if let artwork = player.artwork {
                Image(nsImage: artwork)
                    .resizable()
                    .aspectRatio(1, contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                    .shadow(
                        color: .black.opacity(player.isPlaying ? 0.48 : 0.28),
                        radius: player.isPlaying ? 28 : 14,
                        y: player.isPlaying ? 14 : 6
                    )
                    .transition(.opacity)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: size * 0.22, weight: .medium))
                    .foregroundStyle(.white.opacity(0.32))
                    .frame(width: size, height: size)
                    .transition(.opacity)
            }
        }
        .scaleEffect(player.isPlaying ? 1.0 : 0.94)
        .animation(.spring(response: 0.48, dampingFraction: 0.78), value: player.isPlaying)
    }

    @ViewBuilder
    private func playerColumn(artSize: CGFloat, centered: Bool, showVinyl: Bool) -> some View {
        let blockWidth = showVinyl ? artSize * 1.38 : artSize
        VStack(alignment: centered ? .center : .leading, spacing: 14) {
            if showVinyl {
                ZStack(alignment: .leading) {
                    VinylDiscView(artwork: player.artwork, size: artSize * 0.94, isPlaying: player.isPlaying)
                        .offset(x: player.isPlaying ? artSize * 0.42 : artSize * 0.14)
                        .animation(.spring(response: 0.6, dampingFraction: 0.8), value: player.isPlaying)

                    artworkTile(size: artSize, cornerRadius: 16)
                }
                .frame(width: blockWidth, alignment: .leading)
            } else {
                artworkTile(size: artSize, cornerRadius: 18)
            }

            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: centered ? .center : .leading, spacing: 4) {
                    Text(player.title)
                        .font(.system(size: 21, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.22), value: player.title)

                    Text(player.album.isEmpty ? player.artist : "\(player.artist) — \(player.album)")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(1)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.22), value: player.artist + player.album)
                }

                if !centered {
                    Spacer(minLength: 4)
                    LiveEqualizerView(isPlaying: player.isPlaying)
                }
            }
            .frame(width: blockWidth)

            progressBar(width: blockWidth)

            TransportControlsView(player: player, width: blockWidth)
        }
    }

    @ViewBuilder
    private func progressBar(width: CGFloat) -> some View {
        let isBarHovered = player.hoveredControl == "progressBar"
        let barHeight: CGFloat = isBarHovered ? 7 : 5

        VStack(spacing: 6) {
            GeometryReader { bar in
                let progress = max(0, min(1, CGFloat(player.position / max(player.duration, 1))))
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(isBarHovered ? 0.26 : 0.18))
                        .frame(height: barHeight)

                    Capsule()
                        .fill(.white.opacity(isBarHovered ? 1.0 : 0.90))
                        .frame(width: bar.size.width * progress, height: barHeight)
                }
            }
            .frame(height: 7)
            .background(
                GeometryReader { g in
                    Color.clear.preference(
                        key: ControlFramePreferenceKey.self,
                        value: ["progressBar": g.frame(in: .named("SaverRoot")).insetBy(dx: 0, dy: -10)]
                    )
                }
            )

            HStack {
                Text(formatTime(player.position))
                Spacer()
                Text("-\(formatTime(max(0, player.duration - player.position)))")
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.52))
        }
        .frame(width: width)
    }

    @ViewBuilder
    private func lyricsColumn(geo: GeometryProxy) -> some View {
        let colWidth = min(560, geo.size.width * 0.45)
        let colHeight = min(430, geo.size.height * 0.47)
        let visibleIndices = visibleLyricIndices(limit: 5)
        let isSynchronized = player.lyrics.first?.isSynchronized ?? false

        VStack(alignment: .leading, spacing: 26) {
            if visibleIndices.isEmpty {
                Text(
                    player.isLyricsLoading
                        ? "Sözler yükleniyor…"
                        : (player.lyricsRequestFailed ? "Sözlere şu anda ulaşılamıyor" : "Bu parça için söz bulunamadı")
                )
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ForEach(visibleIndices, id: \.self) { index in
                    let distance = abs(index - player.activeLineIndex)
                    let isActive = isSynchronized && index == player.activeLineIndex
                    Text(player.lyrics[index].text)
                        .font(.system(size: 25, weight: .bold))
                        .tracking(-0.3)
                        .foregroundStyle(
                            .white.opacity(
                                isActive
                                    ? 1.0
                                    : (isSynchronized ? max(0.12, 0.52 - Double(distance) * 0.13) : 0.78)
                            )
                        )
                        .blur(radius: isSynchronized && !isActive ? min(2.4, Double(distance) * 0.55) : 0)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.22), value: player.lyrics[index].text)
                        .background(
                            GeometryReader { g in
                                Color.clear.preference(
                                    key: ControlFramePreferenceKey.self,
                                    value: ["lyric_\(index)": g.frame(in: .named("SaverRoot"))]
                                )
                            }
                        )
                        .animation(.easeInOut(duration: 0.22), value: player.activeLineIndex)
                }
            }
        }
        .frame(width: colWidth, height: colHeight, alignment: .center)
    }

    private func visibleLyricIndices(limit: Int) -> [Int] {
        guard !player.lyrics.isEmpty, limit > 0 else { return [] }
        let count = min(limit, player.lyrics.count)
        let activeIndex = min(max(player.activeLineIndex, 0), player.lyrics.count - 1)
        let start = min(max(0, activeIndex - count / 2), player.lyrics.count - count)
        return Array(start..<(start + count))
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "0:00" }
        guard seconds < Double(Int.max) else { return "∞" }
        let total = Int(seconds)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

@objc(MusicLockSaverView)
class MusicLockSaverView: ScreenSaverView {
    private var hostingView: NSHostingView<SaverMusicView>?
    private var manager: SaverMusicManager?

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        setupView(isPreview: isPreview)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView(isPreview: self.isPreview)
    }

    override var isOpaque: Bool { true }

    private func setupView(isPreview: Bool) {
        self.animationTimeInterval = 1.0 / 30.0
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.black.cgColor
        self.layer?.masksToBounds = false

        let mgr = SaverMusicManager()
        self.manager = mgr
        let host = NSHostingView(rootView: SaverMusicView(player: mgr, isPreview: isPreview))
        host.frame = self.bounds
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        self.addSubview(host)
        self.hostingView = host
    }

    private func syncActiveState() {
        let active: Bool
        if let win = self.window {
            active = win.isVisible && !win.isMiniaturized && !self.isHidden && !self.isPreview
        } else {
            active = false
        }
        manager?.isSaverActive = active
        if !active {
            manager?.hoveredControl = nil
            manager?.pressedControl = nil
        }
    }

    override func startAnimation() {
        super.startAnimation()
        syncActiveState()
        manager?.fetchFromBridge()
    }

    override func stopAnimation() {
        super.stopAnimation()
        manager?.isSaverActive = false
        manager?.hoveredControl = nil
        manager?.pressedControl = nil
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncActiveState()
    }

    override func draw(_ rect: NSRect) {
        super.draw(rect)
        syncActiveState()
    }

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        let characters = event.charactersIgnoringModifiers ?? ""
        switch event.keyCode {
        case 49: // Space
            manager?.triggerControl("playpause")
        case 123: // Left arrow
            manager?.triggerControl("rewind")
        case 124: // Right arrow
            manager?.triggerControl("forward")
        default:
            switch characters.lowercased() {
            case "n":
                manager?.triggerControl("next")
            case "p":
                manager?.triggerControl("prev")
            case "t":
                manager?.triggerControl("theme")
            default:
                super.keyDown(with: event)
            }
        }
    }
}
