import Foundation

public final class MetadataService {
    private let store: AppStore
    private let session: URLSession
    private var doubanBlockedUntil: Int64 = 0
    private var lastDoubanAt: Int64 = 0
    private var lastWmdbAt: Int64 = 0

    private static let legitTrailingAcronyms: Set<String> = [
        "FA", "TV", "HD", "4K", "2K", "3D", "SP", "OVA", "OAD", "OST", "EX", "DX", "GT", "GX", "II", "III", "IV", "VI", "AI", "VR", "AR", "VIP"
    ]

    public init(store: AppStore) {
        self.store = store
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 18
        self.session = URLSession(configuration: cfg)
    }

    public struct MaskedCjkInfo {
        public let demaskedQuery: String
        public let anchoredRegex: NSRegularExpression
        public let anchorCount: Int
    }

    public static func extractMaskedCjk(_ rawTitle: String) -> MaskedCjkInfo? {
        let s = stripSeasonSuffix(rawTitle).trimmingCharacters(in: .whitespacesAndNewlines)
        guard MediaParser.hasCjk(s),
              let re = try? NSRegularExpression(pattern: "[\\u4e00-\\u9fa5\\d]+|[A-Z]{1,3}") else { return nil }
        let ms = re.matches(in: s, range: NSRange(s.startIndex..., in: s))
        let tokens: [String] = ms.compactMap { m in
            guard let r = Range(m.range, in: s) else { return nil }
            return String(s[r])
        }
        guard tokens.count >= 2 else { return nil }

        var query = ""
        var pattern = "^"
        var maskCount = 0
        var cjkChars = 0
        var anchorCount = 0

        for i in 0..<tokens.count {
            let tok = tokens[i]
            let isUpperLetters = tok.unicodeScalars.allSatisfy { $0.value >= 65 && $0.value <= 90 }
            let isTrailing = (i == tokens.count - 1)
            let prevIsCjk = i > 0 && MediaParser.hasCjk(tokens[i - 1])
            let nextIsCjk = i + 1 < tokens.count && MediaParser.hasCjk(tokens[i + 1])

            if isUpperLetters && (prevIsCjk || nextIsCjk) && !(isTrailing && legitTrailingAcronyms.contains(tok)) {
                maskCount += 1
                let maxSpan = min(4, tok.count + 2)
                pattern += ".{0,\(maxSpan)}"
            } else {
                let normTok = MediaParser.normalizeKey(tok)
                query += tok
                pattern += NSRegularExpression.escapedPattern(for: normTok)
                cjkChars += tok.unicodeScalars.filter { $0.value >= 0x4E00 && $0.value <= 0x9FFF }.count
                anchorCount += normTok.count
            }
        }
        let dq = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard maskCount > 0, cjkChars >= 2, anchorCount >= 2, dq.count >= 2,
              let anchored = try? NSRegularExpression(pattern: pattern + "$", options: [.caseInsensitive]) else { return nil }
        return MaskedCjkInfo(demaskedQuery: dq, anchoredRegex: anchored, anchorCount: anchorCount)
    }

    public static func matchesWildcardMask(maskedLocalTitle: String, candTitle: String) -> Bool {
        guard let info = extractMaskedCjk(maskedLocalTitle) else { return false }
        let normCand = MediaParser.normalizeKey(stripSeasonSuffix(candTitle))
        guard normCand.count >= info.anchorCount + 1 else { return false }
        return info.anchoredRegex.firstMatch(in: normCand, range: NSRange(normCand.startIndex..., in: normCand)) != nil
    }

    public static func buildQueryVariants(_ rawTitle: String, altTitle: String = "") -> [String] {
        var list: [String] = []
        var seen: Set<String> = []
        func add(_ q: String) {
            var t = q.trimmingCharacters(in: CharacterSet(charactersIn: " -_.:：/|"))
            if let re = try? NSRegularExpression(pattern: "\\s{2,}") {
                t = re.stringByReplacingMatches(in: t, range: NSRange(t.startIndex..., in: t), withTemplate: " ")
            }
            let key = t.lowercased()
            if t.count >= 2 && !seen.contains(key) {
                seen.insert(key)
                list.append(t)
            }
        }

        let baseQ = rawTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        var clean = baseQ
        if let re1 = try? NSRegularExpression(pattern: "\\[[^\\]]*\\]|【[^】]*】|「[^」]*」|『[^』]*』|\\([^\\)]*\\)|（[^）]*）") {
            clean = re1.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: " ")
        }
        if let re2 = try? NSRegularExpression(pattern: "(限定版|加长版|导演剪辑版|未删减版?|重映版|修复版|珍藏版|国英双语|国粤双语|中英双字|特效字幕)", options: [.caseInsensitive]) {
            clean = re2.stringByReplacingMatches(in: clean, range: NSRange(clean.startIndex..., in: clean), withTemplate: " ")
        }
        clean = MediaParser.collapseSpacedCjk(clean.trimmingCharacters(in: .whitespacesAndNewlines))

        if let masked = extractMaskedCjk(clean) {
            add(masked.demaskedQuery)
        }
        add(clean)

        if let cnRe = try? NSRegularExpression(pattern: "^([\\u4e00-\\u9fa5][\\u4e00-\\u9fa5\\d：:·\\-\\s]{1,32})\\s+[A-Za-z]"),
           let m = cnRe.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(m.range(at: 1), in: clean) {
            add(String(clean[r]))
        }

        if let colon = clean.firstIndex(where: { $0 == ":" || $0 == "：" }) {
            let prefix = String(clean[..<colon])
            if prefix.count >= 2 { add(prefix) }
            add(clean.replacingOccurrences(of: ":", with: " ").replacingOccurrences(of: "：", with: " "))
        }

        if !altTitle.isEmpty { add(altTitle) }

        if let enRe = try? NSRegularExpression(pattern: "([A-Za-z][A-Za-z0-9\\s:'\\-]{3,})"),
           let m = enRe.firstMatch(in: clean, range: NSRange(clean.startIndex..., in: clean)),
           let r = Range(m.range(at: 1), in: clean) {
            let en = String(clean[r]).trimmingCharacters(in: .whitespacesAndNewlines)
            add(en)
            if let wre = try? NSRegularExpression(pattern: "[A-Za-z0-9]+") {
                let ws = wre.matches(in: en, range: NSRange(en.startIndex..., in: en)).compactMap { wm -> String? in
                    guard let wr = Range(wm.range, in: en) else { return nil }
                    return String(en[wr])
                }
                if ws.count >= 3 {
                    let prefix2 = "\(ws[0]) \(ws[1])"
                    if prefix2.count >= 5 { add(prefix2) }
                }
            }
        }

        add(baseQ)
        return list
    }

    public func search(query: String, altTitle: String = "") async -> [MetaSearchResult] {
        let variants = Self.buildQueryVariants(query, altTitle: altTitle)
        var collected: [MetaSearchResult] = []
        var seen: Set<String> = []

        func absorb(_ items: [MetaSearchResult]) {
            for r in items {
                let k = "\(r.source):\(r.id):\(MediaParser.normalizeKey(r.title))"
                if !seen.contains(k) {
                    seen.insert(k)
                    collected.append(r)
                }
            }
        }

        for q in variants {
            if Task.isCancelled { return collected }
            let needCrossLangEnrich = !MediaParser.hasCjk(q) || !altTitle.isEmpty

            var douban: [MetaSearchResult] = []
            if JsonHelper.nowMs() > doubanBlockedUntil {
                douban = await searchDouban(q)
                absorb(douban)
            }

            let hasStrongDirect = collected.contains {
                Self.titleSimilarity(localTitle: query, altTitle: altTitle, candTitle: $0.title, candOrig: $0.originalTitle) >= 0.78
            }
            if douban.isEmpty || needCrossLangEnrich || !hasStrongDirect {
                let maoyan = await searchMaoyan(q)
                absorb(maoyan)
            }

            Self.crossEnrichOriginalTitles(&collected)

            if collected.contains(where: {
                Self.titleSimilarity(localTitle: query, altTitle: altTitle, candTitle: $0.title, candOrig: $0.originalTitle) >= 0.78
            }) {
                return collected
            }

            if collected.isEmpty {
                let wmdb = await searchWmdb(q)
                absorb(wmdb)
                Self.crossEnrichOriginalTitles(&collected)
            }
        }
        return collected
    }

    private static func crossEnrichOriginalTitles(_ list: inout [MetaSearchResult]) {
        var origByTitleYear: [String: String] = [:]
        var origByTitle: [String: String] = [:]
        for r in list {
            if r.originalTitle.isEmpty { continue }
            let nt = MediaParser.normalizeKey(stripSeasonSuffix(r.title))
            if nt.isEmpty { continue }
            if let y = r.year, origByTitleYear["\(nt):\(y)"] == nil {
                origByTitleYear["\(nt):\(y)"] = r.originalTitle
            }
            if origByTitle[nt] == nil {
                origByTitle[nt] = r.originalTitle
            }
        }
        for i in 0..<list.count {
            if !list[i].originalTitle.isEmpty { continue }
            let nt = MediaParser.normalizeKey(stripSeasonSuffix(list[i].title))
            if nt.isEmpty { continue }
            if let y = list[i].year, let found = origByTitleYear["\(nt):\(y)"] {
                list[i].originalTitle = found
            } else if let found = origByTitle[nt] {
                list[i].originalTitle = found
            }
        }
    }

    private func waitDoubanSlot() async {
        let waitMs = lastDoubanAt + 780 - JsonHelper.nowMs()
        if waitMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
        }
        lastDoubanAt = JsonHelper.nowMs()
    }

    private static func upgradeDoubanPosterUrl(_ url: String) -> String {
        guard !url.isEmpty,
              let re = try? NSRegularExpression(pattern: "/h/\\d+/") else { return url }
        return re.stringByReplacingMatches(in: url, range: NSRange(url.startIndex..., in: url), withTemplate: "/h/800/")
    }

    private func searchDouban(_ query: String) async -> [MetaSearchResult] {
        var comps = URLComponents(string: "https://m.douban.com/rexxar/api/v2/search")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "count", value: "12")
        ]
        guard let url = comps.url else { return [] }

        for attempt in 0..<2 {
            await waitDoubanSlot()
            var req = URLRequest(url: url)
            req.setValue(QuarkClient.webUA, forHTTPHeaderField: "User-Agent")
            req.setValue("https://m.douban.com/search/", forHTTPHeaderField: "Referer")
            req.setValue("application/json", forHTTPHeaderField: "Accept")

            do {
                let (data, resp) = try await session.data(for: req)
                if let http = resp as? HTTPURLResponse {
                    if http.statusCode == 403 || http.statusCode == 429 {
                        if attempt == 0 {
                            try? await Task.sleep(nanoseconds: 1_600_000_000)
                            continue
                        }
                        doubanBlockedUntil = JsonHelper.nowMs() + 20 * 1000
                        return []
                    }
                    if http.statusCode >= 400 { return [] }
                }
                guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let subj = JsonHelper.dict(json, "subjects") else { return [] }

                var results: [MetaSearchResult] = []
                for o in JsonHelper.list(subj, "items") {
                    guard let it = o as? [String: Any] else { continue }
                    let tt = JsonHelper.str(it, "target_type")
                    guard tt == "movie" || tt == "tv",
                          let target = JsonHelper.dict(it, "target") else { continue }
                    let rating = JsonHelper.dict(target, "rating")
                    var r = MetaSearchResult(
                        id: JsonHelper.str(target, "id"),
                        title: JsonHelper.str(target, "title"),
                        originalTitle: "",
                        year: JsonHelper.nullableInt(target, "year"),
                        img: Self.upgradeDoubanPosterUrl(JsonHelper.str(target, "cover_url")),
                        isTv: tt == "tv",
                        rating: JsonHelper.doubleVal(rating, "value"),
                        ratingCount: JsonHelper.intVal(rating, "count"),
                        episodesCount: JsonHelper.intVal(target, "episodes_count"),
                        source: "douban"
                    )
                    parseCardSubtitle(JsonHelper.str(target, "card_subtitle"), into: &r)
                    results.append(r)
                }
                return results
            } catch {
                return []
            }
        }
        return []
    }

    private func enrichDoubanDetail(_ r: inout MetaSearchResult) async {
        guard r.source == "douban", !r.id.isEmpty, JsonHelper.nowMs() > doubanBlockedUntil else { return }
        await waitDoubanSlot()
        let endpoint = r.isTv ? "tv" : "movie"
        guard let url = URL(string: "https://m.douban.com/rexxar/api/v2/\(endpoint)/\(r.id)") else { return }
        var req = URLRequest(url: url)
        req.setValue(QuarkClient.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://m.douban.com/movie/subject/\(r.id)/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return }
            guard let d = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }

            let intro = JsonHelper.str(d, "intro").trimmingCharacters(in: .whitespacesAndNewlines)
            if !intro.isEmpty { r.intro = intro }
            let orig = JsonHelper.str(d, "original_title").trimmingCharacters(in: .whitespacesAndNewlines)
            if !orig.isEmpty { r.originalTitle = orig }
            if let pic = JsonHelper.dict(d, "pic") {
                let large = JsonHelper.str(pic, "large")
                if !large.isEmpty { r.img = large }
            }
            let genres = JsonHelper.strList(d, "genres")
            if !genres.isEmpty { r.genres = genres }
            let countries = JsonHelper.strList(d, "countries")
            if !countries.isEmpty { r.countries = countries }
            let durs = JsonHelper.strList(d, "durations")
            if !durs.isEmpty { r.durations = durs }
            let eps = JsonHelper.intVal(d, "episodes_count")
            if eps > 0 { r.episodesCount = eps }

            let dirs = extractDoubanPeople(JsonHelper.list(d, "directors"), max: 5)
            if !dirs.isEmpty { r.directors = dirs }
            let acts = extractDoubanPeople(JsonHelper.list(d, "actors"), max: 12)
            if !acts.isEmpty { r.actors = acts }
        } catch {}
    }

    private func extractDoubanPeople(_ arr: [Any], max: Int) -> [String] {
        var out: [String] = []
        for o in arr {
            guard let d = o as? [String: Any] else { continue }
            let name = JsonHelper.str(d, "name").trimmingCharacters(in: .whitespacesAndNewlines)
            if !name.isEmpty && out.count < max { out.append(name) }
        }
        return out
    }

    private func searchMaoyan(_ query: String) async -> [MetaSearchResult] {
        var comps = URLComponents(string: "https://m.maoyan.com/ajax/search")!
        comps.queryItems = [
            URLQueryItem(name: "kw", value: query),
            URLQueryItem(name: "cityId", value: "1"),
            URLQueryItem(name: "stype", value: "-1")
        ]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue(QuarkClient.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://m.maoyan.com/", forHTTPHeaderField: "Referer")
        req.setValue("application/json", forHTTPHeaderField: "Accept")

        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return [] }
            guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let movies = JsonHelper.dict(json, "movies") else { return [] }

            var results: [MetaSearchResult] = []
            for o in JsonHelper.list(movies, "list") {
                guard let m = o as? [String: Any] else { continue }
                let nm = JsonHelper.str(m, "nm").trimmingCharacters(in: .whitespacesAndNewlines)
                if nm.isEmpty { continue }

                let img = JsonHelper.str(m, "img").replacingOccurrences(of: "/w.h/", with: "/464.644/")
                let rt = JsonHelper.str(m, "rt", JsonHelper.str(m, "pubDesc"))
                var yr: Int?
                if let re = try? NSRegularExpression(pattern: "(19|20)\\d{2}"),
                   let match = re.firstMatch(in: rt, range: NSRange(rt.startIndex..., in: rt)),
                   let r = Range(match.range, in: rt) {
                    yr = Int(rt[r])
                }
                let dur = JsonHelper.intVal(m, "dur")
                let pubDesc = JsonHelper.str(m, "pubDesc")
                var hasSeasonInName = false
                if let sre = try? NSRegularExpression(pattern: "第[一二三四五六七八九十\\d]+季") {
                    hasSeasonInName = sre.firstMatch(in: nm, range: NSRange(nm.startIndex..., in: nm)) != nil
                }
                let isTv = pubDesc.contains("开播") || JsonHelper.intVal(m, "type") == 2 || hasSeasonInName

                let splitSet = CharacterSet(charactersIn: ",，/")
                results.append(MetaSearchResult(
                    id: "my_\(JsonHelper.str(m, "id"))",
                    title: nm,
                    originalTitle: JsonHelper.str(m, "enm"),
                    year: yr,
                    img: img,
                    isTv: isTv,
                    rating: JsonHelper.doubleVal(m, "sc"),
                    genres: JsonHelper.str(m, "cat").components(separatedBy: splitSet).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    countries: JsonHelper.str(m, "fra").components(separatedBy: splitSet).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    directors: Array(JsonHelper.str(m, "dir").components(separatedBy: splitSet).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(5)),
                    actors: Array(JsonHelper.str(m, "star").components(separatedBy: splitSet).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(10)),
                    durations: dur > 0 ? ["\(dur)分钟"] : [],
                    source: "maoyan"
                ))
            }
            return results
        } catch {
            return []
        }
    }

    private func parseCardSubtitle(_ card: String, into r: inout MetaSearchResult) {
        let trimmed = card.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let parts = trimmed.components(separatedBy: " / ")
        if parts.count > 0 { r.countries = parts[0].split(separator: " ").map(String.init) }
        if parts.count > 1 { r.genres = parts[1].split(separator: " ").map(String.init) }
        if parts.count > 2 { r.directors = parts[2].split(separator: " ").map(String.init) }
        if parts.count > 3 { r.actors = parts[3].split(separator: " ").map(String.init) }
    }

    private func searchWmdb(_ query: String) async -> [MetaSearchResult] {
        let waitMs = lastWmdbAt + 3500 - JsonHelper.nowMs()
        if waitMs > 0 {
            try? await Task.sleep(nanoseconds: UInt64(waitMs) * 1_000_000)
        }
        lastWmdbAt = JsonHelper.nowMs()

        var comps = URLComponents(string: "https://api.wmdb.tv/api/v1/movie/search")!
        comps.queryItems = [
            URLQueryItem(name: "q", value: query),
            URLQueryItem(name: "limit", value: "8")
        ]
        guard let url = comps.url else { return [] }
        var req = URLRequest(url: url)
        req.setValue(QuarkClient.webUA, forHTTPHeaderField: "User-Agent")
        req.setValue("https://wmdb.tv/", forHTTPHeaderField: "Referer")

        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return [] }
            let parsed = try JSONSerialization.jsonObject(with: data)
            var arr: [Any] = []
            if let direct = parsed as? [Any] { arr = direct }
            else if let wrapped = parsed as? [String: Any] { arr = JsonHelper.list(wrapped, "data") }

            var results: [MetaSearchResult] = []
            for o in arr {
                guard let it = o as? [String: Any],
                      let dataList = it["data"] as? [Any],
                      let firstData = dataList.first as? [String: Any] else { continue }
                let yrStr = JsonHelper.str(it, "year")
                var yr: Int?
                if let re = try? NSRegularExpression(pattern: "(19|20)\\d{2}"),
                   let m = re.firstMatch(in: yrStr, range: NSRange(yrStr.startIndex..., in: yrStr)),
                   let r = Range(m.range, in: yrStr) {
                    yr = Int(yrStr[r])
                }
                let dur = JsonHelper.intVal(it, "duration")
                var res = MetaSearchResult(
                    id: JsonHelper.str(it, "doubanId", JsonHelper.str(it, "imdbId")),
                    title: JsonHelper.str(firstData, "name", JsonHelper.str(it, "originalName")),
                    originalTitle: JsonHelper.str(it, "originalName"),
                    year: yr,
                    img: JsonHelper.str(firstData, "poster"),
                    isTv: JsonHelper.str(it, "type") == "TVSeries",
                    rating: JsonHelper.doubleVal(it, "doubanRating"),
                    ratingCount: JsonHelper.intVal(it, "doubanVotes"),
                    genres: JsonHelper.str(firstData, "genre").split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    countries: JsonHelper.str(firstData, "country").split(separator: "/").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty },
                    directors: flattenWmdbNames(JsonHelper.list(it, "director")),
                    actors: flattenWmdbNames(JsonHelper.list(it, "actor")),
                    durations: dur > 0 ? ["\(Int((Double(dur) / 60.0).rounded()))分钟"] : [],
                    episodesCount: JsonHelper.intVal(it, "episodes"),
                    intro: JsonHelper.str(firstData, "description").trimmingCharacters(in: .whitespacesAndNewlines),
                    source: "wmdb"
                )
                if res.id.isEmpty { res.id = AppStore.sha1Short(res.title, 10) }
                results.append(res)
            }
            return results
        } catch {
            return []
        }
    }

    private func flattenWmdbNames(_ entries: [Any]) -> [String] {
        var out: [String] = []
        for o in entries {
            guard let d = o as? [String: Any] else { continue }
            for inner in JsonHelper.list(d, "data") {
                if let idict = inner as? [String: Any] {
                    let name = JsonHelper.str(idict, "name")
                    if !name.isEmpty && out.count < 14 { out.append(name) }
                }
            }
        }
        return out
    }

    public static func stripSeasonSuffix(_ s: String) -> String {
        let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let re = try? NSRegularExpression(
            pattern: "[\\s·:：\\-]*(?:第\\s*(?:\\d{1,2}|[一二三四五六七八九十]+)\\s*季|Season\\s*\\d{1,2}|S0?\\d{1,2})$",
            options: [.caseInsensitive]
        ) else { return trimmed }
        return re.stringByReplacingMatches(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed), withTemplate: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    public static func titleSimilarity(localTitle: String, altTitle: String, candTitle: String, candOrig: String) -> Double {
        let locals = [stripSeasonSuffix(localTitle), stripSeasonSuffix(altTitle)].filter { !$0.isEmpty }
        let cands = [stripSeasonSuffix(candTitle), stripSeasonSuffix(candOrig)].filter { !$0.isEmpty }
        var best = 0.0
        for a in locals {
            for b in cands {
                best = max(best, pairSimilarity(a, b))
            }
        }
        return best
    }

    private static func pairSimilarity(_ aRaw: String, _ bRaw: String) -> Double {
        let a = MediaParser.normalizeKey(aRaw)
        let b = MediaParser.normalizeKey(bRaw)
        if a.isEmpty || b.isEmpty { return 0 }
        if a == b { return 1.0 }
        if a.contains(b) || b.contains(a) {
            let ratio = Double(min(a.count, b.count)) / Double(max(a.count, b.count))
            return 0.62 + 0.35 * ratio
        }
        if MediaParser.hasCjk(a) && MediaParser.hasCjk(b) {
            let sh = a.count <= b.count ? a : b
            let lo = a.count <= b.count ? b : a
            if sh.count >= 3 && isSubsequence(sh, lo) {
                let ratio = Double(sh.count) / Double(lo.count)
                if ratio >= 0.45 { return 0.55 + 0.35 * ratio }
            }
            return diceBigram(a, b)
        }
        let stop: Set<String> = ["the", "a", "an", "of", "in", "on", "to", "and", "or", "at", "for"]
        let wa = englishWords(aRaw, stop: stop)
        let wb = englishWords(bRaw, stop: stop)
        if wa.isEmpty || wb.isEmpty { return diceBigram(a, b) }
        let inter = wa.intersection(wb).count
        let union = wa.union(wb).count
        return union > 0 ? Double(inter) / Double(union) : 0
    }

    private static func englishWords(_ s: String, stop: Set<String>) -> Set<String> {
        let lower = s.lowercased()
        guard let re = try? NSRegularExpression(pattern: "[a-z0-9]+") else { return [] }
        let ms = re.matches(in: lower, range: NSRange(lower.startIndex..., in: lower))
        var out: Set<String> = []
        for m in ms {
            if let r = Range(m.range, in: lower) {
                let w = String(lower[r])
                if !stop.contains(w) { out.insert(w) }
            }
        }
        return out
    }

    private static func isSubsequence(_ sh: String, _ lo: String) -> Bool {
        let sc = Array(sh)
        var i = 0
        for c in lo {
            if i < sc.count && c == sc[i] { i += 1 }
        }
        return i == sc.count
    }

    private static func diceBigram(_ a: String, _ b: String) -> Double {
        let ac = Array(a), bc = Array(b)
        if ac.count < 2 || bc.count < 2 { return a == b ? 1.0 : 0.0 }
        var map: [String: Int] = [:]
        for i in 0..<(ac.count - 1) {
            let g = String(ac[i...i+1])
            map[g, default: 0] += 1
        }
        var overlap = 0
        for i in 0..<(bc.count - 1) {
            let g = String(bc[i...i+1])
            if let cnt = map[g], cnt > 0 {
                overlap += 1
                map[g] = cnt - 1
            }
        }
        return Double(2 * overlap) / Double((ac.count - 1) + (bc.count - 1))
    }

    public static func isMetaConsistentWithLocal(item: MediaItem, meta: MediaMeta) -> Bool {
        let local = item.rawTitle.isEmpty ? item.title : item.rawTitle
        if MediaParser.hasCjk(local) && !MediaParser.hasCjk(meta.title) {
            let enSim = item.altTitle.isEmpty ? 0.0 : pairSimilarity(item.altTitle, meta.title)
            if enSim < 0.80 { return false }
        }
        var sim = titleSimilarity(localTitle: local, altTitle: item.altTitle, candTitle: meta.title, candOrig: meta.originalTitle)
        if sim < 0.42 {
            let maskOk = matchesWildcardMask(maskedLocalTitle: local, candTitle: meta.title)
                && item.year != nil && meta.year != nil && abs(item.year! - meta.year!) <= 2
            if !maskOk { return false }
            sim = 0.84
        }
        if let iy = item.year, let my = meta.year, abs(iy - my) >= 5, sim < 0.96 {
            return false
        }
        return true
    }

    private static func effectiveSimilarity(item: MediaItem, c: MetaSearchResult, hasConsensus: Bool) -> Double {
        let local = item.rawTitle.isEmpty ? item.title : item.rawTitle
        var sim = titleSimilarity(localTitle: local, altTitle: item.altTitle, candTitle: c.title, candOrig: c.originalTitle)
        let wantTv = item.kind == "tv"

        if sim < 0.80 && matchesWildcardMask(maskedLocalTitle: local, candTitle: c.title) {
            if c.isTv == wantTv, let iy = item.year, let cy = c.year, abs(iy - cy) <= 1 {
                sim = max(sim, 0.84)
            }
        }

        if sim < 0.72 && hasConsensus && MediaParser.hasCjk(local) && MediaParser.hasCjk(c.title) {
            let na = MediaParser.normalizeKey(local)
            let nb = MediaParser.normalizeKey(stripSeasonSuffix(c.title))
            if c.isTv == wantTv, let iy = item.year, let cy = c.year, iy == cy,
               na.count >= 2 && na.count <= 8 && abs(na.count - nb.count) <= 1 {
                sim = max(sim, 0.78)
            }
        }
        return sim
    }

    private static func scoreCandidate(item: MediaItem, c: MetaSearchResult, hasConsensus: Bool) -> Int {
        let local = item.rawTitle.isEmpty ? item.title : item.rawTitle
        if MediaParser.hasCjk(local) && !MediaParser.hasCjk(c.title) {
            let enSim = item.altTitle.isEmpty ? 0.0 : pairSimilarity(item.altTitle, c.title)
            if enSim < 0.80 { return -500 }
        }
        let sim = effectiveSimilarity(item: item, c: c, hasConsensus: hasConsensus)
        if sim < 0.35 { return -500 }

        var sc = Int((sim * 85.0).rounded())
        let wantTv = item.kind == "tv"
        sc += (c.isTv == wantTv) ? 20 : -12
        if let iy = item.year, let cy = c.year {
            let diff = abs(iy - cy)
            if diff == 0 { sc += 35 }
            else if diff == 1 { sc += 18 }
            else if diff > 3 { sc -= min(45, diff * 6) }
        }
        if !c.img.isEmpty { sc += 6 }
        if c.rating > 0 { sc += 4 }
        if c.source == "douban" { sc += 8 }
        return sc
    }

    private static func findCrossEngineConsensusKeys(_ results: [MetaSearchResult]) -> Set<String> {
        var doubanKeys: Set<String> = []
        var maoyanKeys: Set<String> = []
        for r in results {
            guard let yr = r.year else { continue }
            let k = "\(MediaParser.normalizeKey(stripSeasonSuffix(r.title))):\(yr)"
            if r.source == "douban" { doubanKeys.insert(k) }
            else if r.source == "maoyan" { maoyanKeys.insert(k) }
        }
        return doubanKeys.intersection(maoyanKeys)
    }

    private static func pickBestCandidate(
        item: MediaItem,
        results: [MetaSearchResult],
        consensusKeys: Set<String>
    ) -> (MetaSearchResult?, Int, Double) {
        var best: MetaSearchResult?
        var bestScore = Int.min
        var bestSim = 0.0
        for c in results {
            let ck = c.year.map { "\(MediaParser.normalizeKey(stripSeasonSuffix(c.title))):\($0)" } ?? ""
            let hasConsensus = !ck.isEmpty && consensusKeys.contains(ck)
            let sc = scoreCandidate(item: item, c: c, hasConsensus: hasConsensus)
            if sc > bestScore {
                bestScore = sc
                best = c
                bestSim = effectiveSimilarity(item: item, c: c, hasConsensus: hasConsensus)
            }
        }
        return (best, bestScore, bestSim)
    }

    public func matchAndApply(item: inout MediaItem) async -> Bool {
        let queryTitle = item.rawTitle.isEmpty ? item.title : item.rawTitle
        var results = await search(query: queryTitle, altTitle: item.altTitle)
        if results.isEmpty && !item.altTitle.isEmpty {
            results = await search(query: item.altTitle)
        }
        guard !results.isEmpty else { return false }

        let consensusKeys = Self.findCrossEngineConsensusKeys(results)
        var (best, bestScore, bestSim) = Self.pickBestCandidate(item: item, results: results, consensusKeys: consensusKeys)

        if (best == nil || bestScore < 58 || bestSim < 0.42) && (!MediaParser.hasCjk(queryTitle) || !item.altTitle.isEmpty) {
            let wantTv = item.kind == "tv"
            let toVerify = results.indices
                .filter { results[$0].source == "douban" && results[$0].originalTitle.isEmpty }
                .sorted { a, b in
                    let ra = results[a], rb = results[b]
                    let da = (item.year != nil && ra.year != nil ? abs(item.year! - ra.year!) : 50) + (ra.isTv == wantTv ? 0 : 20)
                    let db = (item.year != nil && rb.year != nil ? abs(item.year! - rb.year!) : 50) + (rb.isTv == wantTv ? 0 : 20)
                    return da < db
                }
                .prefix(2)
            for idx in toVerify {
                await enrichDoubanDetail(&results[idx])
            }
            if !toVerify.isEmpty {
                (best, bestScore, bestSim) = Self.pickBestCandidate(item: item, results: results, consensusKeys: consensusKeys)
            }
        }

        guard var chosen = best, bestScore >= 58 && bestSim >= 0.42 else { return false }

        let searchThumb = chosen.img
        if chosen.source == "douban" && chosen.intro.isEmpty {
            await enrichDoubanDetail(&chosen)
        }
        await applySearchResult(chosen, to: &item, fallbackImg: searchThumb)
        return true
    }

    public func applySearchResult(_ r: MetaSearchResult, to item: inout MediaItem, fallbackImg: String = "") async {
        var localCover = ""
        if !r.img.isEmpty {
            localCover = await downloadCover(id: r.id, urlString: r.img)
        }
        if localCover.isEmpty && !fallbackImg.isEmpty && fallbackImg != r.img {
            localCover = await downloadCover(id: r.id, urlString: fallbackImg)
        }
        item.meta = MediaMeta(
            doubanId: r.id,
            isTv: r.isTv,
            title: r.title,
            originalTitle: r.originalTitle,
            year: r.year ?? item.year,
            rating: r.rating,
            ratingCount: r.ratingCount,
            genres: r.genres,
            countries: r.countries,
            intro: r.intro,
            coverUrl: r.img,
            cover: localCover,
            coverRemote: r.img,
            directors: r.directors,
            actors: r.actors,
            durations: r.durations,
            episodesCount: r.episodesCount,
            detailLoaded: !r.intro.isEmpty,
            source: r.source
        )
        let seasons = Set(item.files.compactMap { $0.season })
        let dispTitle = (item.kind == "tv" && seasons.count >= 2) ? Self.stripSeasonSuffix(r.title) : r.title
        if !dispTitle.isEmpty { item.title = dispTitle }
        else if !r.title.isEmpty { item.title = r.title }
        if let y = r.year { item.year = y }
        if !localCover.isEmpty { item.cover = localCover }
        if !r.img.isEmpty { item.coverRemote = r.img }
        item.updatedAt = JsonHelper.nowMs()
    }

    public func downloadCover(id: String, urlString: String) async -> String {
        guard let url = URL(string: urlString) else { return "" }
        let safeId = id.isEmpty ? AppStore.sha1Short(urlString, 12) : id.replacingOccurrences(of: "/", with: "_")
        let dest = store.coverDir.appendingPathComponent("\(safeId).jpg")
        if let attrs = try? FileManager.default.attributesOfItem(atPath: dest.path),
           let sz = attrs[.size] as? Int64, sz > 2000 {
            return "/covers/\(safeId).jpg"
        }

        var req = URLRequest(url: url)
        req.setValue(QuarkClient.webUA, forHTTPHeaderField: "User-Agent")
        if urlString.contains("douban") {
            req.setValue("https://movie.douban.com/", forHTTPHeaderField: "Referer")
        } else if urlString.contains("pipi.cn") || urlString.contains("meituan") {
            req.setValue("https://m.maoyan.com/", forHTTPHeaderField: "Referer")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode >= 400 { return "" }
            guard data.count > 1500 else { return "" }
            try data.write(to: dest, options: .atomic)
            return "/covers/\(safeId).jpg"
        } catch {
            return ""
        }
    }
}
