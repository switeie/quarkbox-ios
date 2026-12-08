import Foundation
import Network

/// Built-in zero-privilege localhost multi-connection HTTP Range streaming accelerator (macOS / iOS shared).
/// Converts throttled single-connection cloud direct links into parallel 2MB bounded-Range prefetch streams.
public final class LocalStreamProxy {
    public static let shared = LocalStreamProxy()

    private let chunkSize: Int64 = 2 * 1024 * 1024 // 2 MB bounded Range chunks
    private let maxConcurrency = 6
    private let prefetchAhead: Int64 = 6           // 12 MB lookahead
    private let maxCachedChunks = 12               // ~24 MB RAM cap

    private final class StreamEntry {
        let token: String
        let remoteUrl: URL
        let cookie: String
        let userAgent: String
        let referer: String
        let origin: String
        var contentType: String
        var totalSize: Int64
        var lastReadChunk: Int64 = -1
        var cancelled = false
        var chunks: [Int64: Data] = [:]
        var inFlight: [Int64: Task<Data?, Never>] = [:]
        var lru: [Int64] = []
        let lock = NSLock()

        init(token: String, remoteUrl: URL, cookie: String, userAgent: String, referer: String, origin: String, contentType: String, totalSize: Int64) {
            self.token = token
            self.remoteUrl = remoteUrl
            self.cookie = cookie
            self.userAgent = userAgent
            self.referer = referer
            self.origin = origin
            self.contentType = contentType
            self.totalSize = totalSize
        }
    }

    private let queue = DispatchQueue(label: "com.quarkbox.streamproxy", qos: .userInitiated, attributes: .concurrent)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var entries: [String: StreamEntry] = [:]
    private let urlSession: URLSession

    private var bytesWindow: Int64 = 0
    private var windowStartMs: Int64 = JsonHelper.nowMs()
    private var lastSpeedBps: Double = 0

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpMaximumConnectionsPerHost = 12
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.urlCache = nil
        self.urlSession = URLSession(configuration: cfg)
    }

    public var currentSpeedBytesPerSec: Double {
        stateLock.lock()
        defer { stateLock.unlock() }
        if JsonHelper.nowMs() - windowStartMs > 5000 { return 0 }
        return lastSpeedBps
    }

    private func recordBytes(_ count: Int) {
        guard count > 0 else { return }
        stateLock.lock()
        bytesWindow += Int64(count)
        let now = JsonHelper.nowMs()
        let elapsed = now - windowStartMs
        if elapsed >= 1200 {
            lastSpeedBps = Double(bytesWindow) * 1000.0 / Double(max(100, elapsed))
            bytesWindow = 0
            windowStartMs = now
        } else if elapsed >= 300 {
            lastSpeedBps = Double(bytesWindow) * 1000.0 / Double(elapsed)
        }
        stateLock.unlock()
    }

    public func ensureStarted() -> UInt16 {
        stateLock.lock()
        if port > 0 && listener != nil {
            let p = port
            stateLock.unlock()
            return p
        }
        stateLock.unlock()

        let params = NWParameters.tcp
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        guard let newListener = try? NWListener(using: params) else { return 0 }

        let readySem = DispatchSemaphore(value: 0)
        var boundPort: UInt16 = 0

        newListener.stateUpdateHandler = { state in
            if case .ready = state, let p = newListener.port?.rawValue {
                boundPort = p
                readySem.signal()
            } else if case .failed = state {
                readySem.signal()
            }
        }
        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }
        newListener.start(queue: queue)
        _ = readySem.wait(timeout: .now() + 2.0)

        stateLock.lock()
        if boundPort > 0 {
            self.listener = newListener
            self.port = boundPort
        }
        let finalPort = self.port
        stateLock.unlock()
        return finalPort
    }

    public func registerStream(
        remoteUrl: String,
        cookie: String,
        userAgent: String,
        referer: String,
        origin: String,
        knownSize: Int64 = 0,
        ext: String = "mkv"
    ) -> String? {
        guard let url = URL(string: remoteUrl) else { return nil }
        let p = ensureStarted()
        guard p > 0 else { return nil }

        stateLock.lock()
        for (_, old) in entries {
            old.lock.lock()
            old.cancelled = true
            for (_, t) in old.inFlight { t.cancel() }
            old.inFlight.removeAll()
            old.chunks.removeAll()
            old.lru.removeAll()
            old.lock.unlock()
        }
        entries.removeAll()

        let cleanExt = ext.trimmingCharacters(in: CharacterSet(charactersIn: " .")).lowercased()
        let finalExt = (cleanExt.isEmpty || cleanExt.count > 6) ? "mkv" : cleanExt
        let token = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(14))
        let entry = StreamEntry(
            token: token,
            remoteUrl: url,
            cookie: cookie,
            userAgent: userAgent.isEmpty ? QuarkClient.pcClientUA : userAgent,
            referer: referer.isEmpty ? "https://pan.quark.cn/" : referer,
            origin: origin,
            contentType: Self.guessContentType(finalExt),
            totalSize: knownSize > 0 ? knownSize : -1
        )
        entries[token] = entry
        stateLock.unlock()

        return "http://127.0.0.1:\(p)/s/\(token).\(finalExt)"
    }

    private static func guessContentType(_ ext: String) -> String {
        switch ext {
        case "mp4", "m4v": return "video/mp4"
        case "mkv": return "video/x-matroska"
        case "webm": return "video/webm"
        case "ts", "m2ts": return "video/mp2t"
        case "mov": return "video/quicktime"
        default: return "application/octet-stream"
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        receiveHeaders(conn: conn, buffer: Data())
    }

    private func receiveHeaders(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, isComplete, error in
            guard let self = self else { conn.cancel(); return }
            if error != nil { conn.cancel(); return }
            var acc = buffer
            if let d = data { acc.append(d) }
            if let str = String(data: acc, encoding: .utf8), let endRange = str.range(of: "\r\n\r\n") {
                let headerBlock = String(str[..<endRange.lowerBound])
                Task.detached(priority: .userInitiated) {
                    await self.serveRequest(conn: conn, headerBlock: headerBlock)
                }
            } else if isComplete || acc.count > 16384 {
                conn.cancel()
            } else {
                self.receiveHeaders(conn: conn, buffer: acc)
            }
        }
    }

    private func sendData(_ conn: NWConnection, _ data: Data) async -> Bool {
        await withCheckedContinuation { cont in
            conn.send(content: data, completion: .contentProcessed { err in
                cont.resume(returning: err == nil)
            })
        }
    }

    private func serveRequest(conn: NWConnection, headerBlock: String) async {
        defer { conn.cancel() }
        let lines = headerBlock.components(separatedBy: "\r\n")
        guard let first = lines.first else { return }
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { return }
        let method = String(parts[0]).uppercased()
        var path = String(parts[1])
        if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
        guard path.hasPrefix("/s/") else {
            _ = await sendData(conn, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }
        let seg = String(path.dropFirst(3))
        let token = seg.split(separator: ".").first.map(String.init) ?? seg

        stateLock.lock()
        let entry = entries[token]
        stateLock.unlock()
        guard let entry = entry else {
            _ = await sendData(conn, Data("HTTP/1.1 404 Expired\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }

        var rangeHeader: String?
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "range" {
                    rangeHeader = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        if entry.totalSize <= 0 {
            let probed = await probeSize(entry: entry)
            if !probed || entry.totalSize <= 0 {
                _ = await sendData(conn, Data("HTTP/1.1 502 Bad Gateway\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
        }

        let total = entry.totalSize
        var rangeStart: Int64 = 0
        var rangeEnd: Int64 = total - 1
        var isRange = false

        if let rh = rangeHeader, rh.lowercased().hasPrefix("bytes=") {
            let spec = rh.dropFirst(6).split(separator: ",").first.map(String.init) ?? ""
            let dashParts = spec.split(separator: "-", omittingEmptySubsequences: false)
            if dashParts.count == 2 {
                let sStr = dashParts[0].trimmingCharacters(in: .whitespaces)
                let eStr = dashParts[1].trimmingCharacters(in: .whitespaces)
                if sStr.isEmpty, let suf = Int64(eStr), suf > 0 {
                    rangeStart = max(0, total - suf)
                    rangeEnd = total - 1
                    isRange = true
                } else if let s = Int64(sStr) {
                    rangeStart = s
                    isRange = true
                    if let e = Int64(eStr) {
                        rangeEnd = min(total - 1, e)
                    } else {
                        rangeEnd = total - 1
                    }
                }
            }
        }

        if rangeStart < 0 || rangeStart >= total || rangeEnd < rangeStart {
            _ = await sendData(conn, Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Range: bytes */\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            return
        }

        let contentLen = rangeEnd - rangeStart + 1
        var resp = isRange
            ? "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes \(rangeStart)-\(rangeEnd)/\(total)\r\n"
            : "HTTP/1.1 200 OK\r\n"
        resp += "Content-Type: \(entry.contentType)\r\nAccept-Ranges: bytes\r\nContent-Length: \(contentLen)\r\nConnection: close\r\n\r\n"
        guard await sendData(conn, Data(resp.utf8)) else { return }
        if method == "HEAD" { return }

        // Fast header probe for byte 0 (instant <1s open) or tiny EOF Cues/moov seek
        let nearEof = rangeStart > total - (2 * 1024 * 1024) && total > 8 * 1024 * 1024
        if rangeStart == 0 {
            entry.lock.lock()
            let has0 = entry.chunks[0] != nil
            entry.lock.unlock()
            if !has0 {
                triggerPrefetch(entry: entry, currentChunk: -1)
                let headEnd = min(rangeEnd, 262143)
                if let fast = await fetchRange(entry: entry, start: 0, end: headEnd), !fast.isEmpty {
                    let take = Int(min(Int64(fast.count), contentLen))
                    guard await sendData(conn, fast.prefix(take)) else { return }
                    if Int64(take) == contentLen { return }
                    rangeStart += Int64(take)
                }
            }
        } else if contentLen <= 512 * 1024 || nearEof {
            let directEnd = min(rangeEnd, rangeStart + (2 * 1024 * 1024) - 1)
            if let direct = await fetchRange(entry: entry, start: rangeStart, end: directEnd), !direct.isEmpty {
                let take = Int(min(Int64(direct.count), contentLen))
                guard await sendData(conn, direct.prefix(take)) else { return }
                if Int64(take) == contentLen { return }
                rangeStart += Int64(take)
            }
        }

        var pos = rangeStart
        while pos <= rangeEnd {
            entry.lock.lock()
            let isCancelled = entry.cancelled
            entry.lastReadChunk = pos / chunkSize
            entry.lock.unlock()
            if isCancelled || Task.isCancelled { break }

            let chunkIdx = pos / chunkSize
            triggerPrefetch(entry: entry, currentChunk: chunkIdx)
            guard let chunkData = await getOrFetchChunk(entry: entry, idx: chunkIdx), !chunkData.isEmpty else { break }

            let offset = Int(pos - chunkIdx * chunkSize)
            if offset >= chunkData.count { break }
            let need = Int(min(Int64(chunkData.count - offset), rangeEnd - pos + 1))
            let slice = chunkData[offset..<(offset + need)]
            guard await sendData(conn, Data(slice)) else { break }
            pos += Int64(need)
        }
    }

    private func buildRequest(entry: StreamEntry, start: Int64, end: Int64) -> URLRequest {
        var req = URLRequest(url: entry.remoteUrl)
        req.httpMethod = "GET"
        req.setValue("bytes=\(start)-\(end)", forHTTPHeaderField: "Range")
        if !entry.userAgent.isEmpty { req.setValue(entry.userAgent, forHTTPHeaderField: "User-Agent") }
        if !entry.referer.isEmpty { req.setValue(entry.referer, forHTTPHeaderField: "Referer") }
        if !entry.origin.isEmpty { req.setValue(entry.origin, forHTTPHeaderField: "Origin") }
        if !entry.cookie.isEmpty { req.setValue(entry.cookie, forHTTPHeaderField: "Cookie") }
        return req
    }

    private func probeSize(entry: StreamEntry) async -> Bool {
        let req = buildRequest(entry: entry, start: 0, end: 65535)
        guard let (_, resp) = try? await urlSession.data(for: req),
              let http = resp as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206 else { return false }
        if let cr = http.value(forHTTPHeaderField: "Content-Range"),
           let slash = cr.lastIndex(of: "/"),
           let tot = Int64(cr[cr.index(after: slash)...].trimmingCharacters(in: .whitespaces)) {
            entry.totalSize = tot
        } else if let cl = http.value(forHTTPHeaderField: "Content-Length"), let tot = Int64(cl) {
            entry.totalSize = tot
        }
        if let ct = http.value(forHTTPHeaderField: "Content-Type"), !ct.isEmpty {
            entry.contentType = ct
        }
        return entry.totalSize > 0
    }

    private func triggerPrefetch(entry: StreamEntry, currentChunk: Int64) {
        let maxChunk = (entry.totalSize - 1) / chunkSize
        for off in 1...prefetchAhead {
            let idx = currentChunk + off
            if idx > maxChunk { break }
            entry.lock.lock()
            let need = !entry.cancelled && entry.chunks[idx] == nil && entry.inFlight[idx] == nil && entry.inFlight.count < maxConcurrency
            entry.lock.unlock()
            if need {
                Task.detached(priority: .utility) { [weak self] in
                    _ = await self?.getOrFetchChunk(entry: entry, idx: idx)
                }
            }
        }
    }

    private func getOrFetchChunk(entry: StreamEntry, idx: Int64) async -> Data? {
        entry.lock.lock()
        if let cached = entry.chunks[idx] {
            entry.lru.removeAll { $0 == idx }
            entry.lru.append(idx)
            entry.lock.unlock()
            return cached
        }
        if let existing = entry.inFlight[idx] {
            entry.lock.unlock()
            return await existing.value
        }
        let start = idx * chunkSize
        let end = min(entry.totalSize - 1, start + chunkSize - 1)
        let task = Task<Data?, Never> { [weak self] in
            guard let self = self else { return nil }
            let data = await self.fetchRange(entry: entry, start: start, end: end)
            entry.lock.lock()
            entry.inFlight.removeValue(forKey: idx)
            if let d = data, !d.isEmpty, !entry.cancelled {
                entry.chunks[idx] = d
                entry.lru.removeAll { $0 == idx }
                entry.lru.append(idx)
                while entry.chunks.count > self.maxCachedChunks, !entry.lru.isEmpty {
                    let evict = entry.lru.first(where: { $0 < entry.lastReadChunk || $0 > entry.lastReadChunk + self.prefetchAhead + 2 }) ?? entry.lru[0]
                    entry.lru.removeAll { $0 == evict }
                    entry.chunks.removeValue(forKey: evict)
                }
            }
            entry.lock.unlock()
            return data
        }
        entry.inFlight[idx] = task
        entry.lock.unlock()
        return await task.value
    }

    private func fetchRange(entry: StreamEntry, start: Int64, end: Int64) async -> Data? {
        for attempt in 0..<2 {
            let req = buildRequest(entry: entry, start: start, end: end)
            if let (data, resp) = try? await urlSession.data(for: req),
               let http = resp as? HTTPURLResponse,
               http.statusCode == 200 || http.statusCode == 206 {
                recordBytes(data.count)
                return data
            }
            if attempt == 0 {
                try? await Task.sleep(nanoseconds: 150_000_000)
            }
        }
        return nil
    }
}
