import Foundation

public struct SubtitleCue: Identifiable, Sendable {
    public let id: Int
    public let startSec: Double
    public let endSec: Double
    public let text: String
}

/// Pure Swift SRT / VTT / ASS subtitle parser for iOS/iPadOS live overlay rendering.
public enum SubtitleParser {
    public static func parse(_ rawText: String, ext: String = "srt") -> [SubtitleCue] {
        let cleaned = rawText
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lowerExt = ext.lowercased()
        if lowerExt == "ass" || lowerExt == "ssa" || cleaned.contains("[Events]") {
            return parseAss(cleaned)
        }
        return parseSrtOrVtt(cleaned)
    }

    private static func parseSrtOrVtt(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        let blocks = text.components(separatedBy: "\n\n")
        var idx = 0
        for block in blocks {
            let lines = block.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard let timeLineIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let parts = lines[timeLineIdx].components(separatedBy: "-->")
            guard parts.count >= 2,
                  let start = parseTimestamp(parts[0]),
                  let end = parseTimestamp(parts[1].components(separatedBy: " ").first ?? parts[1]) else { continue }
            let bodyLines = lines[(timeLineIdx + 1)...].map { stripTags($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            if bodyLines.isEmpty { continue }
            idx += 1
            cues.append(SubtitleCue(id: idx, startSec: start, endSec: end, text: bodyLines.joined(separator: "\n")))
        }
        return cues.sorted { $0.startSec < $1.startSec }
    }

    private static func parseAss(_ text: String) -> [SubtitleCue] {
        var cues: [SubtitleCue] = []
        var idx = 0
        for line in text.components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.hasPrefix("Dialogue:") else { continue }
            let payload = String(trimmed.dropFirst("Dialogue:".count))
            // Standard ASS Dialogue: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text (10 fields)
            var fields: [String] = []
            var cur = ""
            for ch in payload {
                if ch == "," && fields.count < 9 {
                    fields.append(cur.trimmingCharacters(in: .whitespaces))
                    cur = ""
                } else {
                    cur.append(ch)
                }
            }
            fields.append(cur)
            guard fields.count >= 10,
                  let start = parseTimestamp(fields[1]),
                  let end = parseTimestamp(fields[2]) else { continue }
            var body = fields[9]
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
            body = stripAssBraces(body).trimmingCharacters(in: .whitespacesAndNewlines)
            if body.isEmpty { continue }
            idx += 1
            cues.append(SubtitleCue(id: idx, startSec: start, endSec: end, text: body))
        }
        return cues.sorted { $0.startSec < $1.startSec }
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let s = raw.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: ",", with: ".")
        let parts = s.split(separator: ":").map(String.init)
        if parts.count == 3,
           let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) {
            return h * 3600.0 + m * 60.0 + sec
        } else if parts.count == 2,
                  let m = Double(parts[0]), let sec = Double(parts[1]) {
            return m * 60.0 + sec
        }
        return nil
    }

    private static func stripTags(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "<[^>]+>") else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    private static func stripAssBraces(_ s: String) -> String {
        guard let re = try? NSRegularExpression(pattern: "\\{[^\\}]*\\}") else { return s }
        return re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
    }

    public static func activeText(in cues: [SubtitleCue], at timeSec: Double, delaySec: Double = 0) -> String {
        guard !cues.isEmpty else { return "" }
        let t = timeSec - delaySec
        // Binary search for fast O(log N) cue lookup at 60fps
        var lo = 0, hi = cues.count - 1
        var hit = -1
        while lo <= hi {
            let mid = (lo + hi) / 2
            if cues[mid].startSec <= t {
                hit = mid
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        guard hit >= 0 else { return "" }
        var texts: [String] = []
        var i = hit
        while i >= 0 && t - cues[i].startSec < 12.0 {
            if t >= cues[i].startSec && t <= cues[i].endSec {
                texts.insert(cues[i].text, at: 0)
            }
            i -= 1
        }
        return texts.joined(separator: "\n")
    }
}
