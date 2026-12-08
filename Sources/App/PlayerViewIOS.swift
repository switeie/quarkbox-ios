import SwiftUI
import AVKit
import AVFoundation

/// Native iOS / iPadOS Cinema Player built on AVPlayer + VideoToolbox + LocalStreamProxy.
struct PlayerViewIOS: View {
    @EnvironmentObject var app: AppStateIOS
    @Environment(\.dismiss) private var dismiss
    let session: PlaybackSessionIOS

    @State private var currentFile: MediaFile
    @State private var streamInfo: PlayStreamInfo?
    @State private var activeVariant: VideoVariant?
    @State private var player: AVPlayer = AVPlayer()
    @State private var timeObserver: Any?

    @State private var isPlaying: Bool = true
    @State private var currentTime: Double = 0
    @State private var duration: Double = 0
    @State private var isBuffering: Bool = true
    @State private var loadingText: String = "正在解析高清视频流…"
    @State private var errorMsg: String = ""
    @State private var showControls: Bool = true
    @State private var speed: Float = 1.0
    @State private var showStats: Bool = false
    @State private var statsText: String = "读取中…"
    @State private var showQualitySheet: Bool = false
    @State private var showExternalSheet: Bool = false
    @State private var showEpisodesSheet: Bool = false
    @State private var subtitleCues: [SubtitleCue] = []
    @State private var activeSubText: String = ""
    @State private var gestureHint: String = ""
    @State private var lastSaveMs: Int64 = 0

    init(session: PlaybackSessionIOS) {
        self.session = session
        _currentFile = State(initialValue: session.file)
    }

    private var is115: Bool {
        let p = currentFile.provider.isEmpty ? session.item.provider : currentFile.provider
        return p.lowercased() == "115"
    }

    private var displayTitle: String {
        if session.item.kind == "tv", currentFile.episode != nil {
            return "\(session.item.displayTitle) · \(currentFile.episodeLabel)"
        }
        return session.item.displayTitle
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            AVPlayerSurfaceIOS(player: player)
                .ignoresSafeArea()
                .onTapGesture {
                    withAnimation(.easeOut(duration: 0.2)) { showControls.toggle() }
                }
                .gesture(
                    DragGesture(minimumDistance: 24)
                        .onChanged { val in
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if abs(dy) > abs(dx) && val.startLocation.x < UIScreen.main.bounds.width * 0.45 {
                                let delta = Float(-dy / 400.0)
                                let newB = max(0.05, min(1.0, Float(UIScreen.main.brightness) + delta * 0.12))
                                UIScreen.main.brightness = CGFloat(newB)
                                gestureHint = "亮度 \(Int(newB * 100))%"
                            }
                        }
                        .onEnded { val in
                            let dx = val.translation.width
                            let dy = val.translation.height
                            if abs(dx) > abs(dy) && abs(dx) > 45 && duration > 0 {
                                let delta = Double(dx / 5.0)
                                let target = max(0, min(duration, currentTime + delta))
                                seekTo(target)
                                gestureHint = (delta >= 0 ? "快进 " : "快退 ") + "\(Int(abs(delta)))s"
                            }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { gestureHint = "" }
                        }
                )

            // Live external SRT / ASS / VTT subtitle overlay
            if !activeSubText.isEmpty {
                VStack {
                    Spacer()
                    Text(activeSubText)
                        .font(.system(size: 18, weight: .bold))
                        .foregroundColor(.white)
                        .multilineTextAlignment(.center)
                        .shadow(color: .black, radius: 3, x: 0, y: 1)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5)
                        .background(Color.black.opacity(0.45))
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .padding(.horizontal, 24)
                        .padding(.bottom, showControls ? 108 : 28)
                }
                .allowsHitTesting(false)
            }

            // Live Video Info & Bitrate HUD
            if showStats {
                VStack {
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("视频参数与实时码率")
                                    .font(.system(size: 12, weight: .bold))
                                    .foregroundColor(CinemaTheme.amberBright)
                                Spacer()
                                Button { showStats = false } label: {
                                    Image(systemName: "xmark").font(.system(size: 11, weight: .bold)).foregroundColor(CinemaTheme.muted)
                                }
                            }
                            Divider().background(CinemaTheme.line)
                            Text(statsText)
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(CinemaTheme.ivory)
                                .lineSpacing(4)
                        }
                        .padding(12)
                        .frame(maxWidth: 360, alignment: .leading)
                        .background(CinemaTheme.surface.opacity(0.9))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).stroke(CinemaTheme.amber.opacity(0.45), lineWidth: 1))
                        .padding(.top, 64)
                        .padding(.leading, 18)
                        Spacer()
                    }
                    Spacer()
                }
            }

            // Loading / Gesture HUD
            if isBuffering && errorMsg.isEmpty {
                HStack(spacing: 10) {
                    ProgressView().tint(CinemaTheme.amber)
                    Text(loadingText.isEmpty ? "正在缓冲…" : loadingText)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundColor(CinemaTheme.ivory)
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(CinemaTheme.surface.opacity(0.9))
                .clipShape(Capsule())
            } else if !gestureHint.isEmpty {
                Text(gestureHint)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundColor(CinemaTheme.amberBright)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.75))
                    .clipShape(Capsule())
            }

            // Error Overlay
            if !errorMsg.isEmpty {
                VStack(spacing: 12) {
                    Text("播放遇到问题")
                        .font(.system(size: 17, weight: .bold))
                        .foregroundColor(CinemaTheme.ivory)
                    Text(errorMsg)
                        .font(.system(size: 13))
                        .foregroundColor(CinemaTheme.muted)
                        .multilineTextAlignment(.center)
                    HStack(spacing: 12) {
                        Button("重试") { loadFile(currentFile, forceRefresh: true) }
                            .buttonStyle(.borderedProminent).tint(CinemaTheme.amber)
                        Button("外部播放器 (Infuse/VLC)") { showExternalSheet = true }
                            .buttonStyle(.bordered)
                    }
                }
                .padding(22)
                .background(CinemaTheme.surface.opacity(0.95))
                .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
                .padding(24)
            }

            // Controls Overlay
            if showControls {
                VStack {
                    // Top Bar
                    HStack(spacing: 12) {
                        Button {
                            saveProgressNow()
                            player.pause()
                            dismiss()
                        } label: {
                            Image(systemName: "chevron.left")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundColor(.white)
                                .padding(8)
                                .background(Color.black.opacity(0.45))
                                .clipShape(Circle())
                        }

                        Text(displayTitle)
                            .font(.system(size: 15.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                        Spacer()

                        Button {
                            showStats.toggle()
                            if showStats { refreshStats() }
                        } label: {
                            Image(systemName: "info.circle")
                                .foregroundColor(showStats ? CinemaTheme.amberBright : .white)
                                .padding(8)
                        }

                        Button { showExternalSheet = true } label: {
                            Image(systemName: "arrow.up.forward.app")
                                .foregroundColor(CinemaTheme.amberBright)
                                .padding(8)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                    .background(LinearGradient(colors: [Color.black.opacity(0.75), .clear], startPoint: .top, endPoint: .bottom))

                    Spacer()

                    // Bottom Bar
                    VStack(spacing: 10) {
                        HStack(spacing: 10) {
                            Text(JsonHelper.formatTime(currentTime))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(.white)
                            Slider(
                                value: Binding(
                                    get: { duration > 0 ? currentTime : 0 },
                                    set: { seekTo($0) }
                                ),
                                in: 0...max(1, duration)
                            )
                            .tint(CinemaTheme.amber)
                            Text(JsonHelper.formatTime(duration))
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundColor(CinemaTheme.muted)
                        }

                        HStack(spacing: 14) {
                            Button { togglePlayPause() } label: {
                                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundColor(.white)
                            }
                            Button { seekTo(max(0, currentTime - 15)) } label: {
                                Image(systemName: "gobackward.15").foregroundColor(.white)
                            }
                            Button { seekTo(min(duration, currentTime + 15)) } label: {
                                Image(systemName: "goforward.15").foregroundColor(.white)
                            }
                            Spacer()

                            Button {
                                let rates: [Float] = [0.75, 1.0, 1.25, 1.5, 2.0]
                                let idx = rates.firstIndex(where: { abs($0 - speed) < 0.05 }) ?? 1
                                speed = rates[(idx + 1) % rates.count]
                                if isPlaying { player.rate = speed }
                            } label: {
                                pillTag("\(String(format: "%.2g", speed))×")
                            }

                            if session.item.kind == "tv" && session.item.distinctEpisodeCount > 1 {
                                Button { showEpisodesSheet = true } label: { pillTag("选集") }
                            }

                            Button { showQualitySheet = true } label: {
                                pillTag(activeVariant?.shortLabel ?? "画质", accent: true)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                    .background(LinearGradient(colors: [.clear, Color.black.opacity(0.84)], startPoint: .top, endPoint: .bottom))
                }
                .transition(.opacity)
            }
        }
        .statusBarHidden(!showControls)
        .onAppear {
            configureAudioSession()
            loadFile(currentFile, forceRefresh: false)
        }
        .onDisappear {
            saveProgressNow()
            if let obs = timeObserver {
                player.removeTimeObserver(obs)
                timeObserver = nil
            }
            player.pause()
            player.replaceCurrentItem(with: nil)
        }
        .confirmationDialog("清晰度切换", isPresented: $showQualitySheet, titleVisibility: .visible) {
            ForEach(streamInfo?.all ?? [], id: \.url) { v in
                let label = v.isOriginal ? "\(v.displayLabel)（多线程加速 / HDR）" : "\(v.displayLabel)（云端转码）"
                Button(label) { switchVariant(v) }
            }
            Button("取消", role: .cancel) {}
        }
        .confirmationDialog("调起外部播放器（支持 MKV / 杜比视界 P7 / DTS）", isPresented: $showExternalSheet, titleVisibility: .visible) {
            ForEach(ExternalIOSPlayer.allCases) { extP in
                Button(extP.rawValue) {
                    player.pause()
                    app.launchExternalPlayer(extP, item: session.item, file: currentFile)
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showEpisodesSheet) {
            NavigationStack {
                List(session.item.displayFiles(providerFilter: "all")) { f in
                    Button {
                        showEpisodesSheet = false
                        saveProgressNow()
                        currentFile = f
                        loadFile(f, forceRefresh: false)
                    } label: {
                        HStack {
                            Text(f.episodeLabel).foregroundColor(f.fid == currentFile.fid ? CinemaTheme.amberBright : CinemaTheme.ivory)
                            Spacer()
                            if f.fid == currentFile.fid {
                                Image(systemName: "checkmark").foregroundColor(CinemaTheme.amber)
                            }
                        }
                    }
                    .listRowBackground(CinemaTheme.surface)
                }
                .scrollContentBackground(.hidden)
                .background(CinemaTheme.bg.ignoresSafeArea())
                .navigationTitle("选集播放")
                .navigationBarTitleDisplayMode(.inline)
            }
            .presentationDetents([.medium, .large])
        }
    }

    private func pillTag(_ text: String, accent: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 12, weight: .bold))
            .foregroundColor(accent ? CinemaTheme.amberBright : .white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(accent ? CinemaTheme.amberSoft : Color.white.opacity(0.14))
            .clipShape(Capsule())
    }

    private func configureAudioSession() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private func loadFile(_ file: MediaFile, forceRefresh: Bool) {
        isBuffering = true
        errorMsg = ""
        loadingText = is115 ? "正在获取 115 高清视频流…" : "正在获取夸克高清视频流…"
        subtitleCues = []
        activeSubText = ""

        Task {
            do {
                let info: PlayStreamInfo?
                if is115 {
                    let pc = file.pickCode.isEmpty ? file.fid : file.pickCode
                    info = try await app.net115.getPlayStream(pickCode: pc, prefer: "auto", forceRefresh: forceRefresh)
                } else {
                    info = try await app.quark.getTranscodeStream(fid: file.fid, prefer: "auto", forceRefresh: forceRefresh)
                }
                guard let valid = info, let picked = valid.selected else {
                    errorMsg = "无法解析视频播放地址，可尝试使用外部播放器"
                    isBuffering = false
                    return
                }
                streamInfo = valid
                let savedSec = app.store.getFileProgress(itemId: session.item.id, fid: file.fid)?.time ?? 0
                startPlayback(variant: picked, resumeSec: savedSec > 15 ? savedSec : 0)
                loadAutoCloudSubtitle(for: file)
            } catch {
                errorMsg = error.localizedDescription
                isBuffering = false
            }
        }
    }

    private func switchVariant(_ target: VideoVariant) {
        let keepTime = currentTime
        startPlayback(variant: target, resumeSec: keepTime)
    }

    private func startPlayback(variant: VideoVariant, resumeSec: Double) {
        activeVariant = variant
        isBuffering = true
        errorMsg = ""

        let isRaw = variant.isOriginal || variant.format.lowercased() == "direct"
        let ck = is115 ? (variant.cookie.isEmpty ? app.net115.cookie : variant.cookie) : app.quark.cookie
        let ua = is115
            ? (variant.userAgent.isEmpty ? Netdisk115Client.ua115Browser : variant.userAgent)
            : (variant.userAgent.isEmpty ? QuarkClient.pcClientUA : variant.userAgent)
        let ref = is115
            ? (variant.referer.isEmpty ? Netdisk115Client.referer115 : variant.referer)
            : (variant.referer.isEmpty ? "https://pan.quark.cn/" : variant.referer)
        let orig = is115 ? Netdisk115Client.origin115 : "https://pan.quark.cn"

        let playUrlStr: String
        if isRaw, let proxied = LocalStreamProxy.shared.registerStream(
            remoteUrl: variant.url,
            cookie: ck,
            userAgent: ua,
            referer: ref,
            origin: orig,
            knownSize: variant.size > 0 ? variant.size : currentFile.size,
            ext: currentFile.ext.isEmpty ? "mkv" : currentFile.ext
        ) {
            playUrlStr = proxied
        } else {
            playUrlStr = variant.url
        }

        guard let url = URL(string: playUrlStr) else {
            errorMsg = "播放地址无效"
            isBuffering = false
            return
        }

        var headers: [String: String] = ["User-Agent": ua, "Referer": ref]
        if !ck.isEmpty { headers["Cookie"] = ck }
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let item = AVPlayerItem(asset: asset)

        if let obs = timeObserver {
            player.removeTimeObserver(obs)
            timeObserver = nil
        }
        player.replaceCurrentItem(with: item)
        if resumeSec > 2 {
            player.seek(to: CMTime(seconds: resumeSec, preferredTimescale: 600))
        }
        player.play()
        player.rate = speed
        isPlaying = true

        timeObserver = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.35, preferredTimescale: 600), queue: .main) { time in
            let sec = time.seconds
            if sec.isFinite { currentTime = sec }
            if let dur = player.currentItem?.duration.seconds, dur.isFinite, dur > 0 {
                duration = dur
            }
            isBuffering = player.timeControlStatus == .waitingToPlayAtSpecifiedRate
            if !subtitleCues.isEmpty {
                activeSubText = SubtitleParser.activeText(in: subtitleCues, at: currentTime)
            }
            if showStats { refreshStats() }
            let now = JsonHelper.nowMs()
            if now - lastSaveMs >= 5000 && duration > 20 && currentTime > 5 {
                lastSaveMs = now
                saveProgressNow()
            }
        }
    }

    private func loadAutoCloudSubtitle(for file: MediaFile) {
        guard let sub = session.item.subtitles.first else { return }
        Task {
            let localUrl: URL?
            if sub.provider.lowercased() == "115" {
                localUrl = try? await app.net115.downloadSubtitleToLocal(sub)
            } else {
                localUrl = try? await app.quark.downloadSubtitleToLocal(sub)
            }
            if let u = localUrl, let txt = try? String(contentsOf: u, encoding: .utf8) {
                subtitleCues = SubtitleParser.parse(txt, ext: sub.ext)
            }
        }
    }

    private func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
        } else {
            player.play()
            player.rate = speed
            isPlaying = true
        }
    }

    private func seekTo(_ sec: Double) {
        let clamped = max(0, min(duration, sec))
        currentTime = clamped
        player.seek(to: CMTime(seconds: clamped, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func saveProgressNow() {
        guard duration > 15 && currentTime > 3 else { return }
        app.store.saveProgress(itemId: session.item.id, fid: currentFile.fid, time: currentTime, duration: duration)
        app.syncFromStore()
    }

    private func refreshStats() {
        let prov = is115 ? "115网盘" : "夸克网盘"
        let v = activeVariant
        let isRaw = v == nil || v!.isOriginal || v!.format.lowercased() == "direct"
        let streamTag = isRaw ? "\(v?.displayLabel ?? "原画")（多线程加速）" : "\(v?.displayLabel ?? "默认流")（云端转码）"
        let size = player.currentItem?.presentationSize ?? .zero
        let resStr = size.width > 0 ? "\(Int(size.width))×\(Int(size.height))" : "读取中…"
        let ev = player.currentItem?.accessLog()?.events.last
        let obsBps = ev?.indicatedBitrate ?? 0
        let apiBr = v?.bitrate ?? 0
        let normApi = apiBr > 0 ? (apiBr < 100_000 ? Double(apiBr) * 1000.0 : Double(apiBr)) : 0
        let brStr: String
        if obsBps > 1000 {
            brStr = String(format: "%.2f Mbps（实时）", obsBps / 1_000_000.0)
        } else if normApi > 1000 {
            brStr = String(format: "%.2f Mbps（档位）", normApi / 1_000_000.0)
        } else if currentFile.size > 0 && duration > 1 {
            brStr = String(format: "~%.2f Mbps（平均）", (Double(currentFile.size) * 8.0 / duration) / 1_000_000.0)
        } else {
            brStr = "读取中…"
        }
        let pxSpd = isRaw ? LocalStreamProxy.shared.currentSpeedBytesPerSec : 0
        let spdStr = pxSpd > 1024 ? "\(JsonHelper.formatBytes(Int64(pxSpd)))/s" : "正常"
        var lines = [
            "片源通道：\(prov) · \(streamTag)",
            "画面规格：\(resStr)",
            "视频码率：\(brStr)",
            "硬解引擎：Apple VideoToolbox (AVPlayer)",
            "加速拉流：\(spdStr)"
        ]
        if !isRaw {
            lines.append("提示：切「原画直链」享原片高码率，MKV/DTS 可点右上角调起 Infuse/VLC")
        }
        statsText = lines.joined(separator: "\n")
    }
}

struct AVPlayerSurfaceIOS: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let vc = AVPlayerViewController()
        vc.player = player
        vc.showsPlaybackControls = false
        vc.allowsPictureInPicturePlayback = true
        vc.videoGravity = .resizeAspect
        return vc
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== player {
            uiViewController.player = player
        }
    }
}
