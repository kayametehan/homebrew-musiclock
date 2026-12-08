import ScreenSaver
import SwiftUI
import AppKit
import Combine
import CoreGraphics
import CoreImage

// MARK: - Models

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

enum SaverTheme {
    static let count = 9
    static let names = ["Klasik", "Plak", "Poster", "Aurora", "Minimal", "Kapak", "Kaset", "Halka", "Dergi"]
    static let icons = ["square.split.2x1", "opticaldisc", "rectangle.portrait", "sparkles", "text.alignleft", "photo", "recordingtape", "circle.dashed", "newspaper"]
    static let cover = 5
    static let cassette = 6
    static let ring = 7
    static let magazine = 8

    static func normalized(_ index: Int) -> Int {
        (index % count + count) % count
    }
}

struct SaverPreferences: Equatable {
    var themeIndex: Int = 0
    var showSecondaryControls: Bool = true
    var autoHideControls: Bool = true
    var burnInProtection: Bool = true
    var lyricsOffset: Double = 0

    private static let moduleName = "com.mete.musiclock.saver"

    private static var store: UserDefaults {
        ScreenSaverDefaults(forModuleWithName: moduleName) ?? .standard
    }

    static func load() -> SaverPreferences {
        let defaults = store
        var prefs = SaverPreferences()

        if defaults.object(forKey: "themeIndex") != nil {
            prefs.themeIndex = defaults.integer(forKey: "themeIndex")
        } else {
            // Migrate the theme chosen with MusicLock 1.3.x.
            prefs.themeIndex = UserDefaults.standard.integer(forKey: "MusicLockThemeIndex")
        }
        prefs.themeIndex = SaverTheme.normalized(prefs.themeIndex)

        func bool(_ key: String, _ fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        prefs.showSecondaryControls = bool("showSecondaryControls", prefs.showSecondaryControls)
        prefs.autoHideControls = bool("autoHideControls", prefs.autoHideControls)
        prefs.burnInProtection = bool("burnInProtection", prefs.burnInProtection)
        let offset = defaults.double(forKey: "lyricsOffset")
        prefs.lyricsOffset = offset.isFinite ? max(-10, min(10, offset)) : 0
        return prefs
    }

    func save() {
        let defaults = Self.store
        defaults.set(themeIndex, forKey: "themeIndex")
        defaults.set(showSecondaryControls, forKey: "showSecondaryControls")
        defaults.set(autoHideControls, forKey: "autoHideControls")
        defaults.set(burnInProtection, forKey: "burnInProtection")
        defaults.set(lyricsOffset, forKey: "lyricsOffset")
        defaults.synchronize()
    }
}

// MARK: - Manager

final class SaverMusicManager: ObservableObject {
    static let idleTitle = "Müzik Bekleniyor"
    static let idleArtist = "Apple Music veya Spotify"

    @Published var title: String = SaverMusicManager.idleTitle
    @Published var artist: String = SaverMusicManager.idleArtist
    @Published var album: String = ""
    @Published var artwork: NSImage? = nil
    @Published var accentColor: Color = .white
    @Published var isPlaying: Bool = false
    @Published var position: TimeInterval = 0
    @Published var duration: TimeInterval = 1
    @Published var lyrics: [LyricLine] = []
    @Published var activeLineIndex: Int = 0
    @Published var isLyricsLoading: Bool = false
    @Published var lyricsRequestFailed: Bool = false
    @Published var isInstrumental: Bool = false
    @Published var ambientBreath: Bool = false
    @Published var prefs: SaverPreferences = .load()
    @Published var hoveredControl: String? = nil
    @Published var pressedControl: String? = nil
    @Published var isSaverActive: Bool = false
    @Published var bridgeConnected: Bool = false
    @Published var bridgeLastUpdate: Date = .distantPast
    @Published var mediaSource: String = ""
    @Published var volume: Int = -1
    @Published var shuffle: Bool = false
    @Published var repeatMode: String = "off"
    @Published var canFavorite: Bool = false
    @Published var isFavorite: Bool = false
    @Published var controlsVisible: Bool = true
    @Published var driftOffset: CGSize = .zero

    var themeIndex: Int { prefs.themeIndex }
    var controlFrames: [String: CGRect] = [:]
    var isPreview: Bool = false
    /// The view whose coordinate space matches the SwiftUI "SaverRoot" space.
    weak var hostView: NSView?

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
    private var lastSettingsChangeDate: Date = .distantPast
    private var lastMouseLocation: NSPoint = NSEvent.mouseLocation
    private var lastMouseMoveDate: Date = Date()
    private var lastDriftDate: Date = Date()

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
            guard let self = self, self.isSaverActive || self.isPreview else { return }
            self.fetchFromBridge()
        }
        RunLoop.main.add(poll, forMode: .common)
        self.pollTimer = poll

        let tick = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(tick, forMode: .common)
        self.tickTimer = tick
    }

    deinit {
        pollTimer?.invalidate()
        tickTimer?.invalidate()
        lyricsTask?.cancel()
    }

    func invalidate() {
        pollTimer?.invalidate()
        tickTimer?.invalidate()
        lyricsTask?.cancel()
        pollTimer = nil
        tickTimer = nil
    }

    func applyPreferences(_ newPrefs: SaverPreferences) {
        if newPrefs.themeIndex != prefs.themeIndex {
            controlFrames.removeAll()
        }
        prefs = newPrefs
        if !newPrefs.burnInProtection {
            driftOffset = .zero
        }
        if !newPrefs.autoHideControls {
            controlsVisible = true
        }
        updateActiveLine(for: position)
    }

    func setActive(_ active: Bool) {
        guard isSaverActive != active else { return }
        isSaverActive = active
        if active {
            lastMouseLocation = NSEvent.mouseLocation
            lastMouseMoveDate = Date()
            controlsVisible = true
            // A button that is already held when the saver appears must not count as a click.
            wasMouseDown = true
        } else {
            hoveredControl = nil
            pressedControl = nil
        }
    }

    // MARK: Hit testing and idle handling

    private func tick() {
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
        defer { wasMouseDown = isDown }

        guard isSaverActive, let window = hostView?.window else {
            if hoveredControl != nil { hoveredControl = nil }
            return
        }

        let now = Date()
        let loc = NSEvent.mouseLocation
        if hypot(loc.x - lastMouseLocation.x, loc.y - lastMouseLocation.y) > 3 {
            lastMouseLocation = loc
            lastMouseMoveDate = now
            if !controlsVisible {
                withAnimation(.easeOut(duration: 0.25)) { controlsVisible = true }
            }
        } else if prefs.autoHideControls, controlsVisible, now.timeIntervalSince(lastMouseMoveDate) > 6 {
            withAnimation(.easeInOut(duration: 0.8)) { controlsVisible = false }
        }

        if prefs.burnInProtection, now.timeIntervalSince(lastDriftDate) > 45 {
            lastDriftDate = now
            withAnimation(.easeInOut(duration: 6)) {
                driftOffset = CGSize(width: .random(in: -14...14), height: .random(in: -10...10))
            }
        }

        // Map the mouse to this view using the screen it is on (the saver fills its screen).
        // With several displays every screen has its own saver instance, so ignore the mouse
        // when it is on another screen; otherwise one click would be handled twice.
        guard let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(loc) }) ?? NSScreen.main else {
            if hoveredControl != nil { hoveredControl = nil }
            return
        }
        if let ownScreen = window.screen,
           NSScreen.screens.contains(ownScreen),
           ownScreen.frame != mouseScreen.frame {
            if hoveredControl != nil { hoveredControl = nil }
            return
        }

        let pt = CGPoint(x: loc.x - mouseScreen.frame.minX, y: mouseScreen.frame.maxY - loc.y)
        let lyricsViewport = controlFrames["lyricsViewport"]
        let hitEntry = controlFrames.first(where: { key, rect in
            if key == "lyricsViewport" { return false }
            // Lines scrolled out of the lyrics list are still laid out; ignore them.
            if key.hasPrefix("lyric_"), let viewport = lyricsViewport, !viewport.contains(pt) { return false }
            return rect.insetBy(dx: -4, dy: -4).contains(pt)
        })
        let hitID = hitEntry?.key

        if hoveredControl != hitID {
            withAnimation(.easeOut(duration: 0.12)) {
                hoveredControl = hitID
            }
        }

        guard isDown && !wasMouseDown else { return }
        lastMouseMoveDate = now
        if !controlsVisible {
            withAnimation(.easeOut(duration: 0.25)) { controlsVisible = true }
        }
        guard let entry = hitEntry else { return }
        handleClick(on: entry.key, frame: entry.value, at: pt)
    }

    private func handleClick(on id: String, frame: CGRect, at pt: CGPoint) {
        let ratio = max(0, min(1, Double((pt.x - frame.minX) / max(frame.width, 1))))
        if id == "progressBar" {
            seekTo(ratio * duration)
        } else if id == "volumeBar" {
            setVolume(Int((ratio * 100).rounded()))
        } else if id.hasPrefix("lyric_") {
            if let idx = Int(id.dropFirst("lyric_".count)),
               lyrics.indices.contains(idx),
               lyrics[idx].isSynchronized {
                seekTo(lyrics[idx].time - prefs.lyricsOffset)
            }
        } else {
            triggerControl(id)
        }
    }

    // MARK: Commands

    func seekTo(_ targetSeconds: TimeInterval) {
        guard targetSeconds.isFinite, !currentTrackKey.isEmpty else { return }
        let now = Date()
        guard now.timeIntervalSince(lastActionDate) > 0.12 else { return }
        lastActionDate = now

        let clamped = max(0, min(duration - 0.5, targetSeconds))
        syncedPosition = clamped
        lastSyncDate = now
        position = clamped
        updateActiveLine(for: clamped)

        let formatted = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), clamped)
        sendToBridge("/seek/\(formatted)")
    }

    func setVolume(_ value: Int) {
        guard volume >= 0 else { return }
        let clamped = max(0, min(100, value))
        let now = Date()
        guard now.timeIntervalSince(lastActionDate) > 0.08 else { return }
        lastActionDate = now
        lastSettingsChangeDate = now
        volume = clamped
        sendToBridge("/volume/\(clamped)")
    }

    func adjustLyricsOffset(by delta: Double) {
        var updated = prefs
        let stepped = ((prefs.lyricsOffset + delta) * 4).rounded() / 4
        updated.lyricsOffset = delta == 0 ? 0 : max(-10, min(10, stepped))
        updated.save()
        prefs = updated
        updateActiveLine(for: position)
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
            var updated = prefs
            updated.themeIndex = SaverTheme.normalized(prefs.themeIndex + 1)
            updated.save()
            controlFrames.removeAll()
            withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
                prefs = updated
            }
            return
        }

        // Playback commands make no sense without a track; avoid starting random playback.
        guard !currentTrackKey.isEmpty else { return }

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
        case "volup", "voldown":
            guard volume >= 0 else { return }
            lastSettingsChangeDate = now
            volume = max(0, min(100, volume + (cmd == "volup" ? 10 : -10)))
        case "shuffle":
            lastSettingsChangeDate = now
            shuffle.toggle()
        case "favorite":
            guard canFavorite else { return }
            lastSettingsChangeDate = now
            isFavorite.toggle()
        case "repeat":
            lastSettingsChangeDate = now
            if mediaSource == "Spotify" {
                repeatMode = repeatMode == "off" ? "all" : "off"
            } else {
                repeatMode = repeatMode == "off" ? "all" : (repeatMode == "all" ? "one" : "off")
            }
        default:
            break
        }

        sendToBridge("/control/\(cmd)")
    }

    private func sendToBridge(_ path: String) {
        guard let request = bridgeRequest(path: path) else { return }
        noCacheSession.dataTask(with: request).resume()
    }

    // MARK: Bridge polling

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
                self.applyBridgeState(json)
            }
        }.resume()
    }

    private func applyBridgeState(_ json: [String: Any]?) {
        guard let json = json else {
            bridgeConnected = false
            return
        }
        bridgeConnected = true
        bridgeLastUpdate = Date()

        let t = (json["title"] as? String) ?? ""
        guard !t.isEmpty else {
            clearCurrentTrack()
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
        let source = (json["source"] as? String) ?? ""
        if mediaSource != source { mediaSource = source }

        if Date().timeIntervalSince(lastSettingsChangeDate) > 1.5 {
            let reportedVolume = (json["volume"] as? Int) ?? -1
            if volume != reportedVolume { volume = reportedVolume }
            let reportedShuffle = (json["shuffle"] as? Bool) ?? false
            if shuffle != reportedShuffle { shuffle = reportedShuffle }
            let reportedRepeat = (json["repeat"] as? String) ?? "off"
            if repeatMode != reportedRepeat { repeatMode = reportedRepeat }
            let reportedCanFavorite = (json["canFavorite"] as? Bool) ?? false
            if canFavorite != reportedCanFavorite { canFavorite = reportedCanFavorite }
            let reportedFavorite = (json["favorite"] as? Bool) ?? false
            if isFavorite != reportedFavorite { isFavorite = reportedFavorite }
        }

        let transitDelay = ts > 0 ? max(0, min(0.25, Date().timeIntervalSince1970 - ts)) : 0.0
        let exactPos = playing ? min(dur, rawPos + transitDelay) : rawPos

        if artKey != currentTrackKey {
            lyricsTask?.cancel()
            lyricsTask = nil
            currentTrackKey = artKey
            loadedArtKey = ""
            isFetchingArt = false
            artRequestSeq += 1
            controlFrames = controlFrames.filter { !$0.key.hasPrefix("lyric_") }
            withAnimation(.easeInOut(duration: 0.3)) {
                artwork = nil
            }
            lyrics = []
            activeLineIndex = 0
            isLyricsLoading = true
            lyricsRequestFailed = false
            isInstrumental = false
            if let cachedArtwork = readArtworkCache(expectedKey: artKey) {
                loadedArtKey = artKey
                setArtwork(cachedArtwork, animated: false)
            } else {
                updateAccent(for: nil)
            }
            fetchLyrics(title: t, artist: a, duration: dur, trackKey: artKey)
        }

        if title != t { title = t }
        if artist != a { artist = a }
        if album != alb { album = alb }
        if duration != dur { duration = dur }

        if Date().timeIntervalSince(lastActionDate) > 0.55 {
            let wasPlaying = isPlaying
            if isPlaying != playing { isPlaying = playing }
            if !playing || !wasPlaying || abs(exactPos - position) > 0.08 {
                syncedPosition = exactPos
                lastSyncDate = Date()
                position = exactPos
            }
            updateActiveLine(for: position)
        }

        if !artReadyKey.isEmpty && artReadyKey == currentTrackKey && loadedArtKey != artReadyKey && !isFetchingArt {
            fetchArtworkFromBridge(expectedKey: artReadyKey)
        }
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
                || title != Self.idleTitle
                || artist != Self.idleArtist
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
        title = Self.idleTitle
        artist = Self.idleArtist
        album = ""
        withAnimation(.easeInOut(duration: 0.3)) {
            artwork = nil
        }
        updateAccent(for: nil)
        lyrics = []
        activeLineIndex = 0
        isLyricsLoading = false
        lyricsRequestFailed = false
        isInstrumental = false
        isPlaying = false
        position = 0
        syncedPosition = 0
        duration = 1
        lastSyncDate = Date()
        mediaSource = ""
        volume = -1
        canFavorite = false
        isFavorite = false
    }

    // MARK: Artwork

    private func setArtwork(_ image: NSImage, animated: Bool) {
        if animated {
            withAnimation(.easeInOut(duration: 0.3)) { artwork = image }
        } else {
            artwork = image
        }
        updateAccent(for: image)
    }

    private func updateAccent(for image: NSImage?) {
        guard let image = image,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
            if accentColor != .white {
                withAnimation(.easeInOut(duration: 0.6)) { accentColor = .white }
            }
            return
        }
        let key = currentTrackKey
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let color = Self.accentColor(of: cgImage)
            DispatchQueue.main.async {
                guard let self = self, self.currentTrackKey == key else { return }
                withAnimation(.easeInOut(duration: 0.6)) { self.accentColor = color }
            }
        }
    }

    private static func accentColor(of cgImage: CGImage) -> Color {
        let input = CIImage(cgImage: cgImage)
        guard let filter = CIFilter(name: "CIAreaAverage", parameters: [
            kCIInputImageKey: input,
            kCIInputExtentKey: CIVector(cgRect: input.extent)
        ]), let output = filter.outputImage else { return .white }

        var pixel = [UInt8](repeating: 0, count: 4)
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        context.render(output, toBitmap: &pixel, rowBytes: 4, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBA8, colorSpace: nil)

        let color = NSColor(
            srgbRed: CGFloat(pixel[0]) / 255,
            green: CGFloat(pixel[1]) / 255,
            blue: CGFloat(pixel[2]) / 255,
            alpha: 1
        )
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha)
        guard saturation > 0.12 else { return .white }
        return Color(
            hue: Double(hue),
            saturation: Double(min(0.72, max(0.35, saturation * 1.4))),
            brightness: Double(max(0.86, min(1, brightness * 1.7)))
        )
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
        // Very long keys would exceed the file name limit; fall back to a hash in that case.
        let name = encoded.count > 200 ? String(encoded.prefix(120)) + "-\(UInt(bitPattern: key.hashValue))" : encoded
        return directory.appendingPathComponent(name).appendingPathExtension("data")
    }

    private func readArtworkCache(expectedKey: String) -> NSImage? {
        guard let url = artworkCacheURL(for: expectedKey),
              let data = try? Data(contentsOf: url),
              let image = NSImage(data: data) else {
            return nil
        }
        return image
    }

    private func writeArtworkCache(data: Data, key: String) {
        guard let url = artworkCacheURL(for: key) else { return }
        DispatchQueue.global(qos: .utility).async {
            try? data.write(to: url, options: .atomic)
        }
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
                self.setArtwork(img, animated: true)
                self.writeArtworkCache(data: data, key: expectedKey)
            }
        }.resume()
    }

    // MARK: Lyrics

    private enum LyricsLookup {
        case found([String: Any])
        case notFound
        case failed
    }

    private struct LyricsResult {
        var lines: [LyricLine]
        var instrumental: Bool
    }

    private func fetchLyrics(title: String, artist: String, duration: Double, trackKey: String) {
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cached = readLyricsCache(title: title, artist: cleanArtist, duration: duration) {
            finishLyrics(cached, failed: false, trackKey: trackKey)
            return
        }

        let searchTitle = Self.cleanedTitle(title)
        let searchArtist = Self.primaryArtist(cleanArtist)

        var getComponents = URLComponents(string: "https://lrclib.net/api/get")!
        getComponents.queryItems = [
            URLQueryItem(name: "track_name", value: title),
            URLQueryItem(name: "artist_name", value: cleanArtist),
            URLQueryItem(name: "duration", value: String(Int(duration.rounded())))
        ]
        var searchComponents = URLComponents(string: "https://lrclib.net/api/search")!
        searchComponents.queryItems = [
            URLQueryItem(name: "track_name", value: searchTitle),
            URLQueryItem(name: "artist_name", value: searchArtist)
        ]
        guard let getURL = getComponents.url, let searchURL = searchComponents.url else {
            finishLyrics(LyricsResult(lines: [], instrumental: false), failed: true, trackKey: trackKey)
            return
        }

        lyricsRequest(getURL, trackKey: trackKey) { [weak self] lookup in
            guard let self = self else { return }
            if case .found(let json) = lookup {
                let result = self.parseLyrics(json)
                if !result.lines.isEmpty || result.instrumental {
                    self.writeLyricsCache(title: title, artist: cleanArtist, duration: duration, result: result)
                    self.finishLyrics(result, failed: false, trackKey: trackKey)
                    return
                }
            }

            // Exact lookup failed or had no lyrics: search with a cleaned-up title
            // ("Song - Remastered 2011" → "Song") and pick the closest duration.
            self.lyricsRequest(searchURL, trackKey: trackKey) { [weak self] searchLookup in
                guard let self = self else { return }
                switch searchLookup {
                case .found(let json):
                    let candidates = (json["results"] as? [[String: Any]]) ?? []
                    let result = self.bestSearchMatch(candidates, duration: duration)
                        .map(self.parseLyrics) ?? LyricsResult(lines: [], instrumental: false)
                    self.writeLyricsCache(title: title, artist: cleanArtist, duration: duration, result: result)
                    self.finishLyrics(result, failed: false, trackKey: trackKey)
                case .notFound:
                    let empty = LyricsResult(lines: [], instrumental: false)
                    self.writeLyricsCache(title: title, artist: cleanArtist, duration: duration, result: empty)
                    self.finishLyrics(empty, failed: false, trackKey: trackKey)
                case .failed:
                    // Not cached, so the next time this track plays the lookup is retried.
                    self.finishLyrics(LyricsResult(lines: [], instrumental: false), failed: true, trackKey: trackKey)
                }
            }
        }
    }

    private func lyricsRequest(_ url: URL, trackKey: String, completion: @escaping (LyricsLookup) -> Void) {
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        req.setValue("MusicLockSaver/1.5.0 (https://github.com/kayametehan/homebrew-musiclock)", forHTTPHeaderField: "User-Agent")

        let task = URLSession.shared.dataTask(with: req) { data, response, error in
            let statusCode = (response as? HTTPURLResponse)?.statusCode
            let lookup: LyricsLookup
            if error != nil || statusCode == nil {
                lookup = .failed
            } else if statusCode == 404 {
                lookup = .notFound
            } else if let statusCode = statusCode, (200..<300).contains(statusCode), let data = data,
                      let object = try? JSONSerialization.jsonObject(with: data) {
                if let dict = object as? [String: Any] {
                    lookup = .found(dict)
                } else if let array = object as? [[String: Any]] {
                    lookup = array.isEmpty ? .notFound : .found(["results": array])
                } else {
                    lookup = .failed
                }
            } else {
                lookup = .failed
            }
            DispatchQueue.main.async {
                guard self.currentTrackKey == trackKey else { return }
                completion(lookup)
            }
        }
        lyricsTask = task
        task.resume()
    }

    private func bestSearchMatch(_ candidates: [[String: Any]], duration: Double) -> [String: Any]? {
        let closeEnough = candidates.filter { candidate in
            guard duration > 1, let candidateDuration = candidate["duration"] as? Double else { return true }
            return abs(candidateDuration - duration) <= 5
        }
        func hasText(_ candidate: [String: Any], _ key: String) -> Bool {
            !((candidate[key] as? String) ?? "").isEmpty
        }
        return closeEnough.first(where: { hasText($0, "syncedLyrics") })
            ?? closeEnough.first(where: { hasText($0, "plainLyrics") })
            ?? closeEnough.first(where: { ($0["instrumental"] as? Bool) == true })
    }

    private func parseLyrics(_ json: [String: Any]) -> LyricsResult {
        if let synced = json["syncedLyrics"] as? String, !synced.isEmpty {
            let lines = parseLRC(synced)
            if !lines.isEmpty { return LyricsResult(lines: lines, instrumental: false) }
        }
        if let plain = json["plainLyrics"] as? String, !plain.isEmpty {
            let lines = plain.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .map { LyricLine(time: 0, text: $0, isSynchronized: false) }
            return LyricsResult(lines: lines, instrumental: false)
        }
        return LyricsResult(lines: [], instrumental: (json["instrumental"] as? Bool) ?? false)
    }

    private func finishLyrics(_ result: LyricsResult, failed: Bool, trackKey: String) {
        guard currentTrackKey == trackKey else { return }
        lyricsTask = nil
        controlFrames = controlFrames.filter { !$0.key.hasPrefix("lyric_") }
        lyrics = result.lines
        isInstrumental = result.instrumental
        activeLineIndex = 0
        isLyricsLoading = false
        lyricsRequestFailed = failed
        updateActiveLine(for: position)
    }

    static func cleanedTitle(_ title: String) -> String {
        var result = title
        // "Song (feat. X)", "Song [Live]", "Song - Remastered 2011", "Song - Radio Edit"
        let patterns = [
            #"\s*[\(\[](feat\.?|ft\.?|with|from|remaster|live|bonus|deluxe|radio|single|album|explicit|clean|mono|stereo|\d{4})[^\)\]]*[\)\]]"#,
            #"\s+-\s+.*(remaster|version|edit|mix|live|mono|stereo|bonus|deluxe|acoustic|single).*$"#
        ]
        for pattern in patterns {
            result = result.replacingOccurrences(of: pattern, with: "", options: [.regularExpression, .caseInsensitive])
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? title : trimmed
    }

    static func primaryArtist(_ artist: String) -> String {
        let separators = [", ", " & ", " feat. ", " feat ", " ft. ", " x ", " X ", " and "]
        var result = artist
        for separator in separators {
            if let range = result.range(of: separator, options: .caseInsensitive) {
                result = String(result[..<range.lowerBound])
            }
        }
        let trimmed = result.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? artist : trimmed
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
        let name = encoded.count > 200 ? String(encoded.prefix(120)) + "-\(UInt(bitPattern: identity.hashValue))" : encoded
        return directory.appendingPathComponent(name).appendingPathExtension("json")
    }

    private func readLyricsCache(title: String, artist: String, duration: Double) -> LyricsResult? {
        guard let url = lyricsCacheURL(title: title, artist: artist, duration: duration),
              let data = try? Data(contentsOf: url),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let savedAt = json["savedAt"] as? Double,
              let entries = json["lines"] as? [[String: Any]] else {
            return nil
        }
        if (json["failed"] as? Bool) == true { return nil }

        let lines = entries.compactMap { entry -> LyricLine? in
            guard let text = entry["text"] as? String,
                  !text.isEmpty else { return nil }
            let time = (entry["time"] as? Double) ?? 0
            let synchronized = (entry["synchronized"] as? Bool) ?? false
            return LyricLine(time: time, text: text, isSynchronized: synchronized)
        }
        let instrumental = (json["instrumental"] as? Bool) ?? false
        // Found lyrics stay cached for 30 days; "not found" is retried after a day because
        // LRCLIB is community-maintained and gains new lyrics constantly.
        let maxAge: TimeInterval = (lines.isEmpty && !instrumental) ? 24 * 60 * 60 : 30 * 24 * 60 * 60
        guard Date().timeIntervalSince1970 - savedAt < maxAge else { return nil }
        return LyricsResult(lines: lines, instrumental: instrumental)
    }

    private func writeLyricsCache(title: String, artist: String, duration: Double, result: LyricsResult) {
        guard let url = lyricsCacheURL(title: title, artist: artist, duration: duration) else { return }
        let entries: [[String: Any]] = result.lines.map {
            ["time": $0.time, "text": $0.text, "synchronized": $0.isSynchronized]
        }
        let json: [String: Any] = [
            "savedAt": Date().timeIntervalSince1970,
            "lines": entries,
            "failed": false,
            "instrumental": result.instrumental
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
        let adjusted = t + prefs.lyricsOffset
        let idx = lyrics.lastIndex(where: { $0.time <= adjusted - 0.12 }) ?? 0
        if activeLineIndex != idx {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.88)) {
                activeLineIndex = idx
            }
        }
    }
}

// MARK: - Small views

struct LiveEqualizerView: View {
    let isPlaying: Bool
    var color: Color = .white

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.14)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            HStack(alignment: .bottom, spacing: 2.5) {
                ForEach(0..<3, id: \.self) { idx in
                    let wave = abs(sin(t * (3.6 + Double(idx) * 1.1) + Double(idx) * 1.4))
                    let barHeight: CGFloat = isPlaying ? (4 + CGFloat(wave) * 10) : 4
                    Capsule()
                        .fill(color.opacity(isPlaying ? 0.9 : 0.35))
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

private func hitFrame(_ id: String, inset: CGFloat = 0, dy: CGFloat? = nil) -> some View {
    GeometryReader { g in
        Color.clear.preference(
            key: ControlFramePreferenceKey.self,
            value: [id: g.frame(in: .named("SaverRoot")).insetBy(dx: inset, dy: dy ?? inset)]
        )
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
        .opacity(player.controlsVisible ? 1 : 0)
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
            .background(hitFrame(id, inset: -6))
    }
}

struct SecondaryControlsView: View {
    @ObservedObject var player: SaverMusicManager
    let width: CGFloat

    var body: some View {
        HStack(spacing: 8) {
            toggleButton(id: "shuffle", systemName: "shuffle", isOn: player.shuffle)
            if player.canFavorite {
                toggleButton(id: "favorite", systemName: player.isFavorite ? "heart.fill" : "heart", isOn: player.isFavorite)
            }
            Spacer(minLength: 4)
            if player.volume >= 0 {
                toggleButton(id: "voldown", systemName: "speaker.fill", isOn: false)
                volumeBar(width: max(60, min(150, width * 0.38)))
                toggleButton(id: "volup", systemName: "speaker.wave.3.fill", isOn: false)
            }
            Spacer(minLength: 4)
            toggleButton(
                id: "repeat",
                systemName: player.repeatMode == "one" ? "repeat.1" : "repeat",
                isOn: player.repeatMode != "off"
            )
        }
        .frame(width: width, height: 30)
        .opacity(player.controlsVisible ? 1 : 0)
    }

    @ViewBuilder
    private func toggleButton(id: String, systemName: String, isOn: Bool) -> some View {
        let isHovered = player.hoveredControl == id
        let isPressed = player.pressedControl == id
        ZStack(alignment: .bottom) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(isOn ? player.accentColor : .white.opacity(isHovered ? 0.92 : 0.55))
                .frame(width: 28, height: 28)
                .background(Circle().fill(Color.white.opacity(isPressed ? 0.24 : (isHovered ? 0.12 : 0))))
            if isOn {
                Circle()
                    .fill(player.accentColor)
                    .frame(width: 3.5, height: 3.5)
                    .offset(y: 3)
            }
        }
        .scaleEffect(isPressed ? 0.88 : (isHovered ? 1.1 : 1.0))
        .background(hitFrame(id, inset: -4))
    }

    @ViewBuilder
    private func volumeBar(width: CGFloat) -> some View {
        let isHovered = player.hoveredControl == "volumeBar"
        let level = CGFloat(max(0, min(100, player.volume))) / 100
        ZStack(alignment: .leading) {
            Capsule()
                .fill(.white.opacity(isHovered ? 0.26 : 0.16))
            Capsule()
                .fill(.white.opacity(isHovered ? 0.95 : 0.7))
                .frame(width: width * level)
        }
        .frame(width: width, height: isHovered ? 6 : 4)
        .animation(.easeOut(duration: 0.15), value: player.volume)
        .background(hitFrame("volumeBar", inset: 0, dy: -10))
    }
}

struct ThemePillButton: View {
    @ObservedObject var player: SaverMusicManager

    var body: some View {
        let mode = SaverTheme.normalized(player.themeIndex)
        let isHovered = player.hoveredControl == "theme"
        let isPressed = player.pressedControl == "theme"

        Image(systemName: SaverTheme.icons[mode])
            .font(.system(size: 15, weight: .semibold))
            .foregroundStyle(.white.opacity(isHovered ? 1.0 : 0.72))
            .frame(width: 38, height: 38)
            .background(
                Circle()
                    .fill(Color.white.opacity(isPressed ? 0.28 : (isHovered ? 0.18 : 0.10)))
            )
            .scaleEffect(isPressed ? 0.94 : (isHovered ? 1.05 : 1.0))
            .background(hitFrame("theme"))
            .opacity(player.controlsVisible ? 1 : 0)
    }
}

// MARK: - Theme artwork

struct CassetteView: View {
    let artwork: NSImage?
    let title: String
    let artist: String
    let isPlaying: Bool
    let progress: Double
    let accent: Color
    let width: CGFloat

    var body: some View {
        let height = width * 0.64
        let paper = Color(red: 0.95, green: 0.92, blue: 0.85)

        ZStack(alignment: .top) {
            RoundedRectangle(cornerRadius: width * 0.045, style: .continuous)
                .fill(LinearGradient(colors: [Color(white: 0.2), Color(white: 0.09)], startPoint: .top, endPoint: .bottom))
                .overlay(
                    RoundedRectangle(cornerRadius: width * 0.045, style: .continuous)
                        .stroke(Color.white.opacity(0.12), lineWidth: 1)
                )
                .shadow(color: .black.opacity(0.5), radius: 24, y: 14)

            VStack(spacing: height * 0.05) {
                // Paper label with the artwork and a handwritten title.
                VStack(spacing: 0) {
                    accent.frame(height: height * 0.045)
                    HStack(spacing: 12) {
                        Group {
                            if let artwork = artwork {
                                Image(nsImage: artwork).resizable().aspectRatio(1, contentMode: .fill)
                            } else {
                                Color.black.opacity(0.15)
                            }
                        }
                        .frame(width: height * 0.17, height: height * 0.17)
                        .clipShape(RoundedRectangle(cornerRadius: 3))

                        VStack(alignment: .leading, spacing: 0) {
                            Text(title)
                                .font(.custom("Marker Felt", size: height * 0.085))
                                .foregroundStyle(Color(red: 0.1, green: 0.12, blue: 0.3))
                                .lineLimit(1)
                                .minimumScaleFactor(0.5)
                            Text(artist)
                                .font(.custom("Noteworthy", size: height * 0.06))
                                .foregroundStyle(Color(red: 0.2, green: 0.2, blue: 0.35).opacity(0.85))
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        Text("A")
                            .font(.custom("Marker Felt", size: height * 0.12))
                            .foregroundStyle(accent.opacity(0.9))
                    }
                    .padding(.horizontal, width * 0.04)
                    .padding(.vertical, height * 0.03)

                    reelWindow(width: width * 0.62, height: height * 0.22)
                        .padding(.bottom, height * 0.05)
                }
                .frame(width: width * 0.88)
                .background(RoundedRectangle(cornerRadius: 6).fill(paper))

                CassetteBottomShape()
                    .fill(Color(white: 0.13))
                    .overlay(
                        HStack(spacing: width * 0.24) {
                            Circle().fill(Color.black.opacity(0.7)).frame(width: height * 0.05)
                            Circle().fill(Color.black.opacity(0.7)).frame(width: height * 0.05)
                        }
                    )
                    .overlay(CassetteBottomShape().stroke(Color.white.opacity(0.1), lineWidth: 1))
                    .frame(width: width * 0.62, height: height * 0.17)
            }
            .padding(.top, height * 0.06)

            // Corner screws
            VStack {
                HStack { screw; Spacer(); screw }
                Spacer()
                HStack { screw; Spacer(); screw }
            }
            .padding(width * 0.022)
        }
        .frame(width: width, height: height)
    }

    private var screw: some View {
        Circle()
            .fill(Color(white: 0.35))
            .overlay(Rectangle().fill(Color.black.opacity(0.5)).frame(height: 1).rotationEffect(.degrees(35)))
            .frame(width: width * 0.025, height: width * 0.025)
    }

    private func reelWindow(width: CGFloat, height: CGFloat) -> some View {
        let clamped = max(0, min(1, progress))
        let reelSize = height * 0.62
        let maxTape = height * 1.5
        return TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            let angle = isPlaying ? (context.date.timeIntervalSinceReferenceDate * 140).truncatingRemainder(dividingBy: 360) : 0
            ZStack {
                RoundedRectangle(cornerRadius: height * 0.5, style: .continuous)
                    .fill(Color(white: 0.06))
                // Tape running between the reels
                Rectangle()
                    .fill(Color(red: 0.24, green: 0.15, blue: 0.1))
                    .frame(width: width * 0.5, height: 2)
                    .offset(y: height * 0.3)
                HStack {
                    reel(angle: angle, tape: reelSize + (maxTape - reelSize) * CGFloat(1 - clamped), hub: reelSize)
                    Spacer()
                    reel(angle: angle, tape: reelSize + (maxTape - reelSize) * CGFloat(clamped), hub: reelSize)
                }
                .padding(.horizontal, width * 0.1)
            }
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: height * 0.5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: height * 0.5, style: .continuous)
                    .stroke(Color.black.opacity(0.6), lineWidth: 2)
            )
        }
    }

    private func reel(angle: Double, tape: CGFloat, hub: CGFloat) -> some View {
        ZStack {
            Circle()
                .fill(Color(red: 0.22, green: 0.14, blue: 0.09))
                .frame(width: tape, height: tape)
            Circle()
                .fill(Color(white: 0.92))
                .frame(width: hub, height: hub)
            ForEach(0..<6, id: \.self) { index in
                Capsule()
                    .fill(Color(white: 0.55))
                    .frame(width: hub * 0.12, height: hub * 0.32)
                    .offset(y: -hub * 0.22)
                    .rotationEffect(.degrees(Double(index) * 60))
            }
            Circle()
                .fill(Color(white: 0.25))
                .frame(width: hub * 0.22, height: hub * 0.22)
        }
        .rotationEffect(.degrees(angle))
        .frame(width: hub, height: hub)
        .animation(.easeInOut(duration: 0.6), value: tape)
    }
}

struct CassetteBottomShape: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let inset = rect.width * 0.08
        path.move(to: CGPoint(x: rect.minX + inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - inset, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

struct RingVisualizerView: View {
    let artwork: NSImage?
    let size: CGFloat
    let isPlaying: Bool
    let accent: Color

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !isPlaying)) { context in
            let t = context.date.timeIntervalSinceReferenceDate
            ZStack {
                Circle()
                    .fill(accent.opacity(isPlaying ? 0.28 : 0.12))
                    .frame(width: size * 0.78, height: size * 0.78)
                    .blur(radius: size * 0.12)

                Canvas { context, canvasSize in
                    let center = CGPoint(x: canvasSize.width / 2, y: canvasSize.height / 2)
                    let inner = size * 0.385
                    let bars = 96
                    for index in 0..<bars {
                        let fraction = Double(index) / Double(bars)
                        let angle = fraction * 2 * .pi - .pi / 2
                        let i = Double(index)
                        let energy: Double
                        if isPlaying {
                            let a = sin(t * 2.3 + i * 0.31)
                            let b = sin(t * 1.4 - i * 0.17 + 1.3)
                            let c = sin(t * 3.7 + i * 0.07)
                            energy = max(0.06, min(1, 0.45 + 0.3 * a * b + 0.25 * c))
                        } else {
                            energy = 0.08
                        }
                        let length = size * (0.025 + 0.085 * energy)
                        let start = CGPoint(x: center.x + cos(angle) * inner, y: center.y + sin(angle) * inner)
                        let end = CGPoint(x: center.x + cos(angle) * (inner + length), y: center.y + sin(angle) * (inner + length))
                        var path = Path()
                        path.move(to: start)
                        path.addLine(to: end)
                        context.stroke(
                            path,
                            with: .color(accent.opacity(0.35 + 0.6 * energy)),
                            style: StrokeStyle(lineWidth: size * 0.011, lineCap: .round)
                        )
                    }
                }
                .frame(width: size, height: size)

                Group {
                    if let artwork = artwork {
                        Image(nsImage: artwork).resizable().aspectRatio(1, contentMode: .fill)
                    } else {
                        Circle().fill(Color.white.opacity(0.06))
                            .overlay(Image(systemName: "music.note").font(.system(size: size * 0.1)).foregroundStyle(.white.opacity(0.3)))
                    }
                }
                .frame(width: size * 0.68, height: size * 0.68)
                .clipShape(Circle())
                .overlay(Circle().stroke(Color.white.opacity(0.18), lineWidth: 1.5))
                .rotationEffect(.degrees(isPlaying ? (t * 6).truncatingRemainder(dividingBy: 360) : 0))
                .shadow(color: .black.opacity(0.5), radius: 20, y: 10)
            }
            .frame(width: size, height: size)
        }
    }
}

// MARK: - Main view

struct SaverMusicView: View {
    @ObservedObject var player: SaverMusicManager
    let isPreview: Bool

    var body: some View {
        GeometryReader { geo in
            let isCompact = geo.size.width < 850
            let mode = SaverTheme.normalized(player.themeIndex)

            ZStack {
                Color.black

                if let artwork = player.artwork, mode == SaverTheme.cover, !isPreview, !isCompact {
                    Image(nsImage: artwork)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .scaleEffect(player.ambientBreath ? 1.04 : 1.0)
                        .brightness(-0.06)
                        .clipped()
                        .overlay(
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0.35),
                                    .init(color: .black.opacity(0.55), location: 0.7),
                                    .init(color: .black.opacity(0.9), location: 1.0)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )
                        .transition(.opacity)
                } else if let artwork = player.artwork {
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
                    ZStack {
                        Group {
                            if mode == 2 || isCompact {
                                posterModeView(geo: geo)
                            } else if mode == SaverTheme.cover {
                                coverModeView(geo: geo)
                            } else if mode == SaverTheme.cassette {
                                cassetteModeView(geo: geo)
                            } else if mode == SaverTheme.ring {
                                ringModeView(geo: geo)
                            } else if mode == SaverTheme.magazine {
                                magazineModeView(geo: geo)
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

                        topBar
                            .padding(.top, 56)
                            .padding(.horizontal, 44)
                            .frame(maxHeight: .infinity, alignment: .top)

                    }
                    .offset(player.driftOffset)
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

    private var topBar: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top) {
                ThemePillButton(player: player)
                Spacer()
            }
        }
    }

    @ViewBuilder
    private func controlsBlock(width: CGFloat) -> some View {
        TransportControlsView(player: player, width: width)
        if player.prefs.showSecondaryControls && !player.title.isEmpty && player.mediaSource != "" {
            SecondaryControlsView(player: player, width: width)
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
        let artSize = min(260, geo.size.height * 0.25)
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

            controlsBlock(width: barWidth)

            posterLyricsPanel(width: min(640, geo.size.width * 0.6))
        }
    }

    @ViewBuilder
    private func auroraModeView(geo: GeometryProxy) -> some View {
        let artSize = min(220, geo.size.height * 0.25)
        ZStack {
            LinearGradient(
                colors: [
                    player.accentColor.opacity(0.16),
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
                    .frame(width: artSize, alignment: .leading)

                    progressBar(width: artSize)
                    controlsBlock(width: artSize)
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
        VStack(alignment: .leading, spacing: 20) {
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
            controlsBlock(width: barWidth)
        }
        .frame(width: barWidth, alignment: .leading)
    }

    private var emptyLyricsMessage: String {
        if player.isLyricsLoading { return "Sözler yükleniyor…" }
        if player.isInstrumental { return "♪ Enstrümantal" }
        if player.lyricsRequestFailed { return "Sözlere şu anda ulaşılamıyor" }
        if player.title == SaverMusicManager.idleTitle { return "Bir parça çaldığında sözler burada görünecek" }
        return "Bu parça için söz bulunamadı"
    }

    @ViewBuilder
    private func minimalLyricsPanel(width: CGFloat) -> some View {
        let indices = visibleLyricIndices(limit: 3)
        VStack(alignment: .leading, spacing: 10) {
            if indices.isEmpty {
                Text(emptyLyricsMessage)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.white.opacity(0.48))
            } else {
                ForEach(indices, id: \.self) { index in
                    let isActive = index == player.activeLineIndex
                    Text(player.lyrics[index].text)
                        .font(.system(size: isActive ? 24 : 17, weight: isActive ? .bold : .medium))
                        .foregroundStyle(.white.opacity(isActive ? 1.0 : 0.38))
                        .shadow(color: isActive ? player.accentColor.opacity(0.45) : .clear, radius: 12)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                        .animation(.easeInOut(duration: 0.22), value: player.activeLineIndex)
                        .background(hitFrame("lyric_\(index)"))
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
                Text(emptyLyricsMessage)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)
            } else {
                ForEach(indices, id: \.self) { index in
                    let isActive = index == player.activeLineIndex
                    Text(player.lyrics[index].text)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(.white.opacity(isActive ? 1.0 : (isSynchronized ? 0.46 : 0.72)))
                        .shadow(color: isActive && isSynchronized ? player.accentColor.opacity(0.45) : .clear, radius: 10)
                        .multilineTextAlignment(.center)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .contentTransition(.opacity)
                        .animation(.easeInOut(duration: 0.22), value: player.lyrics[index].text)
                        .background(hitFrame("lyric_\(index)"))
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
                    .background(
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(Color.white.opacity(0.05))
                    )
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
                    LiveEqualizerView(isPlaying: player.isPlaying, color: player.accentColor)
                }
            }
            .frame(width: blockWidth)

            progressBar(width: blockWidth)

            controlsBlock(width: blockWidth)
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
                        .fill(player.accentColor.opacity(isBarHovered ? 1.0 : 0.92))
                        .frame(width: bar.size.width * progress, height: barHeight)
                }
            }
            .frame(height: 7)
            .background(hitFrame("progressBar", inset: 0, dy: -10))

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

    /// Line the lyrics list should keep centered: the active line for synced lyrics, an
    /// estimate from the playback progress for plain lyrics.
    private var lyricsScrollTarget: Int {
        guard !player.lyrics.isEmpty else { return 0 }
        if player.lyrics.first?.isSynchronized == true {
            return min(max(player.activeLineIndex, 0), player.lyrics.count - 1)
        }
        let progress = max(0, min(1, player.position / max(player.duration, 1)))
        return min(player.lyrics.count - 1, Int(progress * Double(player.lyrics.count)))
    }

    @ViewBuilder
    private func lyricsColumn(geo: GeometryProxy) -> some View {
        let colWidth = min(560, geo.size.width * 0.45)
        let colHeight = min(460, geo.size.height * 0.5)
        let isSynchronized = player.lyrics.first?.isSynchronized ?? false

        Group {
            if player.lyrics.isEmpty {
                Text(emptyLyricsMessage)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white.opacity(0.58))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            } else {
                ScrollViewReader { proxy in
                    ScrollView(.vertical, showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 24) {
                            ForEach(player.lyrics.indices, id: \.self) { index in
                                lyricsListLine(index: index, isSynchronized: isSynchronized)
                                    .id(index)
                            }
                        }
                        .padding(.vertical, colHeight / 2)
                    }
                    .task(id: "\(player.lyrics.first?.id.uuidString ?? "")-\(lyricsScrollTarget)") {
                        withAnimation(.spring(response: 0.6, dampingFraction: 0.9)) {
                            proxy.scrollTo(lyricsScrollTarget, anchor: .center)
                        }
                    }
                }
                .mask(
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0),
                            .init(color: .black, location: 0.18),
                            .init(color: .black, location: 0.82),
                            .init(color: .clear, location: 1)
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )
                .background(hitFrame("lyricsViewport"))
            }
        }
        .frame(width: colWidth, height: colHeight, alignment: .center)
    }

    @ViewBuilder
    private func lyricsListLine(index: Int, isSynchronized: Bool) -> some View {
        let distance = abs(index - player.activeLineIndex)
        let isActive = isSynchronized && index == player.activeLineIndex
        let isHovered = isSynchronized && player.hoveredControl == "lyric_\(index)"
        let baseOpacity = isActive
            ? 1.0
            : (isSynchronized ? max(0.14, 0.52 - Double(distance) * 0.1) : 0.78)

        Text(player.lyrics[index].text)
            .font(.system(size: 25, weight: .bold))
            .tracking(-0.3)
            .foregroundStyle(.white.opacity(isHovered ? max(baseOpacity, 0.8) : baseOpacity))
            .shadow(color: isActive ? player.accentColor.opacity(0.5) : .clear, radius: 14)
            .blur(radius: isSynchronized && !isActive && !isHovered && distance <= 6 ? min(2.2, Double(distance) * 0.5) : 0)
            .scaleEffect(isActive ? 1.0 : 0.96, anchor: .leading)
            .multilineTextAlignment(.leading)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(.easeInOut(duration: 0.3), value: player.activeLineIndex)
            .background(hitFrame("lyric_\(index)"))
    }

    // MARK: Cover theme

    @ViewBuilder
    private func coverModeView(geo: GeometryProxy) -> some View {
        let barWidth = min(460, geo.size.width * 0.34)
        let isSynchronized = player.lyrics.first?.isSynchronized ?? false

        VStack(alignment: .leading, spacing: 14) {
            Spacer(minLength: 0)

            if isSynchronized, player.lyrics.indices.contains(player.activeLineIndex) {
                let index = player.activeLineIndex
                VStack(alignment: .leading, spacing: 6) {
                    Text(player.lyrics[index].text)
                        .font(.system(size: 34, weight: .bold))
                        .foregroundStyle(.white)
                        .shadow(color: player.accentColor.opacity(0.55), radius: 16)
                        .lineLimit(2)
                        .background(hitFrame("lyric_\(index)"))
                    if player.lyrics.indices.contains(index + 1) {
                        Text(player.lyrics[index + 1].text)
                            .font(.system(size: 21, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.45))
                            .lineLimit(1)
                            .background(hitFrame("lyric_\(index + 1)"))
                    }
                }
                .frame(maxWidth: geo.size.width * 0.7, alignment: .leading)
                .animation(.easeInOut(duration: 0.3), value: player.activeLineIndex)
                .padding(.bottom, 18)
            }

            Text(player.title)
                .font(.system(size: min(64, geo.size.height * 0.07), weight: .heavy))
                .foregroundStyle(.white)
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                .contentTransition(.opacity)

            Text(player.album.isEmpty ? player.artist : "\(player.artist) — \(player.album)")
                .font(.system(size: 20, weight: .semibold))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)

            HStack(alignment: .top, spacing: 36) {
                VStack(spacing: 10) {
                    progressBar(width: barWidth)
                    if player.prefs.showSecondaryControls && player.mediaSource != "" {
                        SecondaryControlsView(player: player, width: barWidth)
                    }
                }
                TransportControlsView(player: player, width: min(300, geo.size.width * 0.22))
                    .padding(.top, -14)
            }
            .padding(.top, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
        .padding(.horizontal, 80)
    }

    // MARK: Cassette, ring and magazine themes

    @ViewBuilder
    private func cassetteModeView(geo: GeometryProxy) -> some View {
        let cassetteWidth = min(470, geo.size.width * 0.32, geo.size.height * 0.62)
        HStack(alignment: .center, spacing: 64) {
            VStack(alignment: .leading, spacing: 18) {
                CassetteView(
                    artwork: player.artwork,
                    title: player.title,
                    artist: player.artist,
                    isPlaying: player.isPlaying,
                    progress: player.position / max(player.duration, 1),
                    accent: player.accentColor,
                    width: cassetteWidth
                )
                progressBar(width: cassetteWidth)
                controlsBlock(width: cassetteWidth)
            }
            lyricsColumn(geo: geo)
        }
    }

    @ViewBuilder
    private func ringModeView(geo: GeometryProxy) -> some View {
        let ringSize = min(400, geo.size.height * 0.36)
        let blockWidth = min(340, ringSize * 0.9)
        HStack(alignment: .center, spacing: 72) {
            VStack(spacing: 16) {
                RingVisualizerView(
                    artwork: player.artwork,
                    size: ringSize,
                    isPlaying: player.isPlaying,
                    accent: player.accentColor
                )
                VStack(spacing: 4) {
                    Text(player.title)
                        .font(.system(size: 22, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(player.artist)
                        .font(.system(size: 15, weight: .medium, design: .rounded))
                        .foregroundStyle(.white.opacity(0.65))
                        .lineLimit(1)
                }
                .frame(width: ringSize)
                progressBar(width: blockWidth)
                controlsBlock(width: blockWidth)
            }
            lyricsColumn(geo: geo)
        }
    }

    @ViewBuilder
    private func magazineModeView(geo: GeometryProxy) -> some View {
        let columnWidth = min(540, geo.size.width * 0.36)
        let isSynchronized = player.lyrics.first?.isSynchronized ?? false
        let quoteIndex = lyricsScrollTarget

        HStack(alignment: .center, spacing: min(90, geo.size.width * 0.06)) {
            VStack(alignment: .leading, spacing: 16) {
                Text(player.mediaSource.isEmpty ? "ŞİMDİ ÇALIYOR" : "ŞİMDİ ÇALIYOR  ·  \(player.mediaSource.uppercased())")
                    .font(.system(size: 11, weight: .semibold))
                    .tracking(4)
                    .foregroundStyle(.white.opacity(0.6))
                Rectangle().fill(.white.opacity(0.55)).frame(width: columnWidth, height: 1)

                HStack(alignment: .top, spacing: 22) {
                    Group {
                        if let artwork = player.artwork {
                            Image(nsImage: artwork)
                                .resizable()
                                .aspectRatio(1, contentMode: .fill)
                        } else {
                            Rectangle().fill(Color.white.opacity(0.06))
                                .overlay(Image(systemName: "music.note").foregroundStyle(.white.opacity(0.3)))
                        }
                    }
                    .frame(width: columnWidth * 0.34, height: columnWidth * 0.34)
                    .clipShape(RoundedRectangle(cornerRadius: 2))
                    .shadow(color: .black.opacity(0.4), radius: 14, y: 8)

                    VStack(alignment: .leading, spacing: 8) {
                        Text(player.title)
                            .font(.system(size: 46, weight: .bold, design: .serif))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .minimumScaleFactor(0.45)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(player.artist)
                            .font(.system(size: 20, weight: .regular, design: .serif).italic())
                            .foregroundStyle(.white.opacity(0.8))
                            .lineLimit(1)
                        if !player.album.isEmpty {
                            Text(player.album)
                                .font(.system(size: 11, weight: .semibold))
                                .tracking(2.5)
                                .textCase(.uppercase)
                                .foregroundStyle(.white.opacity(0.5))
                                .lineLimit(1)
                        }
                    }
                }

                Rectangle().fill(.white.opacity(0.55)).frame(width: columnWidth, height: 1)
                progressBar(width: columnWidth)
                controlsBlock(width: columnWidth)
            }
            .frame(width: columnWidth, alignment: .leading)

            VStack(alignment: .leading, spacing: 18) {
                if player.lyrics.indices.contains(quoteIndex) {
                    Text("\u{201C}")
                        .font(.system(size: 130, weight: .bold, design: .serif))
                        .foregroundStyle(player.accentColor)
                        .frame(height: 70, alignment: .top)
                        .padding(.bottom, -10)

                    Text(player.lyrics[quoteIndex].text)
                        .font(.system(size: 40, weight: .medium, design: .serif).italic())
                        .foregroundStyle(.white)
                        .lineSpacing(4)
                        .lineLimit(4)
                        .minimumScaleFactor(0.6)
                        .fixedSize(horizontal: false, vertical: true)
                        .id("quote-\(quoteIndex)")
                        .transition(.opacity.combined(with: .offset(y: 12)))
                        .background(hitFrame("lyric_\(quoteIndex)"))
                    if player.lyrics.indices.contains(quoteIndex + 1) {
                        Text(player.lyrics[quoteIndex + 1].text)
                            .font(.system(size: 20, weight: .regular, design: .serif).italic())
                            .foregroundStyle(.white.opacity(isSynchronized ? 0.42 : 0.55))
                            .lineLimit(2)
                            .id("next-\(quoteIndex)")
                            .transition(.opacity)
                            .background(hitFrame("lyric_\(quoteIndex + 1)"))
                    }
                } else {
                    Text(emptyLyricsMessage)
                        .font(.system(size: 30, weight: .medium, design: .serif).italic())
                        .foregroundStyle(.white.opacity(0.6))
                }

                if !player.lyrics.isEmpty {
                    Text("— \(player.artist)")
                        .font(.system(size: 12, weight: .semibold))
                        .tracking(3)
                        .textCase(.uppercase)
                        .foregroundStyle(.white.opacity(0.5))
                        .padding(.top, 6)
                }
            }
            .frame(width: columnWidth, alignment: .leading)
            .animation(.easeInOut(duration: 0.45), value: quoteIndex)
        }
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
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, (total % 3600) / 60, total % 60)
        }
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}

// MARK: - Settings sheet

final class SaverConfigModel: ObservableObject {
    @Published var prefs: SaverPreferences

    init(prefs: SaverPreferences) {
        self.prefs = prefs
    }
}

struct SaverConfigView: View {
    @ObservedObject var model: SaverConfigModel
    let onFinish: (SaverPreferences?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("MusicLock Ayarları")
                .font(.title2.bold())

            Picker("Tema", selection: $model.prefs.themeIndex) {
                ForEach(0..<SaverTheme.count, id: \.self) { index in
                    Text(SaverTheme.names[index]).tag(index)
                }
            }

            Toggle("Ses, karıştır ve tekrar kontrolleri", isOn: $model.prefs.showSecondaryControls)
            Toggle("Fare hareketsizken kontrolleri gizle", isOn: $model.prefs.autoHideControls)
            Toggle("Ekran izi koruması (içeriği yavaşça kaydır)", isOn: $model.prefs.burnInProtection)

            Stepper(value: $model.prefs.lyricsOffset, in: -10...10, step: 0.25) {
                Text("Söz zamanlaması: \(String(format: "%+.2f", model.prefs.lyricsOffset)) sn")
            }

            Divider()

            Text("Kısayollar: Boşluk oynat/duraklat · ← → 10 sn · N / P parça · ↑ ↓ ses · S karıştır · R tekrar · L favori (Apple Music) · [ ] söz zamanlaması · 0 sıfırla · T tema")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            HStack {
                Spacer()
                Button("İptal") { onFinish(nil) }
                    .keyboardShortcut(.cancelAction)
                Button("Kaydet") { onFinish(model.prefs) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 440)
    }
}

// MARK: - Screen saver view

@objc(MusicLockSaverView)
class MusicLockSaverView: ScreenSaverView {
    private static let liveViews = NSHashTable<MusicLockSaverView>.weakObjects()
    private static var exitWorkItem: DispatchWorkItem?

    private var hostingView: NSHostingView<SaverMusicView>?
    private var manager: SaverMusicManager?
    private var configWindow: NSWindow?
    private var isAnimatingSaver = false
    private var stoppedBySystem = false

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        setupView(isPreview: isPreview)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupView(isPreview: self.isPreview)
    }

    deinit {
        DistributedNotificationCenter.default().removeObserver(self)
        manager?.invalidate()
    }

    override var isOpaque: Bool { true }

    private func setupView(isPreview: Bool) {
        self.animationTimeInterval = 1.0 / 30.0
        self.wantsLayer = true
        self.layer?.backgroundColor = NSColor.black.cgColor
        self.layer?.masksToBounds = false

        let mgr = SaverMusicManager()
        mgr.isPreview = isPreview
        self.manager = mgr
        let host = NSHostingView(rootView: SaverMusicView(player: mgr, isPreview: isPreview))
        host.frame = self.bounds
        host.autoresizingMask = [.width, .height]
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        host.layer?.masksToBounds = false
        self.addSubview(host)
        self.hostingView = host
        mgr.hostView = host

        Self.liveViews.add(self)

        let center = DistributedNotificationCenter.default()
        center.addObserver(self, selector: #selector(screenSaverWillStop(_:)), name: Notification.Name("com.apple.screensaver.willstop"), object: nil)
        center.addObserver(self, selector: #selector(screenSaverDidStop(_:)), name: Notification.Name("com.apple.screensaver.didstop"), object: nil)
        center.addObserver(self, selector: #selector(screenSaverDidStart(_:)), name: Notification.Name("com.apple.screensaver.didstart"), object: nil)
        center.addObserver(self, selector: #selector(screenDidUnlock(_:)), name: Notification.Name("com.apple.screenIsUnlocked"), object: nil)
    }

    private func syncActiveState() {
        guard let manager = manager else { return }
        let active: Bool
        if let win = self.window, isAnimatingSaver, !stoppedBySystem, !isPreview {
            active = win.isVisible && !win.isMiniaturized && !self.isHidden
        } else {
            active = false
        }
        manager.setActive(active)
    }

    private func deactivate() {
        stoppedBySystem = true
        manager?.setActive(false)
    }

    /// True while the login session is locked. On the lock screen the saver keeps running
    /// behind the lock UI, and that is exactly where its buttons are used.
    private static func sessionIsLocked() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return true }
        return (session["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    @objc private func screenSaverWillStop(_ notification: Notification) {
        guard !Self.sessionIsLocked() else { return }
        deactivate()
    }

    @objc private func screenSaverDidStop(_ notification: Notification) {
        guard !Self.sessionIsLocked() else { return }
        deactivate()
        scheduleExitIfIdle()
    }

    /// The user is back at the desktop: the saver is gone, whatever the saver lifecycle said.
    @objc private func screenDidUnlock(_ notification: Notification) {
        deactivate()
        scheduleExitIfIdle()
    }

    /// On macOS 14+ legacyScreenSaver is not terminated when the saver ends, so old instances
    /// keep their timers and global mouse polling alive (clicks on the desktop used to control
    /// playback). Exit the host process once the saver is gone, unless it hosts a preview.
    private func scheduleExitIfIdle() {
        guard #available(macOS 14.0, *) else { return }
        guard !Self.liveViews.allObjects.contains(where: { $0.isPreview }) else { return }
        Self.exitWorkItem?.cancel()
        let work = DispatchWorkItem {
            let allStopped = MusicLockSaverView.liveViews.allObjects.allSatisfy { $0.stoppedBySystem || !$0.isAnimatingSaver }
            if allStopped && !MusicLockSaverView.sessionIsLocked() { exit(0) }
        }
        Self.exitWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: work)
    }

    @objc private func screenSaverDidStart(_ notification: Notification) {
        Self.exitWorkItem?.cancel()
        Self.exitWorkItem = nil
    }

    override func startAnimation() {
        super.startAnimation()
        Self.exitWorkItem?.cancel()
        Self.exitWorkItem = nil
        isAnimatingSaver = true
        stoppedBySystem = false

        // Older instances left behind on the same screen must stop reacting to the mouse,
        // otherwise one click would be handled twice (e.g. play/pause toggling back).
        if !isPreview {
            for other in Self.liveViews.allObjects where other !== self && !other.isPreview {
                if other.window?.screen == nil || other.window?.screen == self.window?.screen {
                    other.deactivate()
                }
            }
        }

        manager?.applyPreferences(.load())
        syncActiveState()
        manager?.fetchFromBridge()
    }

    override func stopAnimation() {
        super.stopAnimation()
        isAnimatingSaver = false
        manager?.setActive(false)
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncActiveState()
    }

    override func animateOneFrame() {
        syncActiveState()
    }

    override func draw(_ rect: NSRect) {
        super.draw(rect)
        syncActiveState()
    }

    // MARK: Configuration sheet

    override var hasConfigureSheet: Bool { true }

    override var configureSheet: NSWindow? {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 440, height: 420),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let view = SaverConfigView(model: SaverConfigModel(prefs: .load())) { [weak self, weak window] result in
            if let result = result {
                result.save()
                self?.manager?.applyPreferences(result)
            }
            guard let window = window else { return }
            if let parent = window.sheetParent {
                parent.endSheet(window)
            } else {
                window.close()
            }
            self?.configWindow = nil
        }
        window.contentViewController = NSHostingController(rootView: view)
        configWindow = window
        return window
    }

    // MARK: Keyboard

    override var acceptsFirstResponder: Bool { true }

    override func keyDown(with event: NSEvent) {
        guard let manager = manager else {
            super.keyDown(with: event)
            return
        }
        let characters = event.charactersIgnoringModifiers ?? ""
        switch event.keyCode {
        case 49: manager.triggerControl("playpause")   // Space
        case 123: manager.triggerControl("rewind")     // Left arrow
        case 124: manager.triggerControl("forward")    // Right arrow
        case 126: manager.triggerControl("volup")      // Up arrow
        case 125: manager.triggerControl("voldown")    // Down arrow
        default:
            switch characters.lowercased() {
            case "n": manager.triggerControl("next")
            case "p": manager.triggerControl("prev")
            case "t": manager.triggerControl("theme")
            case "s": manager.triggerControl("shuffle")
            case "r": manager.triggerControl("repeat")
            case "l": manager.triggerControl("favorite")
            case "[", ",": manager.adjustLyricsOffset(by: -0.25)
            case "]", ".": manager.adjustLyricsOffset(by: 0.25)
            case "0": manager.adjustLyricsOffset(by: 0)
            default: super.keyDown(with: event)
            }
        }
    }
}
