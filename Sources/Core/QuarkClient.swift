import Foundation

public enum QuarkError: LocalizedError {
    case authExpired(String)
    case apiError(String)
    case network(String)

    public var errorDescription: String? {
        switch self {
        case .authExpired(let m): return m
        case .apiError(let m): return m
        case .network(let m): return m
        }
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public final class QuarkClient {
    public static let webUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"
    public static let pcClientUA = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) quark-cloud-drive/3.12.1 Chrome/112.0.5615.165 Electron/24.1.3.8 Safari/537.36 Channel/pckk_other_ch"
    private static let pcAPI = "https://drive-pc.quark.cn/1/clouddrive"
    private static let panAPI = "https://pan.quark.cn"

    private let store: AppStore
    private let session: URLSession
    private let noRedirectSession: URLSession
    private let noRedirectDelegate: NoRedirectDelegate
    private let cacheLock = NSLock()
    private var streamCache: [String: PlayStreamInfo] = [:]
    private var dlCache: [String: (String, Int64)] = [:]

    public private(set) var cookie: String

    public init(store: AppStore) {
        self.store = store
        self.cookie = store.config.cookies

        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        self.session = URLSession(configuration: cfg)

        let nrDelegate = NoRedirectDelegate()
        self.noRedirectDelegate = nrDelegate
        let nrCfg = URLSessionConfiguration.ephemeral
        nrCfg.httpShouldSetCookies = false
        nrCfg.httpCookieAcceptPolicy = .never
        nrCfg.timeoutIntervalForRequest = 20
        self.noRedirectSession = URLSession(configuration: nrCfg, delegate: nrDelegate, delegateQueue: nil)
    }

    public var hasCookie: Bool {
        !cookie.isEmpty && (cookie.contains("__puus=") || cookie.contains("__pus="))
    }

    public func setCookie(_ newCookie: String, persist: Bool = true) {
        cookie = newCookie.trimmingCharacters(in: .whitespacesAndNewlines)
        cacheLock.lock()
        streamCache.removeAll()
        dlCache.removeAll()
        cacheLock.unlock()
        if persist {
            store.config.cookies = cookie
            store.saveConfig()
        }
    }

    public func clearAuth() {
        setCookie("", persist: true)
        store.config.user = nil
        store.config.member = nil
        store.config.scanRoots.removeAll { $0.provider.lowercased() != "115" }
        store.saveConfig()
    }

    private static func unescapeHtml(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var s = input
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
        if let regex = try? NSRegularExpression(pattern: "&#(\\d+);") {
            let matches = regex.matches(in: s, range: NSRange(s.startIndex..., in: s)).reversed()
            for m in matches {
                if let r = Range(m.range(at: 1), in: s),
                   let full = Range(m.range, in: s),
                   let cp = UInt32(s[r]),
                   let scalar = UnicodeScalar(cp) {
                    s.replaceSubrange(full, with: String(scalar))
                }
            }
        }
        return s
    }

    private static func parseCookieMap(_ raw: String) -> [String: String] {
        var map: [String: String] = [:]
        for part in raw.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let k = part[..<eq].trimmingCharacters(in: .whitespaces)
            let v = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !k.isEmpty { map[k] = v }
        }
        return map
    }

    private static func stringifyCookieMap(_ map: [String: String]) -> String {
        map.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
    }

    private func captureSetCookies(from response: HTTPURLResponse, url: URL) {
        guard let fields = response.allHeaderFields as? [String: String] else { return }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
        guard !cookies.isEmpty else { return }
        var map = Self.parseCookieMap(cookie)
        var changed = false
        for c in cookies {
            if c.name.isEmpty || c.value.isEmpty || c.value == "deleted" { continue }
            if map[c.name] != c.value {
                map[c.name] = c.value
                changed = true
            }
        }
        if changed {
            cookie = Self.stringifyCookieMap(map)
            store.config.cookies = cookie
            store.saveConfig()
        }
    }

    private func requestJson(
        urlString: String,
        method: String = "GET",
        query: [String: String]? = nil,
        bodyObj: Any? = nil,
        userAgentOverride: String? = nil
    ) async throws -> [String: Any] {
        var comps = URLComponents(string: urlString)!
        var items = comps.queryItems ?? []
        var q: [String: String] = ["pr": "ucpro", "fr": "pc", "uc_param_str": ""]
        if let query = query {
            for (k, v) in query { q[k] = v }
        }
        for (k, v) in q {
            items.append(URLQueryItem(name: k, value: v))
        }
        comps.queryItems = items
        guard let url = comps.url else { throw QuarkError.network("无效的接口地址") }

        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh;q=0.9", forHTTPHeaderField: "Accept-Language")
        req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        req.setValue("https://pan.quark.cn", forHTTPHeaderField: "Origin")
        req.setValue(userAgentOverride ?? Self.webUA, forHTTPHeaderField: "User-Agent")
        if !cookie.isEmpty {
            req.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        if let bodyObj = bodyObj {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
        }

        let (data, resp): (Data, URLResponse)
        do {
            (data, resp) = try await session.data(for: req)
        } catch {
            throw QuarkError.network("网络请求失败：\(error.localizedDescription)")
        }

        guard let http = resp as? HTTPURLResponse else {
            throw QuarkError.network("无效的 HTTP 响应")
        }
        captureSetCookies(from: http, url: url)

        let json: [String: Any]
        if data.isEmpty {
            json = [:]
        } else if let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            json = parsed
        } else {
            throw QuarkError.apiError("夸克接口返回异常（HTTP \(http.statusCode)）")
        }

        let code = JsonHelper.intVal(json, "code", 0)
        if http.statusCode == 401 || code == 31001 || code == 20002 || code == 31023 {
            let msg = Self.unescapeHtml(JsonHelper.str(json, "message", JsonHelper.str(json, "msg", "登录已失效，请重新扫码登录")))
            throw QuarkError.authExpired(msg)
        }

        let hasCode = json["code"] != nil && !(json["code"] is NSNull) && "\(json["code"] ?? "")" != ""
        let successFalse = (json["success"] as? Bool) == false
        if http.statusCode >= 400 || successFalse || (hasCode && code != 0) {
            let msg = Self.unescapeHtml(JsonHelper.str(json, "message", JsonHelper.str(json, "msg", "接口错误 \(code)")))
            throw QuarkError.apiError(msg)
        }
        return json
    }

    public func getAccountInfo() async throws -> QuarkUser {
        let json = try await requestJson(
            urlString: "\(Self.panAPI)/account/info",
            query: ["fr": "pc", "platform": "pc"]
        )
        guard let data = JsonHelper.dict(json, "data"), !data.isEmpty else {
            throw QuarkError.authExpired("登录状态无效，请重新扫码登录")
        }
        let avatar = JsonHelper.str(data, "avatar",
            JsonHelper.str(data, "avatar_url",
            JsonHelper.str(data, "avatarUri",
            JsonHelper.str(data, "head_image"))))
        return QuarkUser(
            nickname: JsonHelper.str(data, "nickname", JsonHelper.str(data, "nick_name", "夸克用户")),
            avatar: avatar,
            mobile: JsonHelper.str(data, "mobile", JsonHelper.str(data, "phone")),
            memberType: JsonHelper.str(data, "member_type")
        )
    }

    public func getMemberInfo() async -> QuarkMember? {
        do {
            let json = try await requestJson(urlString: "\(Self.panAPI)/1/clouddrive/member")
            guard let data = JsonHelper.dict(json, "data") else { return nil }
            return QuarkMember(
                memberType: JsonHelper.str(data, "member_type"),
                totalCapacity: JsonHelper.int64Val(data, "total_capacity"),
                useCapacity: JsonHelper.int64Val(data, "use_capacity")
            )
        } catch {
            return nil
        }
    }

    public func validateAndSave() async throws -> (QuarkUser, QuarkMember?) {
        let user = try await getAccountInfo()
        let member = await getMemberInfo()
        store.config.user = user
        store.config.member = member
        store.config.cookies = cookie
        store.saveConfig()
        return (user, member)
    }

    public func listDir(fid: String) async throws -> [QuarkFileEntry] {
        var outList: [QuarkFileEntry] = []
        var page = 1
        let size = 100
        while page <= 200 {
            try Task.checkCancellation()
            let json = try await requestJson(
                urlString: "\(Self.pcAPI)/file/sort",
                query: [
                    "pdir_fid": fid.isEmpty ? "0" : fid,
                    "_page": "\(page)",
                    "_size": "\(size)",
                    "_fetch_total": "1",
                    "_fetch_sub_dirs": "0",
                    "_sort": "file_type:asc,file_name:asc",
                    "fetch_all_file": "1",
                    "fetch_risk_file_name": "1"
                ]
            )
            let data = JsonHelper.dict(json, "data")
            let meta = JsonHelper.dict(json, "metadata")
            let list = JsonHelper.list(data, "list")
            let total = JsonHelper.intVal(meta, "_total", list.count)

            for obj in list {
                guard let f = obj as? [String: Any] else { continue }
                let isFile = JsonHelper.boolVal(f, "file", false)
                outList.append(QuarkFileEntry(
                    fid: JsonHelper.str(f, "fid"),
                    name: Self.unescapeHtml(JsonHelper.str(f, "file_name")),
                    size: JsonHelper.int64Val(f, "size"),
                    isDir: !isFile,
                    category: JsonHelper.intVal(f, "category"),
                    updatedAt: JsonHelper.int64Val(f, "updated_at", JsonHelper.int64Val(f, "l_updated_at")),
                    path: ""
                ))
            }
            if outList.count >= total || list.isEmpty { break }
            page += 1
        }
        return outList
    }

    public func getTranscodeStream(fid: String, prefer: String = "auto", forceRefresh: Bool = false) async throws -> PlayStreamInfo? {
        let effPrefer = (prefer.isEmpty || prefer.lowercased() == "auto")
            ? (store.config.preferOriginalStream ? "raw" : "auto")
            : prefer
        let key = "\(fid):\(effPrefer)"
        cacheLock.lock()
        if !forceRefresh, let cached = streamCache[key], cached.expiresAt > JsonHelper.nowMs() {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let body: [String: Any] = [
            "fid": fid,
            "resolutions": "low,normal,high,super,2k,4k",
            "supports": "fmp4,m3u8"
        ]
        var videos: [VideoVariant] = []
        var defaultRes = ""

        if let json = try? await requestJson(urlString: "\(Self.pcAPI)/file/v2/play", method: "POST", bodyObj: body) {
            let data = JsonHelper.dict(json, "data")
            defaultRes = JsonHelper.str(data, "default_resolution")
            let vlist = JsonHelper.list(data, "video_list")
            for obj in vlist {
                guard let v = obj as? [String: Any],
                      let vi = JsonHelper.dict(v, "video_info") else { continue }
                let u = JsonHelper.str(vi, "url")
                if u.isEmpty { continue }
                let audio = JsonHelper.dict(vi, "audio")
                videos.append(VideoVariant(
                    resolution: JsonHelper.str(v, "resolution", JsonHelper.str(vi, "resolution")),
                    url: u,
                    width: JsonHelper.intVal(vi, "width"),
                    height: JsonHelper.intVal(vi, "height"),
                    duration: JsonHelper.doubleVal(vi, "duration"),
                    size: JsonHelper.int64Val(vi, "size"),
                    format: JsonHelper.str(vi, "format"),
                    codec: JsonHelper.str(vi, "codec"),
                    audioCodec: JsonHelper.str(audio, "codec"),
                    bitrate: JsonHelper.int64Val(vi, "bitrate")
                ))
            }
        }

        // Also fetch Original Direct URL ("原画直链") using Quark PC Client UA (required for large video files)
        if let rawUrl = try? await getDownloadUrl(fid: fid, force: forceRefresh), !rawUrl.isEmpty {
            videos.append(VideoVariant(
                resolution: "raw",
                url: rawUrl,
                format: "direct",
                userAgent: Self.pcClientUA,
                referer: "https://pan.quark.cn/"
            ))
        }

        if videos.isEmpty { return nil }

        let rank: [String: Int] = ["raw": 7, "direct": 7, "original": 7, "4k": 6, "2k": 5, "super": 4, "high": 3, "normal": 2, "low": 1]
        videos.sort { (rank[$0.resolution.lowercased()] ?? 0) > (rank[$1.resolution.lowercased()] ?? 0) }

        let picked: VideoVariant
        if effPrefer.lowercased() == "raw" || effPrefer.lowercased() == "direct" || effPrefer.lowercased() == "original" {
            picked = videos.first(where: { $0.isOriginal }) ?? videos[0]
        } else if effPrefer.isEmpty || effPrefer.lowercased() == "auto" {
            picked = videos.first(where: { $0.resolution.lowercased() == "4k" })
                ?? videos.first(where: { $0.resolution.lowercased() == "2k" })
                ?? videos.first(where: { $0.resolution.lowercased() == "super" })
                ?? videos.first(where: { !$0.isOriginal })
                ?? videos[0]
        } else {
            picked = videos.first(where: { $0.resolution.caseInsensitiveCompare(effPrefer) == .orderedSame })
                ?? videos[0]
        }

        let result = PlayStreamInfo(
            fid: fid,
            selected: picked,
            all: videos,
            defaultResolution: defaultRes,
            expiresAt: JsonHelper.nowMs() + 7 * 60 * 1000
        )
        cacheLock.lock()
        streamCache[key] = result
        cacheLock.unlock()
        return result
    }

    public func getDownloadUrl(fid: String, force: Bool = false) async throws -> String {
        cacheLock.lock()
        if !force, let cached = dlCache[fid], cached.1 > JsonHelper.nowMs() {
            cacheLock.unlock()
            return cached.0
        }
        cacheLock.unlock()

        // Quark rejects /file/download for large movies (code 23018: download file size limit) unless PC Client UA is used!
        let json = try await requestJson(
            urlString: "\(Self.pcAPI)/file/download",
            method: "POST",
            bodyObj: ["fids": [fid]],
            userAgentOverride: Self.pcClientUA
        )
        let list = JsonHelper.list(json, "data")
        let url = (list.first as? [String: Any]).map { JsonHelper.str($0, "download_url") } ?? ""
        if url.isEmpty { throw QuarkError.apiError("无法获取文件下载地址") }

        cacheLock.lock()
        dlCache[fid] = (url, JsonHelper.nowMs() + 10 * 60 * 1000)
        cacheLock.unlock()
        return url
    }

    public func downloadSubtitleToLocal(_ sub: SubtitleTrack) async throws -> URL {
        if let cached = store.getCachedSubtitleUrl(fid: sub.fid, fileName: sub.name) {
            return cached
        }
        let urlStr = try await getDownloadUrl(fid: sub.fid)
        guard let url = URL(string: urlStr) else { throw QuarkError.network("字幕链接无效") }
        var req = URLRequest(url: url)
        req.setValue(Self.pcClientUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        if !cookie.isEmpty { req.setValue(cookie, forHTTPHeaderField: "Cookie") }
        let (data, resp) = try await session.data(for: req)
        if let http = resp as? HTTPURLResponse, http.statusCode >= 400 {
            throw QuarkError.apiError("字幕下载失败（HTTP \(http.statusCode)）")
        }
        return store.saveSubtitleUtf8(fid: sub.fid, fileName: sub.name, rawData: data)
    }

    /* ==================== QR Code Login ==================== */

    public func startQrLogin() async throws -> QrSessionInfo {
        let reqId = UUID().uuidString
        var comps = URLComponents(string: "https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "v", value: "1.2"),
            URLQueryItem(name: "request_id", value: reqId)
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
        req.setValue("https://pan.quark.cn", forHTTPHeaderField: "Origin")
        let (data, _) = try await session.data(for: req)
        let json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        let status = JsonHelper.intVal(json, "status")
        if status != 2000000 {
            throw QuarkError.apiError(JsonHelper.str(json, "message", "获取二维码失败"))
        }
        let members = JsonHelper.dict(JsonHelper.dict(json, "data"), "members")
        let token = JsonHelper.str(members, "token")
        if token.isEmpty { throw QuarkError.apiError("响应中缺少二维码 token") }

        var qrComps = URLComponents(string: "https://su.quark.cn/4_eMHBJ")!
        qrComps.queryItems = [
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "ssb", value: "weblogin"),
            URLQueryItem(name: "uc_param_str", value: ""),
            URLQueryItem(name: "uc_biz_str", value: "S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0")
        ]
        return QrSessionInfo(
            token: token,
            qrUrl: qrComps.url?.absoluteString ?? "",
            expiresAt: JsonHelper.nowMs() + 5 * 60 * 1000
        )
    }

    public func pollQrLogin(token: String) async -> QrPollResult {
        let reqId = UUID().uuidString
        var comps = URLComponents(string: "https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken")!
        comps.queryItems = [
            URLQueryItem(name: "client_id", value: "532"),
            URLQueryItem(name: "v", value: "1.2"),
            URLQueryItem(name: "token", value: token),
            URLQueryItem(name: "request_id", value: reqId)
        ]
        var req = URLRequest(url: comps.url!)
        req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")

        let json: [String: Any]
        do {
            let (data, _) = try await session.data(for: req)
            json = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        } catch {
            return QrPollResult(status: "waiting", message: "等待扫码…")
        }

        let status = JsonHelper.intVal(json, "status")
        let members = JsonHelper.dict(JsonHelper.dict(json, "data"), "members")
        let ticket = JsonHelper.str(members, "service_ticket")

        if status == 2000000 && !ticket.isEmpty {
            let newCookie = await exchangeTicket(ticket)
            if newCookie.isEmpty || (!newCookie.contains("__puus=") && !newCookie.contains("__pus=")) {
                return QrPollResult(status: "failed", message: "获取登录凭据失败，请重试或使用 Cookie 登录")
            }
            setCookie(newCookie, persist: true)
            do {
                _ = try await validateAndSave()
                return QrPollResult(status: "success", message: "登录成功")
            } catch {
                return QrPollResult(status: "failed", message: "校验失败：\(error.localizedDescription)")
            }
        }

        if status == 50004001 {
            return QrPollResult(status: "waiting", message: "等待扫码确认…")
        }
        if status == 50004002 || status == 50004003 || status == 50004004 {
            return QrPollResult(status: "expired", message: "二维码已失效，请刷新")
        }
        return QrPollResult(status: "waiting", message: JsonHelper.str(json, "message", "等待扫码…"))
    }

    private func exchangeTicket(_ ticket: String) async -> String {
        var map: [String: String] = [:]
        var comps = URLComponents(string: "https://pan.quark.cn/account/info")!
        comps.queryItems = [
            URLQueryItem(name: "st", value: ticket),
            URLQueryItem(name: "lw", value: "scan")
        ]
        var currentUrl = comps.url!

        for _ in 0..<6 {
            var req = URLRequest(url: currentUrl)
            req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://pan.quark.cn/", forHTTPHeaderField: "Referer")
            let c = Self.stringifyCookieMap(map)
            if !c.isEmpty { req.setValue(c, forHTTPHeaderField: "Cookie") }

            do {
                let (_, resp) = try await noRedirectSession.data(for: req)
                guard let http = resp as? HTTPURLResponse else { break }
                if let fields = http.allHeaderFields as? [String: String] {
                    for hc in HTTPCookie.cookies(withResponseHeaderFields: fields, for: currentUrl) {
                        if !hc.name.isEmpty && !hc.value.isEmpty && hc.value != "deleted" {
                            map[hc.name] = hc.value
                        }
                    }
                }
                if (300..<400).contains(http.statusCode),
                   let loc = http.value(forHTTPHeaderField: "Location"),
                   let nextUrl = URL(string: loc, relativeTo: currentUrl)?.absoluteURL {
                    currentUrl = nextUrl
                    continue
                }
                break
            } catch {
                break
            }
        }

        var result = Self.stringifyCookieMap(map)
        if !result.contains("__puus=") && !result.contains("__pus=") {
            var req = URLRequest(url: URL(string: "https://pan.quark.cn/")!)
            req.setValue(Self.webUA, forHTTPHeaderField: "User-Agent")
            if !result.isEmpty { req.setValue(result, forHTTPHeaderField: "Cookie") }
            if let (_, resp) = try? await session.data(for: req),
               let http = resp as? HTTPURLResponse,
               let fields = http.allHeaderFields as? [String: String] {
                for hc in HTTPCookie.cookies(withResponseHeaderFields: fields, for: URL(string: "https://pan.quark.cn/")!) {
                    if !hc.name.isEmpty && !hc.value.isEmpty && hc.value != "deleted" {
                        map[hc.name] = hc.value
                    }
                }
                result = Self.stringifyCookieMap(map)
            }
        }
        return result
    }
}
