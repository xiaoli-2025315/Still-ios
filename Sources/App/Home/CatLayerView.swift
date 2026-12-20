import SwiftUI

// MARK: - 猫这一层
//
// 它不在任何组件里，它浮在整张桌面上。
// 纵深 z 是引擎给的，这里只负责把它翻译成「看起来多远」：
//   缩放 1/(1+2.2z)、空气透视、影子随距离变淡 —— 和 Android v1.23 同一套公式。

struct CatLayerView: View {

    @ObservedObject var engine: PetEngine
    let size: CGSize

    private let baseWidth: CGFloat = 88

    // 微动画开关
    @State private var breathe = false
    @State private var bob = false
    @State private var groomNod = false
    @State private var lookSweep = false
    @State private var crouchTremble = false

    private var depthScale: CGFloat { 1.0 / (1.0 + CGFloat(Cfg.depthK) * engine.z) }
    private var w: CGFloat { baseWidth * depthScale }

    var body: some View {
        let x = engine.pos.x * size.width
        let y = engine.pos.y * size.height

        ZStack(alignment: .bottom) {
            // 影子：越远越淡越小
            Ellipse()
                .fill(.black.opacity(0.16 * (1.0 - Double(engine.z) * 0.72)))
                .frame(width: w * 0.52, height: w * 0.13)
                .blur(radius: 2 + engine.z * 4)

            catBody
        }
        // pos 是脚底中心
        .position(x: x, y: y)
        .animation(.linear(duration: 1.0 / Cfg.tickHz), value: engine.pos)
        .onAppear(perform: startMotions)
        .onChange(of: engine.act) { startMotions() }
    }

    /// 走路的颠簸 和 待着的微动 是两回事，不能叠在一起
    @ViewBuilder
    private var catBody: some View {
        // ★★ 2026-11-05（他定的）：主页框显示**选中的那只**。
        //   画中画用的是包里的帧，跟这只矢量猫无关（查过：CatView 只被主页框和灵动岛用到），
        //   所以这里换成"包里那只"不影响小窗。
        if let pk = CatPackStore.shared.current {
            // ★ 2026-11-22：聊天触发动作——引擎收到台子的动作建议时播那条帧包，
            //   没有建议时照旧默认 sit（引擎自己的闲时循环仍走 act）。
            PackCatView(pack: pk, width: w, actName: engine.外部动作名 ?? "sit")
        } else {
            vectorCat
        }
    }

    /// 原来那只（App 自带、程序画的）—— 没选任何猫时用它兜底
    @ViewBuilder
    private var vectorCat: some View {
        let cat = CatView(pose: pose, width: w)
            .scaleEffect(x: engine.facing >= 0 ? 1 : -1, y: 1, anchor: .center)

        if engine.isWalking {
            cat.modifier(WalkBob(on: engine.isWalking))
        } else {
            cat.modifier(ActMotion(act: engine.act,
                                   breathe: breathe, bob: bob,
                                   groomNod: groomNod, lookSweep: lookSweep,
                                   crouchTremble: crouchTremble))
        }
    }

    private var pose: CatPose {
        if engine.isWalking { return .walk }
        return engine.act.pose
    }

    private func startMotions() {
        breathe = false; bob = false; groomNod = false; lookSweep = false; crouchTremble = false
        withAnimation { breathe = true; bob = true; groomNod = true; lookSweep = true; crouchTremble = true }
    }
}

// MARK: - 每个动作的微动

struct ActMotion: ViewModifier {
    let act: Act
    let breathe: Bool
    let bob: Bool
    let groomNod: Bool
    let lookSweep: Bool
    let crouchTremble: Bool

    func body(content: Content) -> some View {
        switch act {
        case .sleep:
            content
                .scaleEffect(x: 1.0, y: breathe ? 1.022 : 1.0, anchor: .bottom)
                .animation(.easeInOut(duration: 2.9).repeatForever(autoreverses: true), value: breathe)

        case .groom:
            content
                .offset(y: groomNod ? 1.2 : -0.6)
                .rotationEffect(.degrees(groomNod ? 2.2 : -0.8))
                .animation(.easeInOut(duration: 0.72).repeatForever(autoreverses: true), value: groomNod)

        case .stretch:
            content
                .scaleEffect(x: groomNod ? 1.035 : 1.0, y: groomNod ? 0.975 : 1.0, anchor: .bottom)
                .animation(.easeOut(duration: 1.4), value: groomNod)

        case .hunt:
            content
                .scaleEffect(x: crouchTremble ? 1.014 : 1.0, y: crouchTremble ? 0.988 : 1.0, anchor: .bottom)
                .animation(.easeInOut(duration: 0.13).repeatForever(autoreverses: true), value: crouchTremble)

        case .look:
            content
                .rotationEffect(.degrees(lookSweep ? 2.6 : -2.6))
                .animation(.easeInOut(duration: 1.5).repeatForever(autoreverses: true), value: lookSweep)

        case .sit:
            content
                .scaleEffect(x: 1.0, y: breathe ? 1.008 : 1.0, anchor: .bottom)
                .animation(.easeInOut(duration: 3.6).repeatForever(autoreverses: true), value: breathe)
        }
    }
}

// MARK: - 走路时的颠簸（walk 姿势专用，由 isWalking 驱动）

struct WalkBob: ViewModifier {
    let on: Bool
    func body(content: Content) -> some View {
        content
            .offset(y: on ? -2.4 : 0)
            .rotationEffect(.degrees(on ? 1.2 : -1.2))
            .animation(on
                       ? .easeInOut(duration: 0.34).repeatForever(autoreverses: true)
                       : .default, value: on)
    }
}


// MARK: - 用"包里的帧"在主页框里播（选中的那只）
//
// ★ 2026-11-05：主页框以前只画程序画的那只；现在优先画选中的那只的真实帧。
//   每格 20 次/秒，跟动作库里的预览同速，省内存（只缓存最近若干张）。

struct PackCatView: View {

    let pack: CatPack
    let width: CGFloat
    /// ★ 2026-11-09：聊天页浮窗按住要演挣扎。默认还是坐立，
    ///   主页框那个调用点一个字都不用改。包里没这个动作就自动退回坐立。
    var actName: String = "sit"
    /// ★ 玩耍态才创建形变 view：默认 false / nil ⇒ 老调用点照旧走 `Image(uiImage:)`。
    var playBridge: SquishPlayBridge? = nil
    var playEnabled: Bool = false

    @State private var img: UIImage?
    @State private var idx = 0
    @State private var timer: Timer?
    /// 现在播的是「哪一只的哪一段」。换猫 / 换动作才重起，见 start()。
    @State private var playingKey = ""

    /// ★ 2026-12-20(二)：新角色展示轮播——静态首帧停 3 秒 → 从动态池随机挑一个播一遍 → 回静态 → 再随机挑，循环。
    ///   新角色＝包里真有 laugh 段（老包没有）；且只在主页展示位(actName=sit)启用，
    ///   聊天页按住演挣扎(actName 变别的)走老路径，行为不变。
    @State private var segT: Double = 0        // 当前段已播秒数
    @State private var loopPos = 0             // 轮播位置：0=静态首帧 1=当前随机动态段
    @State private var 动态池: [String] = []   // 包里真有的动态段（排掉 sit/事件/退役/整片），以后新动作自动进池
    @State private var 当前动态: String? = nil // 本轮挑中的动态段名
    @State private var 上一个动态: String? = nil
    private var 新角色播放: Bool {
        actName == "sit" && pack.acts.first(where: { $0.name == "laugh" }) != nil
            && pack.acts.first(where: { $0.name == "phone" }) != nil
    }

    private var act: CatPack.Act? {
        pack.acts.first(where: { $0.name == actName })
            ?? pack.acts.first(where: { $0.name == "sit" })
            ?? pack.acts.first
    }

    var body: some View {
        Group {
            if let i = img {
                if playEnabled, let bridge = playBridge {
                    // ★ 玩耍态：逐顶点弹簧形变，img 变了只重画、不重置形变状态。
                    SquishFrameHost(img: i, bridge: bridge, width: width)
                } else {
                    Image(uiImage: i)
                        .resizable()
                        .scaledToFit()
                }
            } else {
                Color.clear
            }
        }
        .frame(width: width)
        .onAppear { start() }
        .onDisappear { stop() }
        // ★★★ 切猫 / 按住演挣扎 / 松手回坐立，都要从第一帧重新起：
        //   不然会接着上一个动作的中段播，看着像抽了一下。
        .onChange(of: pack.id) { start() }
        .onChange(of: actName) { start() }
    }

    /// 新角色轮播：静态首帧(sit 第0帧) → 动态池随机一个 → 回静态，循环。
    private static let 静态停留秒: Double = 3.0

    /// 动态池：包里真有的、可当动态插播的段。排掉 sit（当静态图）/事件动作/退役段/整片。
    /// 以后新做的动作只要在包里，就自动进这个池，不用改代码。
    private func 收动态池() -> [String] {
        let 挡 = ["sit", "inhale", "exhale", "liedown", "wake", "girl10s"]
        return pack.acts.compactMap { a in
            if 挡.contains(a.name) { return nil }
            if a.frames > 200 { return nil }   // 整片约240帧；真实分段都在150帧内
            return a.name
        }
    }

    /// 从动态池随机挑一个；池里不止一个时，尽量不连着挑上一次那个（观感上不像卡住）。
    private func 随机挑动态() -> String? {
        guard !动态池.isEmpty else { return nil }
        var pick = 动态池[Int.random(in: 0..<动态池.count)]
        if 动态池.count > 1, pick == 上一个动态, let i = 动态池.firstIndex(of: pick) {
            pick = 动态池[(i + 1) % 动态池.count]
        }
        上一个动态 = pick
        return pick
    }

    private func start() {
        guard let a = act, a.frames > 0 else { return }
        // ★★★ 换猫看 pack.id、换动作看动作名，两个一起才算「换了一段」。
        //   包里没有 struggle 时（按住 / 松手都退回 sit）key 不变 ⇒ 不重起、不动 idx，
        //   画面不会突然跳回第一帧；那个「抽一下」就是重起造成的。
        let key = pack.id + "#" + a.name + "#" + (新角色播放 ? "新" : "老")
        if playingKey == key, timer != nil { return }
        stop()
        playingKey = key
        idx = 0
        segT = 0
        loopPos = 0
        if 新角色播放 {
            动态池 = 收动态池()
            上一个动态 = nil
            当前动态 = 随机挑动态()          // 先挑好本轮动态，静态停满 3 秒后播
            if let first = pack.acts.first(where: { $0.name == "sit" }) {
                // 静态首帧：直接取 sit 第 0 帧（＝整条视频第 0 帧），停 3 秒。
                img = pack.image(act: first, index: 0)
            }
        } else {
            img = pack.image(act: a, index: 0)   // 老角色：原样从坐立第 0 帧起
        }
        let t = Timer(timeInterval: 1.0 / 20.0, repeats: true) { _ in
            Task { @MainActor in self.tick() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// 每个 20fps tick：新角色走三段轮播，老角色走原来的死循环坐立（一行不改）。
    private func tick() {
        if 新角色播放 {
            tick新角色()
            return
        }
        guard let a = act, a.frames > 0 else { return }
        idx = (idx + 1) % a.frames
        if let f = pack.image(act: a, index: idx) { img = f }
    }

    /// 静态首帧停 3 秒 → 动态池随机挑一个播一遍 → 回静态 → 再随机挑，循环。
    /// 动态段时长用包里真值（frames/fps），不写死；静态段就是固定的 3 秒。
    private func tick新角色() {
        if loopPos == 0 {
            // 静态首帧：整段固定 sit 第 0 帧，停满 3 秒再切走。
            guard let sit = pack.acts.first(where: { $0.name == "sit" }) else {
                loopPos = 0; segT = 0; return
            }
            if segT >= Self.静态停留秒 {
                当前动态 = 随机挑动态()          // 每轮静态后重新随机挑一个动态
                loopPos = 1; segT = 0; idx = 0
                if let d = 当前动态, let a = pack.acts.first(where: { $0.name == d }) {
                    img = pack.image(act: a, index: 0)
                }
            } else {
                segT += 1.0 / 20.0
                img = pack.image(act: sit, index: 0)
            }
            return
        }
        // 动态段：按真实帧率播一遍（帧数/帧率），播完回静态首帧。
        guard let name = 当前动态, let cur = pack.acts.first(where: { $0.name == name }) else {
            loopPos = 0; segT = 0; return
        }
        let 段秒 = cur.fps > 0 ? Double(cur.frames) / cur.fps : Double(cur.frames) / 20.0
        segT += 1.0 / 20.0
        let frame = min(Int(segT * (cur.fps > 0 ? cur.fps : 20.0)), cur.frames - 1)
        if segT >= 段秒 {
            // 播完 → 回静态首帧，停 3 秒；下一轮再随机挑。
            loopPos = 0; segT = 0; idx = 0
            if let sit = pack.acts.first(where: { $0.name == "sit" }) {
                img = pack.image(act: sit, index: 0)
            }
        } else if let f = pack.image(act: cur, index: max(0, frame)) {
            img = f
        }
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        playingKey = ""
    }
}
