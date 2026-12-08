import Foundation
import SwiftUI

public enum IOSTab: String, CaseIterable, Identifiable {
    case home = "首页"
    case library = "片库"
    case cloud = "网盘"
    case settings = "设置"

    public var id: String { rawValue }

    public var icon: String {
        switch self {
        case .home: return "sparkles.tv"
        case .library: return "film.stack"
        case .cloud: return "icloud"
        case .settings: return "gearshape"
        }
    }
}

public struct PlaybackSessionIOS: Identifiable {
    public let id = UUID()
    public let item: MediaItem
    public let file: MediaFile
}

@MainActor
public final class AppStateIOS: ObservableObject {
    public let store: AppStore
    public let quark: QuarkClient
    public let net115: Netdisk115Client
    public let meta: MetadataService
    public let scanner: LibraryScanner

    @Published public var activeTab: IOSTab = .home
    @Published public var library: [MediaItem] = []
    @Published public var progressMap: [String: ItemProgress] = [:]
    @Published public var quarkLoggedIn: Bool = false
    @Published public var net115LoggedIn: Bool = false
    @Published public var user: QuarkUser?
    @Published public var user115: QuarkUser?
    @Published public var scanRoots: [ScanRoot] = []
    @Published public var preferOriginalStream: Bool = false

    @Published public var isScanning: Bool = false
    @Published public var scanProgress: ScanProgress = ScanProgress()
    @Published public var playingSession: PlaybackSessionIOS?
    @Published public var showLoginSheet: Bool = false
    @Published public var loginInitialProvider: String = "quark"
    @Published public var toastMessage: String?

    @Published public var checkingUpdate: Bool = false
    @Published public var updateInfo: AppUpdateInfo?

    private var scanTask: Task<Void, Never>?
    private var toastTask: Task<Void, Never>?

    public var isLoggedIn: Bool { quarkLoggedIn || net115LoggedIn }

    public init() {
        let s = AppStore()
        self.store = s
        self.quark = QuarkClient(store: s)
        self.net115 = Netdisk115Client(store: s)
        self.meta = MetadataService(store: s)
        self.scanner = LibraryScanner(store: s, quark: quark, net115: net115, meta: meta)
        syncFromStore()
        Task { await refreshAccountsSilently() }
    }

    public func syncFromStore() {
        library = store.library
        progressMap = store.progress
        quarkLoggedIn = quark.hasCookie
        net115LoggedIn = net115.hasAuth
        user = store.config.user
        user115 = store.config.user115
        scanRoots = store.config.scanRoots
        preferOriginalStream = store.config.preferOriginalStream
    }

    public func showToast(_ msg: String) {
        toastTask?.cancel()
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            toastMessage = msg
        }
        toastTask = Task {
            try? await Task.sleep(nanoseconds: 2_600_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { toastMessage = nil }
        }
    }

    public func refreshAccountsSilently() async {
        if quark.hasCookie && store.config.user == nil {
            _ = try? await quark.validateAndSave()
        }
        if net115.hasAuth && store.config.user115 == nil {
            _ = try? await net115.validateAndSave()
        }
        syncFromStore()
    }

    public func startScan(customRoots: [ScanRoot]? = nil) {
        guard !isScanning else { return }
        if let cr = customRoots {
            store.config.scanRoots = cr
            store.saveConfig()
            scanRoots = cr
        }
        isScanning = true
        scanProgress = ScanProgress(running: true, phase: "正在连接云端网盘…")
        scanTask = Task {
            do {
                _ = try await scanner.scanAll(
                    onProgress: { prog in
                        Task { @MainActor [weak self] in self?.scanProgress = prog }
                    },
                    onLibraryUpdate: { items in
                        Task { @MainActor [weak self] in self?.library = items }
                    }
                )
                syncFromStore()
                isScanning = false
                showToast("片库同步完成，共 \(library.count) 部作品")
            } catch {
                isScanning = false
                if !Task.isCancelled {
                    showToast("同步失败：\(error.localizedDescription)")
                }
            }
        }
    }

    public func cancelScan() {
        scanTask?.cancel()
        isScanning = false
        showToast("已取消同步")
    }

    public func enrichMissingPosters() {
        guard !isScanning else { return }
        isScanning = true
        scanProgress = ScanProgress(running: true, phase: "正在补全缺失海报…")
        scanTask = Task {
            _ = await scanner.enrichUnmatched(
                onProgress: { prog in
                    Task { @MainActor [weak self] in self?.scanProgress = prog }
                },
                onLibraryUpdate: { items in
                    Task { @MainActor [weak self] in self?.library = items }
                }
            )
            syncFromStore()
            isScanning = false
            showToast("海报补全已完成")
        }
    }

    public func play(item: MediaItem, file: MediaFile? = nil) {
        let target: MediaFile?
        if let f = file {
            target = f
        } else if let prog = progressMap[item.id], !prog.lastFid.isEmpty,
                  let savedFile = item.files.first(where: { $0.fid == prog.lastFid }) {
            target = savedFile
        } else {
            target = item.defaultFile
        }
        guard let finalFile = target else {
            showToast("该作品暂无可播放文件")
            return
        }
        playingSession = PlaybackSessionIOS(item: item, file: finalFile)
    }

    public func launchExternalPlayer(_ player: ExternalIOSPlayer, item: MediaItem, file: MediaFile) {
        showToast("正在解析原画直链并唤起 \(player.rawValue)…")
        Task {
            do {
                let is115 = file.provider.lowercased() == "115"
                let info: PlayStreamInfo?
                if is115 {
                    let pc = file.pickCode.isEmpty ? file.fid : file.pickCode
                    info = try await net115.getPlayStream(pickCode: pc, prefer: "raw")
                } else {
                    info = try await quark.getTranscodeStream(fid: file.fid, prefer: "raw")
                }
                guard let picked = info?.all.first(where: { $0.isOriginal || $0.format.lowercased() == "direct" }) ?? info?.selected else {
                    showToast("无法获取播放地址")
                    return
                }
                let isRaw = picked.isOriginal || picked.format.lowercased() == "direct"
                let ck = is115 ? (picked.cookie.isEmpty ? net115.cookie : picked.cookie) : quark.cookie
                let ua = is115
                    ? (picked.userAgent.isEmpty ? Netdisk115Client.ua115Browser : picked.userAgent)
                    : (picked.userAgent.isEmpty ? QuarkClient.pcClientUA : picked.userAgent)
                let ref = is115
                    ? (picked.referer.isEmpty ? Netdisk115Client.referer115 : picked.referer)
                    : (picked.referer.isEmpty ? "https://pan.quark.cn/" : picked.referer)
                let orig = is115 ? Netdisk115Client.origin115 : "https://pan.quark.cn"
                let title = (item.kind == "tv" && file.episode != nil) ? "\(item.displayTitle) · \(file.episodeLabel)" : item.displayTitle
                let launched = player.launch(
                    remoteUrl: picked.url,
                    title: title,
                    cookie: ck,
                    userAgent: ua,
                    referer: ref,
                    origin: orig,
                    knownSize: picked.size > 0 ? picked.size : file.size,
                    ext: file.ext.isEmpty ? "mkv" : file.ext,
                    isDirectRaw: isRaw
                )
                if !launched {
                    showToast("无法打开 \(player.rawValue)，请确认已安装该应用")
                }
            } catch {
                showToast("获取片源失败：\(error.localizedDescription)")
            }
        }
    }

    public func updateItem(_ updated: MediaItem) {
        if let idx = store.library.firstIndex(where: { $0.id == updated.id }) {
            store.library[idx] = updated
            store.saveLibrary()
            syncFromStore()
        }
    }

    public func setPreferOriginalStream(_ enabled: Bool) {
        store.config.preferOriginalStream = enabled
        store.saveConfig()
        preferOriginalStream = enabled
    }

    public func logoutQuark() {
        quark.clearAuth()
        syncFromStore()
        showToast("已退出夸克网盘")
    }

    public func logout115() {
        net115.clearAuth()
        syncFromStore()
        showToast("已断开 115 网盘")
    }

    public func clearCovers() {
        let files = (try? FileManager.default.contentsOfDirectory(at: store.coverDir, includingPropertiesForKeys: nil)) ?? []
        for u in files { try? FileManager.default.removeItem(at: u) }
        showToast("已清理 \(files.count) 张本地海报缓存")
    }

    public func clearLibrary() {
        store.library = []
        store.saveLibrary()
        syncFromStore()
        showToast("已清空本地片库")
    }

    public func checkUpdate() {
        guard !checkingUpdate else { return }
        checkingUpdate = true
        Task {
            defer { checkingUpdate = false }
            do {
                let info = try await UpdateServiceIOS.checkForUpdate()
                if info.hasUpdate {
                    updateInfo = info
                } else {
                    showToast("当前已是最新版本 (v\(UpdateServiceIOS.currentVersion))")
                }
            } catch {
                showToast("检查更新失败：\(error.localizedDescription)")
            }
        }
    }
}
