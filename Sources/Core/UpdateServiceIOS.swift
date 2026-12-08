import Foundation
import UIKit

public struct AppUpdateInfo: Identifiable, Equatable {
    public var id: String { tagName + ":" + latestVersion }
    public let currentVersion: String
    public let latestVersion: String
    public let tagName: String
    public let releaseName: String
    public let releaseNotes: String
    public let htmlUrl: String
    public let assetName: String
    public let assetUrl: String
    public let hasUpdate: Bool
}

public enum UpdateServiceIOS {
    public static let fallbackVersion = "2.0.0"
    public static let repoUrl = "https://github.com/hongyanmo/QuarkBox"
    private static let latestApiUrl = "https://api.github.com/repos/hongyanmo/QuarkBox/releases/latest"

    public static var currentVersion: String {
        if let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String, !v.isEmpty {
            return v
        }
        return fallbackVersion
    }

    public static func checkForUpdate() async throws -> AppUpdateInfo {
        guard let url = URL(string: latestApiUrl) else {
            throw QuarkError.network("更新检查地址无效")
        }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("QuarkBox-iOS/\(currentVersion)", forHTTPHeaderField: "User-Agent")
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let dict = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw QuarkError.network("GitHub 接口返回 HTTP \(status)")
        }

        let tagName = (dict["tag_name"] as? String) ?? ""
        let relName = ((dict["name"] as? String) ?? "").isEmpty ? tagName : ((dict["name"] as? String) ?? tagName)
        let notes = (dict["body"] as? String) ?? ""
        let htmlUrl = ((dict["html_url"] as? String) ?? "").isEmpty ? "\(repoUrl)/releases" : ((dict["html_url"] as? String) ?? "")

        var chosenName = ""
        var chosenUrl = ""
        if let assets = dict["assets"] as? [[String: Any]] {
            for a in assets {
                let n = (a["name"] as? String) ?? ""
                let lo = n.lowercased()
                let u = (a["browser_download_url"] as? String) ?? ""
                if u.isEmpty { continue }
                if lo.hasSuffix(".ipa") {
                    chosenName = n; chosenUrl = u; break
                } else if lo.contains("ios") && lo.hasSuffix(".zip") && chosenUrl.isEmpty {
                    chosenName = n; chosenUrl = u
                }
            }
        }

        let latest = extractVersion(tagName) ?? extractVersion(chosenName) ?? tagName.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
        let hasUpdate = compareSemver(latest, currentVersion) > 0
        return AppUpdateInfo(
            currentVersion: currentVersion,
            latestVersion: latest.isEmpty ? currentVersion : latest,
            tagName: tagName,
            releaseName: relName,
            releaseNotes: notes,
            htmlUrl: htmlUrl,
            assetName: chosenName,
            assetUrl: chosenUrl,
            hasUpdate: hasUpdate
        )
    }

    @MainActor
    public static func openReleasePage(_ urlString: String) {
        if let url = URL(string: urlString) {
            UIApplication.shared.open(url)
        }
    }

    private static func extractVersion(_ s: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "(\\d+\\.\\d+(?:\\.\\d+)?)"),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
              let r = Range(m.range(at: 1), in: s) else { return nil }
        return String(s[r])
    }

    public static func compareSemver(_ a: String, _ b: String) -> Int {
        let pa = a.split(separator: ".").compactMap { Int($0) }
        let pb = b.split(separator: ".").compactMap { Int($0) }
        let n = max(pa.count, pb.count)
        for i in 0..<n {
            let va = i < pa.count ? pa[i] : 0
            let vb = i < pb.count ? pb[i] : 0
            if va != vb { return va > vb ? 1 : -1 }
        }
        return 0
    }
}
