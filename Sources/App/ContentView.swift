import Combine
import SwiftUI

// MARK: - 版本号
//
// 每次出包 +1，界面顶栏上直接显示。
// 用处只有一个：**一眼确认手机上跑的是哪一版** ——
// 折腾过一整天「改了没效果」，最后发现是手机里一直装着旧包。

enum AppVersion {
    // ★★★ 2026-11-21（对齐安卓 3.87）：版本号一律从**安装包自己**读真值，
    //   不再写死。写死那套曾经停在 "v30" 停了三个版本 —— 他装完不知道
    //   手机上到底是不是新版，排查「改了没效果」时连版本都确定不了。
    //   Bundle 里这两个值由 project.yml 的 MARKETING_VERSION / CURRENT_PROJECT_VERSION
    //   在打包时写进 Info.plist，跟包永远一致；以后发版只改 project.yml 一处即可。

    /// 展示用短版本，例如 "1.196.0"。
    static let short: String = {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
            ?? (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String)
            ?? "1.0.0"
    }()

    /// 展示用完整标记，例如 "v1.196.0(196)"。
    static let tag: String = "v\(short)(\(build))"

    /// 比大小用的整数 —— 检查更新靠它判「是不是新版」。
    /// ★ 别用字符串比："v9" 会大于 "v94"，越更越显示有新版。
    static let build: Int = {
        if let s = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, let n = Int(s) {
            return n
        }
        return 0
    }()
}

// MARK: - 入口
//
// ★ v36 起，界面本体搬到 `MainHomeView`：按安卓 `activity_main.xml` 摆
//   （顶栏 · 三屏 · 底栏三格）。这个文件只留版本号和灵动岛自测。
//
// ★ 旧的假状态栏 / 三个胶囊 / 底部常驻输入框全部撤掉了：
//   · 假状态栏是「装成主屏幕」那套玩法的残留，安卓没有，撤。
//   · 底部那条输入框他点了没反应（键盘不弹），换成顶上那条能自己聚焦的
//     `TalkSheet`（见 Talk/TalkSheet.swift）。
//   · 诊断面板收进右上角「我」里 —— 首页只留它自己。

struct ContentView: View {
    @ObservedObject private var auth = StillAuth.shared
    /// 手里那张票问过台子了没有 —— 没问过之前别闪一下登录页。
    @State private var checked = false
    /// 启动页播完了没有 —— 每次打开都先播「狸图标 + 狸好！」，播完再按登录态分流。
    @State private var splashDone = false

    var body: some View {
        Group {
            if !splashDone {
                // 每次打开 App 的第一屏：白底 + 狸图标 +「狸好！」，播完由 onDone 分流。
                LiSplashView { splashDone = true }
            } else if !checked {
                // 票据还在恢复（极少出现，通常启动页播完前就好了）先垫一下，不闪登录页。
                ZStack {
                    Cfg.Palette.bg.ignoresSafeArea()
                    ProgressView().tint(Cfg.Palette.faint)
                }
            } else if auth.signedIn {
                MainHomeView()
            } else {
                LoginView()
            }
        }
        .task {
            guard !checked else { return }
            // ★ v96：系统时间被改（或换时区）时，线索一律静默 ——
            //   不然把表往前调一调，冷却期就全废了
            HintClockWatch.装上()
            await auth.restore()
            checked = true
        }
        // ★★★ v94（他原话：「不管我当前在这个APP的任意界面，都弹出来」）：
        //   一批做完的汇报弹窗盖在**整个 App 的最外层**，所以他在哪一页都收得到，
        //   不用跑回制作页去找。
    }
}

// MARK: - 灵动岛自测
//
// 打开 App 就让它上岛露 30 秒。两个用处：
//   · 小组件扩展如果真的起来了，岛上一定看得见 —— 比「去桌面加个组件」省事得多
//   · 顺手就是产品的一部分：你回来了，它听见了
enum IslandProbe {
    static func run() {
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            IslandBridge.shared.enter(roomName: "它在这儿")
            try? await Task.sleep(nanoseconds: 30_000_000_000)
            IslandBridge.shared.leave()
        }
    }
}

// MARK: - 启动页（对齐安卓 DoubaoEntryActivity / 启动流程_狸_雏形.html）
//
// 打开先亮「狸」三猫图标（白底），下方浮出小小的「狸好！」，停留片刻后进 LoginView。
// 时间轴（秒）：0.0–0.2 纯白 · 0.2–0.9 图标淡入 · 0.9–1.35 文字淡入 · 1.35–2.0 停留 · 2.0–2.45 淡出
struct LiSplashView: View {
    var onDone: () -> Void

    @State private var iconOpacity: Double = 0
    @State private var iconScale: CGFloat = 0.94
    @State private var wordOpacity: Double = 0
    @State private var wordY: CGFloat = 6
    @State private var pageOpacity: Double = 1

    private var iconImage: UIImage? {
        guard let url = Bundle.main.url(forResource: "li_splash", withExtension: "png"),
              let img = UIImage(contentsOfFile: url.path) else { return nil }
        return img
    }

    var body: some View {
        GeometryReader { g in
            let size = min(g.size.width * 0.64, 260)
            ZStack {
                Color.white.ignoresSafeArea()
                VStack(spacing: 0) {
                    if let img = iconImage {
                        Image(uiImage: img)
                            .resizable()
                            .scaledToFit()
                            .frame(width: size, height: size)
                            .opacity(iconOpacity)
                            .scaleEffect(iconScale)
                    }
                    Text("狸好！")
                        .font(.system(size: 20, weight: .regular))
                        .foregroundColor(Color(red: 0x11 / 255, green: 0x11 / 255, blue: 0x11 / 255))
                        .tracking(3)
                        .padding(.top, 20)
                        .opacity(wordOpacity)
                        .offset(x: 14, y: wordY)
                }
            }
            .opacity(pageOpacity)
        }
        .task {
            try? await Task.sleep(nanoseconds: 200_000_000)
            withAnimation(.easeInOut(duration: 0.7)) {
                iconOpacity = 1
                iconScale = 1
            }
            try? await Task.sleep(nanoseconds: 700_000_000)
            withAnimation(.easeInOut(duration: 0.45)) {
                wordOpacity = 1
                wordY = 0
            }
            try? await Task.sleep(nanoseconds: 650_000_000)
            withAnimation(.easeInOut(duration: 0.45)) {
                pageOpacity = 0
            }
            try? await Task.sleep(nanoseconds: 450_000_000)
            onDone()
        }
    }
}

#Preview {
    ContentView()
}
