import Foundation
import AppKit

final class BridgeServer {
    static let shared = BridgeServer()

    private let lock = NSLock()
    private var cachedJSON: Data = #"{"playing":false}"#.data(using: .utf8)!
    private var cachedArtwork: Data = Data()
    private var cachedArtworkKey: String = ""
    private var lastTrackKey: String = ""
    private var fetchingArtKey: String = ""
    private var trackGeneration = 0
    private let startedAt = Date()
    private var lastMeta: (title: String, artist: String, album: String, playing: Bool, pos: Double, dur: Double, ts: Double, isAppleMusic: Bool)?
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
        Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            self?.refreshNowPlaying()
        }
        refreshNowPlaying()

        RunLoop.main.run()
    }

    private func seekTo(seconds: Double) {
        let target = String(format: "%.2f", max(0, seconds))
        DispatchQueue.main.async {
            _ = self.runAS("""
            if application "Spotify" is running then
                tell application "Spotify"
                    if player state is playing or player state is paused then
                        set player position to \(target)
                    end if
                end tell
            end if
            if application "Music" is running then
                tell application "Music"
                    if player state is playing or player state is paused then
                        set player position to \(target)
                    end if
                end tell
            end if
            """)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                self.refreshNowPlaying()
            }
        }
    }

    private func executeCommand(_ cmd: String) {
        DispatchQueue.main.async {
            switch cmd {
            case "playpause":
                _ = self.runAS("""
                if application "Spotify" is running then tell application "Spotify" to playpause
                if application "Music" is running then tell application "Music" to playpause
                """)
            case "next":
                _ = self.runAS("""
                if application "Spotify" is running then tell application "Spotify" to next track
                if application "Music" is running then tell application "Music" to next track
                """)
            case "prev":
                _ = self.runAS("""
                if application "Spotify" is running then tell application "Spotify" to previous track
                if application "Music" is running then tell application "Music" to previous track
                """)
            case "forward":
                _ = self.runAS("""
                if application "Spotify" is running then
                    tell application "Spotify"
                        if player state is playing or player state is paused then
                            set d to (duration of current track) / 1000
                            set p to (player position) + 10
                            if p > d - 1 then set p to d - 1
                            set player position to p
                        end if
                    end tell
                end if
                if application "Music" is running then
                    tell application "Music"
                        if player state is playing or player state is paused then
                            set d to duration of current track
                            set p to (player position) + 10
                            if p > d - 1 then set p to d - 1
                            set player position to p
                        end if
                    end tell
                end if
                """)
            case "rewind":
                _ = self.runAS("""
                if application "Spotify" is running then
                    tell application "Spotify"
                        if player state is playing or player state is paused then
                            set p to (player position) - 10
                            if p < 0 then set p to 0
                            set player position to p
                        end if
                    end tell
                end if
                if application "Music" is running then
                    tell application "Music"
                        if player state is playing or player state is paused then
                            set p to (player position) - 10
                            if p < 0 then set p to 0
                            set player position to p
                        end if
                    end tell
                end if
                """)
            default:
                break
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) {
                self.refreshNowPlaying()
            }
        }
    }

    private func refreshNowPlaying() {
        if let sp = querySpotify() {
            let ts = Date().timeIntervalSince1970
            buildPayload(title: sp.title, artist: sp.artist, album: sp.album, playing: sp.playing, pos: sp.pos, dur: sp.dur, timestamp: ts, artURL: sp.artURL, isAppleMusic: false)
            return
        }
        if let am = queryAppleMusic() {
            let ts = Date().timeIntervalSince1970
            buildPayload(title: am.title, artist: am.artist, album: am.album, playing: am.playing, pos: am.pos, dur: am.dur, timestamp: ts, artURL: nil, isAppleMusic: true)
            return
        }
        lock.lock()
        cachedJSON = #"{"playing":false}"#.data(using: .utf8)!
        cachedArtwork = Data()
        cachedArtworkKey = ""
        lastTrackKey = ""
        fetchingArtKey = ""
        trackGeneration += 1
        lastMeta = nil
        lock.unlock()
    }

    private func storeJSON(title: String, artist: String, album: String, playing: Bool, pos: Double, dur: Double, timestamp: Double, key: String, readyKey: String) {
        let dict: [String: Any] = [
            "playing": playing,
            "title": title,
            "artist": artist,
            "album": album,
            "position": pos,
            "duration": max(dur, 1),
            "timestamp": timestamp,
            "artKey": key,
            "artReadyKey": readyKey,
            "source": lastMeta?.isAppleMusic == true ? "Apple Music" : "Spotify"
        ]
        if let json = try? JSONSerialization.data(withJSONObject: dict) {
            cachedJSON = json
        }
    }

    private func saveArtworkData(_ data: Data, forKey key: String, generation: Int) {
        lock.lock()
        guard lastTrackKey == key, trackGeneration == generation else {
            lock.unlock()
            return
        }
        cachedArtwork = data
        cachedArtworkKey = key
        fetchingArtKey = ""
        if let meta = lastMeta {
            storeJSON(
                title: meta.title,
                artist: meta.artist,
                album: meta.album,
                playing: meta.playing,
                pos: meta.pos,
                dur: meta.dur,
                timestamp: Date().timeIntervalSince1970,
                key: key,
                readyKey: key
            )
        }
        lock.unlock()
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

            var artStr = bestMatch.artworkURL
            artStr = artStr.replacingOccurrences(of: "100x100bb", with: "600x600bb")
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

    private func buildPayload(title: String, artist: String, album: String, playing: Bool, pos: Double, dur: Double, timestamp: Double, artURL: String?, isAppleMusic: Bool) {
        let key = "\(title)||\(artist)||\(album)||\(artURL ?? "")"
        lock.lock()
        lastMeta = (title, artist, album, playing, pos, dur, timestamp, isAppleMusic)
        if key != lastTrackKey && !title.isEmpty {
            trackGeneration += 1
            lastTrackKey = key
            cachedArtwork = Data()
            cachedArtworkKey = ""
            fetchingArtKey = ""
        }
        let generation = trackGeneration

        let needFetch = !title.isEmpty && (cachedArtworkKey != key) && (fetchingArtKey != key)
        if needFetch {
            fetchingArtKey = key
        }
        let readyKey = (cachedArtworkKey == key && !cachedArtwork.isEmpty) ? key : ""
        storeJSON(title: title, artist: artist, album: album, playing: playing, pos: pos, dur: dur, timestamp: timestamp, key: key, readyKey: readyKey)
        lock.unlock()

        if needFetch {
            if isAppleMusic {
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
                        if let currentTrack = self.queryAppleMusic(),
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
            } else if let uStr = artURL, !uStr.isEmpty, let u = URL(string: uStr) {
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
    }

    private func querySpotify() -> (title: String, artist: String, album: String, playing: Bool, pos: Double, dur: Double, artURL: String)? {
        let s = """
        if application "Spotify" is running then
            tell application "Spotify"
                if player state is playing or player state is paused then
                    return (name of current track) & "|||" & (artist of current track) & "|||" & (album of current track) & "|||" & (player state is playing) & "|||" & (player position) & "|||" & ((duration of current track) / 1000) & "|||" & (artwork url of current track)
                end if
            end tell
        end if
        return ""
        """
        guard let out = runAS(s), !out.isEmpty else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 7 else { return nil }
        return (p[0], p[1], p[2], p[3] == "true", Double(p[4].replacingOccurrences(of: ",", with: ".")) ?? 0, Double(p[5].replacingOccurrences(of: ",", with: ".")) ?? 1, p[6])
    }

    private func queryAppleMusic() -> (title: String, artist: String, album: String, playing: Bool, pos: Double, dur: Double)? {
        let s = """
        if application "Music" is running then
            tell application "Music"
                if player state is playing or player state is paused then
                    return (name of current track) & "|||" & (artist of current track) & "|||" & (album of current track) & "|||" & (player state is playing) & "|||" & (player position) & "|||" & (duration of current track)
                end if
            end tell
        end if
        return ""
        """
        guard let out = runAS(s), !out.isEmpty else { return nil }
        let p = out.components(separatedBy: "|||")
        guard p.count == 6 else { return nil }
        return (p[0], p[1], p[2], p[3] == "true", Double(p[4].replacingOccurrences(of: ",", with: ".")) ?? 0, Double(p[5].replacingOccurrences(of: ",", with: ".")) ?? 1)
    }

    private func runAS(_ src: String) -> String? {
        var err: NSDictionary?
        guard let s = NSAppleScript(source: src) else { return nil }
        let res = s.executeAndReturnError(&err)
        return err == nil ? res.stringValue : nil
    }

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

    private func runHTTPServer(port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            NSLog("MusicLock bridge could not create socket: %@", String(cString: strerror(errno)))
            return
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
            NSLog("MusicLock bridge could not bind port %d: %@", Int(port), String(cString: strerror(errno)))
            return
        }
        guard listen(fd, 16) == 0 else {
            NSLog("MusicLock bridge could not listen on port %d: %@", Int(port), String(cString: strerror(errno)))
            return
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

            guard let request = readRequest(from: client) else {
                close(client)
                continue
            }
            let requestLine = request.components(separatedBy: "\r\n").first ?? ""
            let parts = requestLine.split(whereSeparator: \.isWhitespace)
            guard parts.count == 3 else {
                respond(to: client, status: "400 Bad Request", contentType: "application/json", body: Data())
                close(client)
                continue
            }
            guard parts[0] == "GET" else {
                respond(to: client, status: "405 Method Not Allowed", contentType: "application/json", body: Data())
                close(client)
                continue
            }

            let target = String(parts[1])
            let path = String(target.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            if path.hasPrefix("/seek/") {
                let value = String(path.dropFirst("/seek/".count))
                if let seconds = Double(value), seconds.isFinite, seconds >= 0 {
                    seekTo(seconds: seconds)
                    respond(
                        to: client,
                        status: "200 OK",
                        contentType: "application/json",
                        body: Data(#"{"ok":true}"#.utf8)
                    )
                } else {
                    respond(to: client, status: "400 Bad Request", contentType: "application/json", body: Data())
                }
            } else if path == "/health" {
                lock.lock()
                let hasTrack = lastMeta != nil
                let source = lastMeta?.isAppleMusic == true ? "Apple Music" : "Spotify"
                lock.unlock()
                let uptime = max(0, Int(Date().timeIntervalSince(self.startedAt)))
                let health: [String: Any] = [
                    "ok": true,
                    "trackLoaded": hasTrack,
                    "uptimeSeconds": uptime,
                    "source": source,
                    "version": "1.3.0"
                ]
                let body = (try? JSONSerialization.data(withJSONObject: health)) ?? Data(#"{"ok":true}"#.utf8)
                respond(to: client, status: "200 OK", contentType: "application/json", body: body)
            } else if path.hasPrefix("/control/") {
                let command = String(path.dropFirst("/control/".count))
                let allowedCommands = ["playpause", "next", "prev", "forward", "rewind"]
                if allowedCommands.contains(command) {
                    executeCommand(command)
                    respond(
                        to: client,
                        status: "200 OK",
                        contentType: "application/json",
                        body: Data(#"{"ok":true}"#.utf8)
                    )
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
                lock.lock()
                let body = cachedJSON
                lock.unlock()
                respond(to: client, status: "200 OK", contentType: "application/json", body: body)
            } else {
                respond(to: client, status: "404 Not Found", contentType: "application/json", body: Data())
            }
            close(client)
        }
    }
}

BridgeServer.shared.start()
