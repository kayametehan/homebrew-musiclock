import Foundation
import AppKit

let musicLockVersion = "1.5.0"

enum MediaSource: String {
    case spotify = "Spotify"
    case music = "Apple Music"

    var bundleIdentifier: String {
        switch self {
        case .spotify: return "com.spotify.client"
        case .music: return "com.apple.Music"
        }
    }

    var scriptName: String {
        switch self {
        case .spotify: return "Spotify"
        case .music: return "Music"
        }
    }

    var isRunning: Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier).isEmpty
    }
}

struct TrackInfo {
    let source: MediaSource
    let title: String
    let artist: String
    let album: String
    let playing: Bool
    let position: Double
    let duration: Double
    let artworkURL: String?
    let volume: Int
    let shuffle: Bool
    let repeatMode: String
    /// nil when the source cannot mark favorites (Spotify has no scripting support for it).
    let favorite: Bool?
}

final class BridgeServer {
    static let shared = BridgeServer()

    /// Fields are separated by ASCII unit separator so titles containing "|" cannot break parsing.
    private static let fieldSeparator = "\u{1F}"
    /// AppleScript polling is paused when no client asked for data within this interval.
    private static let idleTimeout: TimeInterval = 15

    private let lock = NSLock()
    private var cachedJSON: Data = #"{"playing":false}"#.data(using: .utf8)!
    private var cachedArtwork: Data = Data()
    private var cachedArtworkKey: String = ""
    private var lastTrackKey: String = ""
    private var fetchingArtKey: String = ""
    private var trackGeneration = 0
    private let startedAt = Date()
    private var lastInfo: TrackInfo?
    private var activeSource: MediaSource?
    private var lastClientRequest: Date = .distantPast
    private var lastRefresh: Date = .distantPast
    private var compiledQueries: [MediaSource: NSAppleScript] = [:]

    private let artworkSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 8
        configuration.timeoutIntervalForResource = 15
        return URLSession(configuration: configuration)
    }()

    func start() {
        DispatchQueue.global(qos: .userInitiated).async {
            self.runHTTPServer(port: 27491)
        }
        let poll = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            guard let self = self, self.hasRecentClient() else { return }
            self.refreshNowPlaying()
        }
        RunLoop.main.add(poll, forMode: .common)
        refreshNowPlaying()

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MenuBarController.shared.install()
        app.run()
    }

    func currentInfo() -> TrackInfo? {
        lock.lock()
        defer { lock.unlock() }
        return lastInfo
    }

    private func hasRecentClient() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return Date().timeIntervalSince(lastClientRequest) < Self.idleTimeout
    }

    /// Records a client request. Returns true when the cached state is stale
    /// (the bridge was idle) and must be refreshed before answering.
    private func noteClientRequest() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        lastClientRequest = Date()
        return Date().timeIntervalSince(lastRefresh) > 1.5
    }

    // MARK: - Commands

    private func targetSource() -> MediaSource? {
        lock.lock()
        let current = activeSource
        lock.unlock()
        if let current = current, current.isRunning { return current }
        if MediaSource.spotify.isRunning { return .spotify }
        if MediaSource.music.isRunning { return .music }
        return nil
    }

    private func commandScript(_ cmd: String, for source: MediaSource) -> String? {
        let app = source.scriptName
        let durationExpression = source == .spotify ? "(duration of current track) / 1000" : "duration of current track"
        let activeGuard = "if player state is playing or player state is paused then"

        switch cmd {
        case "playpause":
            return #"tell application "\#(app)" to playpause"#
        case "next":
            return #"tell application "\#(app)" to next track"#
        case "prev":
            return #"tell application "\#(app)" to previous track"#
        case "forward":
            return """
            tell application "\(app)"
                \(activeGuard)
                    set d to \(durationExpression)
                    set p to (player position) + 10
                    if p > d - 1 then set p to d - 1
                    set player position to p
                end if
            end tell
            """
        case "rewind":
            return """
            tell application "\(app)"
                \(activeGuard)
                    set p to (player position) - 10
                    if p < 0 then set p to 0
                    set player position to p
                end if
            end tell
            """
        case "volup", "voldown":
            let delta = cmd == "volup" ? 10 : -10
            return """
            tell application "\(app)"
                set v to (sound volume) + (\(delta))
                if v > 100 then set v to 100
                if v < 0 then set v to 0
                set sound volume to v
            end tell
            """
        case "shuffle":
            return source == .spotify
                ? #"tell application "Spotify" to set shuffling to not shuffling"#
                : #"tell application "Music" to set shuffle enabled to not shuffle enabled"#
        case "repeat":
            return source == .spotify
                ? #"tell application "Spotify" to set repeating to not repeating"#
                : """
                tell application "Music"
                    set r to song repeat
                    if r is off then
                        set song repeat to all
                    else if r is all then
                        set song repeat to one
                    else
                        set song repeat to off
                    end if
                end tell
                """
        case "favorite":
            guard source == .music else { return nil }
            return """
            tell application "Music"
                if player state is playing or player state is paused then
                    set favorited of current track to not (favorited of current track)
                end if
            end tell
            """
        default:
            return nil
        }
    }

    func executeCommand(_ cmd: String) {
        DispatchQueue.main.async {
            guard let source = self.targetSource(),
                  let script = self.commandScript(cmd, for: source) else { return }
            _ = self.runAS(script)
            self.scheduleRefresh()
        }
    }

    private func setVolume(_ volume: Int) {
        let clamped = max(0, min(100, volume))
        DispatchQueue.main.async {
            guard let source = self.targetSource() else { return }
            _ = self.runAS(#"tell application "\#(source.scriptName)" to set sound volume to \#(clamped)"#)
            self.scheduleRefresh()
        }
    }

    private func seekTo(seconds: Double) {
        let target = String(format: "%.2f", locale: Locale(identifier: "en_US_POSIX"), max(0, seconds))
        DispatchQueue.main.async {
            guard let source = self.targetSource() else { return }
            _ = self.runAS("""
            tell application "\(source.scriptName)"
                if player state is playing or player state is paused then
                    set player position to \(target)
                end if
            end tell
            """)
            self.scheduleRefresh()
        }
    }

    private func scheduleRefresh() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            self.refreshNowPlaying()
        }
    }

    // MARK: - Now playing

    func refreshNowPlaying() {
        let spotify = MediaSource.spotify.isRunning ? query(.spotify) : nil
        let music = MediaSource.music.isRunning ? query(.music) : nil

        lock.lock()
        let previousSource = activeSource
        lock.unlock()

        // Prefer whichever app is actually playing; when both are paused, stick with the
        // previously active source so controls don't jump between apps.
        let chosen: TrackInfo?
        if let spotify = spotify, spotify.playing {
            chosen = spotify
        } else if let music = music, music.playing {
            chosen = music
        } else if previousSource == .music, let music = music {
            chosen = music
        } else {
            chosen = spotify ?? music
        }

        lock.lock()
        lastRefresh = Date()
        activeSource = chosen?.source
        lock.unlock()

        guard let info = chosen else {
            lock.lock()
            cachedJSON = #"{"playing":false}"#.data(using: .utf8)!
            cachedArtwork = Data()
            cachedArtworkKey = ""
            lastTrackKey = ""
            fetchingArtKey = ""
            trackGeneration += 1
            lastInfo = nil
            lock.unlock()
            return
        }
        buildPayload(info, timestamp: Date().timeIntervalSince1970)
    }

    private func querySource(_ source: MediaSource) -> String {
        let sep = "(character id 31)"
        switch source {
        case .spotify:
            return """
            tell application "Spotify"
                if player state is playing or player state is paused then
                    set t to current track
                    set shuf to false
                    set rep to false
                    set vol to -1
                    set fav to "na"
                    try
                        set shuf to shuffling
                    end try
                    try
                        set rep to repeating
                    end try
                    try
                        set vol to sound volume
                    end try
                    return (name of t) & \(sep) & (artist of t) & \(sep) & (album of t) & \(sep) & (player state is playing) & \(sep) & (player position) & \(sep) & ((duration of t) / 1000) & \(sep) & (artwork url of t) & \(sep) & vol & \(sep) & shuf & \(sep) & rep & \(sep) & fav
                end if
            end tell
            return ""
            """
        case .music:
            return """
            tell application "Music"
                if player state is playing or player state is paused then
                    set t to current track
                    set shuf to false
                    set rep to "off"
                    set vol to -1
                    set fav to "na"
                    try
                        set shuf to shuffle enabled
                    end try
                    try
                        set fav to (favorited of t) as string
                    end try
                    try
                        set rep to (song repeat as string)
                    end try
                    try
                        set vol to sound volume
                    end try
                    return (name of t) & \(sep) & (artist of t) & \(sep) & (album of t) & \(sep) & (player state is playing) & \(sep) & (player position) & \(sep) & (duration of t) & \(sep) & "" & \(sep) & vol & \(sep) & shuf & \(sep) & rep & \(sep) & fav
                end if
            end tell
            return ""
            """
        }
    }

    private func query(_ source: MediaSource) -> TrackInfo? {
        let script: NSAppleScript
        if let compiled = compiledQueries[source] {
            script = compiled
        } else {
            guard let created = NSAppleScript(source: querySource(source)) else { return nil }
            var compileError: NSDictionary?
            guard created.compileAndReturnError(&compileError) else { return nil }
            compiledQueries[source] = created
            script = created
        }

        var err: NSDictionary?
        let result = script.executeAndReturnError(&err)
        guard err == nil, let out = result.stringValue, !out.isEmpty else { return nil }
        let p = out.components(separatedBy: Self.fieldSeparator)
        guard p.count == 11 else { return nil }

        func number(_ value: String) -> Double? {
            Double(value.replacingOccurrences(of: ",", with: "."))
        }

        let repeatMode: String
        if source == .spotify {
            repeatMode = p[9] == "true" ? "all" : "off"
        } else {
            repeatMode = ["off", "one", "all"].contains(p[9]) ? p[9] : "off"
        }

        return TrackInfo(
            source: source,
            title: p[0],
            artist: p[1],
            album: p[2],
            playing: p[3] == "true",
            position: number(p[4]) ?? 0,
            duration: number(p[5]) ?? 1,
            artworkURL: p[6].isEmpty ? nil : p[6],
            volume: Int(number(p[7]) ?? -1),
            shuffle: p[8] == "true",
            repeatMode: repeatMode,
            favorite: p[10] == "na" ? nil : (p[10] == "true")
        )
    }

    private func storeJSON(_ info: TrackInfo, timestamp: Double, key: String, readyKey: String) {
        let dict: [String: Any] = [
            "playing": info.playing,
            "title": info.title,
            "artist": info.artist,
            "album": info.album,
            "position": info.position,
            "duration": max(info.duration, 1),
            "timestamp": timestamp,
            "artKey": key,
            "artReadyKey": readyKey,
            "source": info.source.rawValue,
            "volume": info.volume,
            "shuffle": info.shuffle,
            "repeat": info.repeatMode,
            "canFavorite": info.favorite != nil,
            "favorite": info.favorite ?? false
        ]
        if let json = try? JSONSerialization.data(withJSONObject: dict) {
            cachedJSON = json
        }
    }

    private func saveArtworkData(_ data: Data, forKey key: String, generation: Int) {
        lock.lock()
        defer { lock.unlock() }
        guard lastTrackKey == key, trackGeneration == generation else { return }
        cachedArtwork = data
        cachedArtworkKey = key
        fetchingArtKey = ""
        if let info = lastInfo {
            storeJSON(info, timestamp: Date().timeIntervalSince1970, key: key, readyKey: key)
        }
    }

    private func clearArtworkFetch(for key: String, generation: Int) {
        lock.lock()
        if lastTrackKey == key, trackGeneration == generation {
            fetchingArtKey = ""
        }
        lock.unlock()
    }

    private func normalizedMetadata(_ value: String) -> String {
        value
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    private func normalizedReleaseName(_ value: String) -> String {
        let normalized = normalizedMetadata(value)
        let originalSuffix = " original"
        return normalized.hasSuffix(originalSuffix)
            ? String(normalized.dropLast(originalSuffix.count))
            : normalized
    }

    private func metadataFieldMatches(_ candidate: String, expected: String) -> Bool {
        guard !candidate.isEmpty, !expected.isEmpty else { return false }
        return candidate == expected
            || candidate.hasPrefix(expected + " ")
            || candidate.hasSuffix(" " + expected)
            || candidate.contains(" \(expected) ")
    }

    private func fetchFallbackArtwork(title: String, artist: String, album: String, key: String, generation: Int) {
        let query = "\(artist) \(title) \(album)".trimmingCharacters(in: .whitespaces)
        var comp = URLComponents(string: "https://itunes.apple.com/search")!
        comp.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "entity", value: "song"),
            URLQueryItem(name: "limit", value: "10")
        ]
        guard let url = comp.url else {
            clearArtworkFetch(for: key, generation: generation)
            return
        }

        artworkSession.dataTask(with: url) { [weak self] data, response, _ in
            guard let self = self else { return }
            guard let data = data,
                  let response = response as? HTTPURLResponse,
                  (200..<300).contains(response.statusCode),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = json["results"] as? [[String: Any]] else {
                self.clearArtworkFetch(for: key, generation: generation)
                return
            }

            let expectedTitle = self.normalizedReleaseName(title)
            let expectedArtist = self.normalizedMetadata(artist)
            let expectedAlbum = self.normalizedReleaseName(album)
            guard !expectedTitle.isEmpty, !expectedArtist.isEmpty else {
                self.clearArtworkFetch(for: key, generation: generation)
                return
            }
            let candidates = results.compactMap { result -> (score: Int, artworkURL: String)? in
                guard let trackName = result["trackName"] as? String,
                      self.normalizedReleaseName(trackName) == expectedTitle,
                      let artistName = result["artistName"] as? String,
                      let artworkURL = result["artworkUrl100"] as? String else { return nil }
                let normalizedArtist = self.normalizedMetadata(artistName)
                guard self.metadataFieldMatches(normalizedArtist, expected: expectedArtist) else { return nil }

                let normalizedAlbum = self.normalizedReleaseName(result["collectionName"] as? String ?? "")
                if !expectedAlbum.isEmpty,
                   !self.metadataFieldMatches(normalizedAlbum, expected: expectedAlbum) {
                    return nil
                }
                let albumScore = normalizedAlbum == expectedAlbum ? 10 : 5
                let artistScore = normalizedArtist == expectedArtist ? 5 : 2
                return (albumScore + artistScore, artworkURL)
            }
            guard let bestMatch = candidates.max(by: { $0.score < $1.score }) else {
                self.clearArtworkFetch(for: key, generation: generation)
                return
            }

            let artStr = bestMatch.artworkURL.replacingOccurrences(of: "100x100bb", with: "600x600bb")
            guard let imgURL = URL(string: artStr) else {
                self.clearArtworkFetch(for: key, generation: generation)
                return
            }

            self.artworkSession.dataTask(with: imgURL) { [weak self] imgData, response, _ in
                guard let self = self else { return }
                if let imgData = imgData,
                   let response = response as? HTTPURLResponse,
                   (200..<300).contains(response.statusCode),
                   !imgData.isEmpty {
                    self.saveArtworkData(imgData, forKey: key, generation: generation)
                } else {
                    self.clearArtworkFetch(for: key, generation: generation)
                }
            }.resume()
        }.resume()
    }

    private func buildPayload(_ info: TrackInfo, timestamp: Double) {
        let key = "\(info.title)||\(info.artist)||\(info.album)||\(info.artworkURL ?? "")"
        lock.lock()
        lastInfo = info
        if key != lastTrackKey && !info.title.isEmpty {
            trackGeneration += 1
            lastTrackKey = key
            cachedArtwork = Data()
            cachedArtworkKey = ""
            fetchingArtKey = ""
        }
        let generation = trackGeneration

        let needFetch = !info.title.isEmpty && (cachedArtworkKey != key) && (fetchingArtKey != key)
        if needFetch {
            fetchingArtKey = key
        }
        let readyKey = (cachedArtworkKey == key && !cachedArtwork.isEmpty) ? key : ""
        storeJSON(info, timestamp: timestamp, key: key, readyKey: readyKey)
        lock.unlock()

        guard needFetch else { return }
        let title = info.title, artist = info.artist, album = info.album

        if info.source == .music {
            DispatchQueue.main.async {
                let artScript = """
                tell application "Music"
                    if (count of artworks of current track) > 0 then
                        return raw data of artwork 1 of current track
                    end if
                end tell
                """
                var fetchedData: Data? = nil
                if let asObj = NSAppleScript(source: artScript) {
                    var err: NSDictionary?
                    let desc = asObj.executeAndReturnError(&err)
                    if err == nil && !desc.data.isEmpty {
                        fetchedData = desc.data
                    }
                }
                if let d = fetchedData, !d.isEmpty {
                    if let currentTrack = self.query(.music),
                       currentTrack.title == title,
                       currentTrack.artist == artist,
                       currentTrack.album == album {
                        self.saveArtworkData(d, forKey: key, generation: generation)
                    } else {
                        self.clearArtworkFetch(for: key, generation: generation)
                    }
                } else {
                    self.fetchFallbackArtwork(title: title, artist: artist, album: album, key: key, generation: generation)
                }
            }
        } else if let uStr = info.artworkURL, let u = URL(string: uStr) {
            var req = URLRequest(url: u)
            req.cachePolicy = .reloadIgnoringLocalCacheData
            artworkSession.dataTask(with: req) { [weak self] d, response, _ in
                guard let self = self else { return }
                if let d = d,
                   let response = response as? HTTPURLResponse,
                   (200..<300).contains(response.statusCode),
                   !d.isEmpty {
                    self.saveArtworkData(d, forKey: key, generation: generation)
                } else {
                    self.fetchFallbackArtwork(title: title, artist: artist, album: album, key: key, generation: generation)
                }
            }.resume()
        } else {
            fetchFallbackArtwork(title: title, artist: artist, album: album, key: key, generation: generation)
        }
    }

    private func runAS(_ src: String) -> String? {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: src) else { return nil }
        let res = s.executeAndReturnError(&err)
        return err == nil ? res.stringValue : nil
    }

    // MARK: - HTTP

    private func readRequest(from client: Int32) -> String? {
        let terminator = Data([13, 10, 13, 10])
        var request = Data()

        while request.count < 8192 {
            var buffer = [UInt8](repeating: 0, count: 1024)
            let bytesRead = buffer.withUnsafeMutableBytes { rawBuffer in
                read(client, rawBuffer.baseAddress, rawBuffer.count)
            }
            if bytesRead < 0 && errno == EINTR {
                continue
            }
            guard bytesRead > 0 else { return nil }
            request.append(contentsOf: buffer.prefix(bytesRead))
            if request.range(of: terminator) != nil {
                return String(data: request, encoding: .utf8)
            }
        }
        return nil
    }

    private func writeAll(_ data: Data, to socket: Int32) -> Bool {
        var offset = 0
        return data.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return data.isEmpty }
            while offset < rawBuffer.count {
                let bytesSent = send(socket, baseAddress.advanced(by: offset), rawBuffer.count - offset, 0)
                if bytesSent < 0 && errno == EINTR {
                    continue
                }
                guard bytesSent > 0 else { return false }
                offset += bytesSent
            }
            return true
        }
    }

    private func respond(
        to socket: Int32,
        status: String,
        contentType: String,
        body: Data,
        additionalHeaders: String = ""
    ) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\n\(additionalHeaders)Connection: close\r\n\r\n"
        guard writeAll(Data(header.utf8), to: socket) else { return }
        _ = writeAll(body, to: socket)
    }

    private func respondOK(_ socket: Int32) {
        respond(to: socket, status: "200 OK", contentType: "application/json", body: Data(#"{"ok":true}"#.utf8))
    }

    private func handle(path: String, client: Int32) {
        if path.hasPrefix("/seek/") {
            let value = String(path.dropFirst("/seek/".count))
            if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                seekTo(seconds: seconds)
                respondOK(client)
            } else {
                respond(to: client, status: "400 Bad Request", contentType: "application/json", body: Data())
            }
        } else if path.hasPrefix("/volume/") {
            let value = String(path.dropFirst("/volume/".count))
            if let volume = Int(value), (0...100).contains(volume) {
                setVolume(volume)
                respondOK(client)
            } else {
                respond(to: client, status: "400 Bad Request", contentType: "application/json", body: Data())
            }
        } else if path == "/health" {
            lock.lock()
            let hasTrack = lastInfo != nil
            let source = activeSource?.rawValue ?? ""
            lock.unlock()
            let uptime = max(0, Int(Date().timeIntervalSince(startedAt)))
            let health: [String: Any] = [
                "ok": true,
                "trackLoaded": hasTrack,
                "uptimeSeconds": uptime,
                "source": source,
                "version": musicLockVersion
            ]
            let body = (try? JSONSerialization.data(withJSONObject: health)) ?? Data(#"{"ok":true}"#.utf8)
            respond(to: client, status: "200 OK", contentType: "application/json", body: body)
        } else if path.hasPrefix("/control/") {
            let command = String(path.dropFirst("/control/".count))
            let allowedCommands = ["playpause", "next", "prev", "forward", "rewind", "volup", "voldown", "shuffle", "repeat", "favorite"]
            if allowedCommands.contains(command) {
                _ = noteClientRequest()
                executeCommand(command)
                respondOK(client)
            } else {
                respond(to: client, status: "404 Not Found", contentType: "application/json", body: Data())
            }
        } else if path == "/artwork" {
            lock.lock()
            let body = cachedArtwork
            let artId = cachedArtworkKey
            lock.unlock()
            let encodedKey = artId.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? ""
            respond(
                to: client,
                status: "200 OK",
                contentType: "image/jpeg",
                body: body,
                additionalHeaders: "X-Art-Key: \(encodedKey)\r\n"
            )
        } else if path == "/nowplaying" {
            if noteClientRequest() {
                // The bridge was idle; refresh synchronously so the first answer is not stale.
                DispatchQueue.main.sync { self.refreshNowPlaying() }
            }
            lock.lock()
            let body = cachedJSON
            lock.unlock()
            respond(to: client, status: "200 OK", contentType: "application/json", body: body)
        } else {
            respond(to: client, status: "404 Not Found", contentType: "application/json", body: Data())
        }
    }

    private func runHTTPServer(port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("MusicLock bridge could not create socket: %@", String(cString: strerror(errno)))
            exit(1)
        }
        defer { close(fd) }

        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            // Exit so launchd (KeepAlive) restarts us and retries the bind instead of
            // leaving a running agent that never serves requests.
            NSLog("MusicLock bridge could not bind port %d: %@", Int(port), String(cString: strerror(errno)))
            sleep(2)
            exit(1)
        }
        guard listen(fd, 16) == 0 else {
            NSLog("MusicLock bridge could not listen on port %d: %@", Int(port), String(cString: strerror(errno)))
            sleep(2)
            exit(1)
        }

        while true {
            let client = accept(fd, nil, nil)
            guard client >= 0 else {
                if errno == EINTR { continue }
                NSLog("MusicLock bridge accept failed: %@", String(cString: strerror(errno)))
                usleep(100_000)
                continue
            }

            var noSignal: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            guard let request = readRequest(from: client) else {
                close(client)
                continue
            }
            let requestLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(whereSeparator: \.isWhitespace)
            if parts.count != 3 {
                respond(to: client, status: "400 Bad Request", contentType: "application/json", body: Data())
            } else if parts[0] != "GET" {
                respond(to: client, status: "405 Method Not Allowed", contentType: "application/json", body: Data())
            } else {
                let target = String(parts[1])
                let path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
                handle(path: path, client: client)
            }
            close(client)
        }
    }
}

// MARK: - Menu bar

final class MenuBarController: NSObject, NSMenuDelegate {
    static let shared = MenuBarController()

    private static let showIconKey = "ShowMenuBarIcon"
    private let defaults = UserDefaults(suiteName: "com.mete.musiclockagent") ?? .standard
    private var statusItem: NSStatusItem?

    func install() {
        guard statusItem == nil,
              (defaults.object(forKey: Self.showIconKey) as? Bool) ?? true else { return }
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        let image = NSImage(systemSymbolName: "music.note", accessibilityDescription: "MusicLock")
        image?.isTemplate = true
        item.button?.image = image
        item.button?.toolTip = "MusicLock"
        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        statusItem = item
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        BridgeServer.shared.refreshNowPlaying()
        let info = BridgeServer.shared.currentInfo()
        menu.removeAllItems()

        if let info = info {
            let titleItem = NSMenuItem(title: info.title, action: nil, keyEquivalent: "")
            titleItem.attributedTitle = NSAttributedString(
                string: info.title,
                attributes: [.font: NSFont.boldSystemFont(ofSize: NSFont.systemFontSize)]
            )
            titleItem.isEnabled = false
            menu.addItem(titleItem)
            let detail = info.album.isEmpty ? info.artist : "\(info.artist) — \(info.album)"
            menu.addItem(disabled(detail))
            menu.addItem(disabled("\(info.source.rawValue) · \(info.playing ? "Çalıyor" : "Duraklatıldı")"))
            menu.addItem(.separator())
            menu.addItem(action(info.playing ? "Duraklat" : "Oynat", #selector(playPause)))
            menu.addItem(action("Sonraki Parça", #selector(nextTrack)))
            menu.addItem(action("Önceki Parça", #selector(previousTrack)))
            if let favorite = info.favorite {
                menu.addItem(action(favorite ? "Favorilerden Çıkar" : "Favorilere Ekle", #selector(toggleFavorite)))
            }
        } else {
            menu.addItem(disabled("Çalan parça yok"))
        }

        menu.addItem(.separator())
        menu.addItem(action("Ekran Koruyucuyu Başlat", #selector(startScreenSaver)))
        menu.addItem(action("Ekran Koruyucu Ayarları…", #selector(openScreenSaverSettings)))
        menu.addItem(.separator())
        menu.addItem(action("Söz ve Kapak Önbelleğini Temizle", #selector(clearCaches)))
        menu.addItem(action("Köprüyü Yeniden Başlat", #selector(restartBridge)))
        menu.addItem(action("Menü Çubuğu Simgesini Gizle", #selector(hideIcon)))
        menu.addItem(.separator())
        menu.addItem(disabled("MusicLock \(musicLockVersion)"))
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    private func action(_ title: String, _ selector: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func playPause() { BridgeServer.shared.executeCommand("playpause") }
    @objc private func nextTrack() { BridgeServer.shared.executeCommand("next") }
    @objc private func previousTrack() { BridgeServer.shared.executeCommand("prev") }
    @objc private func toggleFavorite() { BridgeServer.shared.executeCommand("favorite") }

    @objc private func startScreenSaver() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Library/CoreServices/ScreenSaverEngine.app"))
    }

    @objc private func openScreenSaverSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.ScreenSaver-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func clearCaches() {
        let fileManager = FileManager.default
        let library = fileManager.homeDirectoryForCurrentUser.appendingPathComponent("Library", isDirectory: true)
        let container = library.appendingPathComponent(
            "Containers/com.apple.ScreenSaver.Engine.legacyScreenSaver/Data/Library",
            isDirectory: true
        )
        // Only the cache folders: ~/Library/Application Support/MusicLock also holds this agent.
        let targets = [
            container.appendingPathComponent("Application Support/MusicLock/Lyrics"),
            container.appendingPathComponent("Caches/MusicLock/Artwork"),
            library.appendingPathComponent("Application Support/MusicLock/Lyrics"),
            library.appendingPathComponent("Caches/MusicLock/Artwork")
        ]
        var removed = 0
        var failed: [String] = []
        for target in targets where fileManager.fileExists(atPath: target.path) {
            do {
                try fileManager.removeItem(at: target)
                removed += 1
            } catch {
                failed.append(target.path)
            }
        }
        showAlert(
            title: failed.isEmpty ? "Önbellek temizlendi" : "Önbelleğin bir kısmı silinemedi",
            message: failed.isEmpty
                ? (removed == 0 ? "Silinecek önbellek yoktu." : "Sözler ve kapaklar bir sonraki çalışta yeniden indirilecek.")
                : "macOS diğer uygulama verilerine erişime izin vermedi:\n" + failed.joined(separator: "\n")
        )
    }

    @objc private func restartBridge() {
        // launchd (KeepAlive) starts the agent again right away.
        exit(0)
    }

    @objc private func hideIcon() {
        defaults.set(false, forKey: Self.showIconKey)
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        showAlert(
            title: "Menü çubuğu simgesi gizlendi",
            message: "Geri getirmek için Terminal'de çalıştırın:\n\ndefaults write com.mete.musiclockagent ShowMenuBarIcon -bool true && launchctl kickstart -k gui/$(id -u)/com.mete.musiclockagent"
        )
    }

    private func showAlert(title: String, message: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        alert.runModal()
    }
}

BridgeServer.shared.start()
