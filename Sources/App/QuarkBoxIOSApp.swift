import SwiftUI

@main
public struct QuarkBoxIOSApp: App {
    @StateObject private var app = AppStateIOS()

    public init() {}

    public var body: some Scene {
        WindowGroup {
            RootIOSView()
                .environmentObject(app)
                .preferredColorScheme(.dark)
                .tint(CinemaTheme.amber)
        }
    }
}

struct RootIOSView: View {
    @EnvironmentObject var app: AppStateIOS
    @Environment(\.horizontalSizeClass) private var hSize

    var body: some View {
        ZStack(alignment: .bottom) {
            if hSize == .regular {
                // iPadOS wide cinema sidebar navigation
                NavigationSplitView {
                    List(IOSTab.allCases, selection: Binding(
                        get: { app.activeTab },
                        set: { if let v = $0 { app.activeTab = v } }
                    )) { tab in
                        Label(tab.rawValue, systemImage: tab.icon)
                            .tag(tab)
                    }
                    .navigationTitle("QuarkBox")
                    .scrollContentBackground(.hidden)
                    .background(CinemaTheme.surface)
                } detail: {
                    tabContent(for: app.activeTab)
                }
                .background(CinemaTheme.bg)
            } else {
                // iPhone compact Obsidian TabView
                TabView(selection: $app.activeTab) {
                    ForEach(IOSTab.allCases) { tab in
                        tabContent(for: tab)
                            .tabItem {
                                Label(tab.rawValue, systemImage: tab.icon)
                            }
                            .tag(tab)
                    }
                }
                .tint(CinemaTheme.amber)
            }

            if let msg = app.toastMessage {
                Text(msg)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundColor(CinemaTheme.ivory)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(CinemaTheme.surfaceElevated.opacity(0.95))
                    .clipShape(Capsule())
                    .overlay(Capsule().stroke(CinemaTheme.amber.opacity(0.55), lineWidth: 1))
                    .shadow(color: Color.black.opacity(0.5), radius: 14, y: 6)
                    .padding(.bottom, hSize == .regular ? 28 : 66)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .sheet(isPresented: $app.showLoginSheet) {
            LoginSheetIOS(initialProvider: app.loginInitialProvider)
                .environmentObject(app)
        }
        .fullScreenCover(item: $app.playingSession) { session in
            PlayerViewIOS(session: session)
                .environmentObject(app)
        }
        .alert(item: $app.updateInfo) { info in
            Alert(
                title: Text("发现新版本 v\(info.latestVersion)"),
                message: Text(info.releaseName + "\n\n前往 GitHub Releases 下载最新安装包或源码"),
                primaryButton: .default(Text("前往下载")) {
                    UpdateServiceIOS.openReleasePage(info.htmlUrl)
                },
                secondaryButton: .cancel(Text("暂不更新"))
            )
        }
    }

    @ViewBuilder
    private func tabContent(for tab: IOSTab) -> some View {
        NavigationStack {
            switch tab {
            case .home: HomeViewIOS()
            case .library: LibraryViewIOS()
            case .cloud: CloudBrowserViewIOS()
            case .settings: SettingsViewIOS()
            }
        }
    }
}
