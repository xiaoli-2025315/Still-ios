import Foundation
import ImageIO
import UIKit

// MARK: - 一只猫的动作包
//
// 台子 `GET /api/act/charpack?char=<id>` 给的是一个 zip，里面：
//     act.json                        说明书（有哪些动作、多少帧、fps、脚底在哪）
//     acts/<动作名>/f_<动作名>_0000.webp   透明帧，384×216
//
// ★★★ 为什么不把它解压成一千多个文件
//   实测一只猫 12 条动作 = 1192 个 webp、43MB。解成 1192 个小文件，
//   光文件系统就够呛（写入慢、占两份空间、删的时候更慢）。
//   这里**原样留着那个 zip**，只把「中央目录」读进内存当索引，
//   要哪一帧就 seek 过去读那一段。省空间、省一次全量写入，
//   而且删一只猫 = 删一个文件。
//
// ★★★ 台子的包是 ZIP_STORED（不压缩），所以不用解压算法 —— 读到字节就是 webp。
//   万一以后台子改成 deflate，这里的 `method` 会拒掉并如实报错，
//   不会出现「读出来是乱码、画面全黑、看不出原因」那种情况。
//
// ★ 尺寸与脚底：帧是 384×216。`foot` 是**原始帧里的脚底 y 像素**（两百零几），
//   摆放时要按缩放把它对到地面线上，否则猫会浮起来或者陷进地里。

/// 一只装好的猫。所有读取都在调用方线程上同步做 —— 一帧 34KB，
/// 15fps 推进下每帧有 66ms 预算，直接在用时读就够了，不必再开线程。
final class CatPack {

    // MARK: 说明书里的一条动作

    struct Act: Equatable {
        let name: String
        let display: String
        let frames: Int
        let oneshot: Bool
        let category: String
        let fps: Double
        /// 原始帧里的脚底 y（像素）。0 表示说明书没给。
        let foot: Double
        /// ★ 2026-10-30：身体中心在帧图里的 x（台子抠像时量的）。0 = 没给。
        let cx: Double

        var isPersist: Bool { category == "persist" }
        var isEvent: Bool { category == "event" }
    }

    /// 台子给的角色 id（目录名就是它）
    let id: String
    /// 说明书里的显示名
    let title: String
    let channel: String
    let acts: [Act]

    /// zip 文件
    let zipURL: URL

    /// 动作名 → 这一条的帧表（文件名 → 数据偏移）
    private var index: [String: [String: Entry]] = [:]
    /// 文件名 → 偏移
    private struct Entry { let off: UInt64; let size: UInt64; let method: UInt16 }

    /// 解出来的帧。**必须限量** —— 一帧 331KB，全缓存会吃掉几百兆。
    private let cache = NSCache<NSString, UIImage>()

    // MARK: - 打开

    /// 打开一个已经落到本地的包。说明书读不出来就返回 nil。
    init?(dir: URL) {
        let zip = dir.appendingPathComponent("pack.zip")
        guard FileManager.default.fileExists(atPath: zip.path) else { return nil }
        self.zipURL = zip
        self.id = dir.lastPathComponent

        guard let table = CatPack.readCentralDirectory(zip),
              let manData = table.data(for: "act.json"),
              let man = try? JSONSerialization.jsonObject(with: manData) as? [String: Any]
        else { return nil }

        self.title = (man["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? dir.lastPathComponent
        self.channel = (man["channel"] as? String) ?? "free"

        var list: [Act] = []
        for a in (man["acts"] as? [[String: Any]]) ?? [] {
            guard let n = a["name"] as? String, !n.isEmpty else { continue }
            list.append(Act(
                name: n,
                display: (a["display"] as? String) ?? n,
                frames: (a["frames"] as? NSNumber)?.intValue ?? 0,
                oneshot: ((a["oneshot"] as? NSNumber)?.intValue ?? 0) != 0,
                category: (a["category"] as? String) ?? "",
                fps: (a["fps"] as? NSNumber)?.doubleValue ?? 50,
                foot: (a["foot"] as? NSNumber)?.doubleValue ?? 0,
                cx: (a["cx"] as? NSNumber)?.doubleValue ?? 0))
        }
        guard !list.isEmpty else { return nil }
        self.acts = list

        // 只收这只猫自己的动作目录
        var idx: [String: [String: Entry]] = [:]
        for a in list { idx[a.name] = [:] }
        for (name, e) in table.entries {
            // acts/<动作名>/f_<名字>_<号>.webp
            let parts = name.split(separator: "/")
            guard parts.count == 3, parts[0] == "acts" else { continue }
            let act = String(parts[1])
            guard idx[act] != nil else { continue }
            idx[act]?[String(parts[2])] = e
        }
        self.index = idx

        // 一帧 384×216 → 解码后 331KB。给 24 帧 ≈ 8MB，够来回播一段。
        cache.countLimit = 24
    }

    // MARK: - 查

    func act(_ name: String) -> Act? { acts.first { $0.name == name } }

    /// 按名字找一条 —— 找不到时的回落顺序：
    ///   同名 → sit → 任一条 persist（能一直演的）→ 第一条。
    /// ★ 台子上每只猫不一定十二条全齐（用户原话「他 3 个动作也要播放啊」），
    ///   所以**缺了必须能顶上**，不能让小窗空白。
    /// 坐立那条的名字 —— 所有动作的横向基准都对着它。
    static let sitName = "sit"

    /// ★★★ 2026-10-30：每段动作里猫的**身体中心**在帧图上的 x。
    ///
    /// 为什么需要：每段动作是各自生成的，猫在帧里的水平位置不一样（实测差最多 36px），
    /// 一换动作整只猫就横着跳一下。摆放时按「坐立 − 本动作」平移即可对齐。
    ///
    /// 数值口径：每段均匀取 7 帧，alpha 包围盒中心 x 的中位数（帧宽 384）。
    /// 台子 `act_queue.py` 会把这个数写进 `act.json` 的 `cx`；包里没有才用这张表。
    static func centerX(for name: String) -> Double {
        switch name {
        case "sit":      return 210.5
        case "groom":    return 206.0
        case "hunt1":    return 203.5
        case "hunt2":    return 186.0
        case "sleep":    return 191.0
        case "walk_r":   return 173.0
        case "liedown":  return 205.5
        case "wake":     return 210.0     // 按末帧（起身站定后）
        case "struggle": return 215.0
        case "inhale":   return 209.0
        case "exhale":   return 221.0
        case "turn":     return 191.5
        case "held":     return 211.0
        case "fall":     return 210.0
        default:         return 210.5
        }
    }

    func fallback(for name: String) -> Act? {
        if let a = act(name) { return a }
        if let a = act("sit") { return a }
        if let a = acts.first(where: { $0.isPersist }) { return a }
        return acts.first
    }

    // MARK: - 取帧

    /// 第 i 帧（会按帧数取模，循环用）
    func image(act: Act, index i: Int) -> UIImage? {
        let n = max(1, act.frames)
        let k = ((i % n) + n) % n
        let key = "\(act.name)#\(k)" as NSString
        if let hit = cache.object(forKey: key) { return hit }

        let fname = String(format: "f_%@_%04d.webp", act.name, k)
        guard let e = index[act.name]?[fname],
              let data = read(e),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil)
        else { return nil }

        let img = UIImage(cgImage: cg)
        cache.setObject(img, forKey: key)
        return img
    }

    /// 帧图的原始像素尺寸（用来算缩放）。抽不到就给 384×216 这个已知值。
    var frameSize: CGSize {
        for a in acts {
            if let img = image(act: a, index: 0) { return img.size }
        }
        return CGSize(width: 384, height: 216)
    }

    // MARK: - 读 zip

    private func read(_ e: Entry) -> Data? {
        guard e.method == 0 else { return nil }   // 只认「不压缩」（台子就是这种）
        guard let fh = try? FileHandle(forReadingFrom: zipURL) else { return nil }
        defer { try? fh.close() }
        do {
            try fh.seek(toOffset: e.off)
            guard let head = try fh.read(upToCount: 30), head.count == 30,
                  head.u32(0) == 0x04034b50 else { return nil }
            let nameLen = UInt64(head.u16(26))
            let extraLen = UInt64(head.u16(28))
            try fh.seek(toOffset: e.off + 30 + nameLen + extraLen)
            guard let d = try fh.read(upToCount: Int(e.size)), d.count == Int(e.size) else { return nil }
            return d
        } catch { return nil }
    }

    /// 中央目录 = zip 的索引。从文件尾往前找 EOCD，再顺着条目走一遍。
    private struct DirTable {
        var entries: [String: Entry] = [:]
        var zipURL: URL = URL(fileURLWithPath: "/dev/null")
        func data(for name: String) -> Data? {
            guard let e = entries[name], e.method == 0,
                  let fh = try? FileHandle(forReadingFrom: zipURL) else { return nil }
            defer { try? fh.close() }
            do {
                try fh.seek(toOffset: e.off)
                guard let head = try fh.read(upToCount: 30), head.count == 30 else { return nil }
                let nl = UInt64(head.u16(26)), el = UInt64(head.u16(28))
                try fh.seek(toOffset: e.off + 30 + nl + el)
                return try fh.read(upToCount: Int(e.size))
            } catch { return nil }
        }
    }

    /// 从某个偏移读一段。
    /// ★ `FileHandle.read(from:length:)` 只有 macOS 有，iOS 上没有 ——
    ///   第一版用了它，CI 直接报 "extra arguments at positions #1, #2"。
    ///   iOS 上只能 seek + read(upToCount:)。
    private static func readAt(_ fh: FileHandle, at off: UInt64, len: Int) -> Data? {
        guard len > 0 else { return Data() }
        do {
            try fh.seek(toOffset: off)
            return try fh.read(upToCount: len)
        } catch { return nil }
    }

    private static func readCentralDirectory(_ url: URL) -> DirTable? {
        guard let fh = try? FileHandle(forReadingFrom: url),
              let end = try? fh.seekToEnd() else { return nil }
        defer { try? fh.close() }

        // EOCD 在最后 22 字节起，可能带最多 64KB 注释 —— 往回找签名
        let tailLen: UInt64 = min(end, 66560)
        guard let tail = Self.readAt(fh, at: end - tailLen, len: Int(tailLen)) else { return nil }

        var eocd: Int? = nil
        var i = tail.count - 22
        while i >= 0 {
            if tail.u32(i) == 0x06054b50 { eocd = i; break }
            i -= 1
        }
        guard let e = eocd else { return nil }

        let count = Int(tail.u16(e + 10))
        let cdSize = UInt64(tail.u32(e + 12))
        let cdOff = UInt64(tail.u32(e + 16))
        guard cdOff + cdSize <= end, let cd = Self.readAt(fh, at: cdOff, len: Int(cdSize)) else { return nil }

        var t = DirTable()
        t.zipURL = url
        var p = 0
        for _ in 0..<count {
            guard p + 46 <= cd.count, cd.u32(p) == 0x02014b50 else { break }
            let method = cd.u16(p + 10)
            let comp = UInt64(cd.u32(p + 20))
            let nameLen = Int(cd.u16(p + 28))
            let extraLen = Int(cd.u16(p + 30))
            let cmtLen = Int(cd.u16(p + 32))
            let localOff = UInt64(cd.u32(p + 42))
            guard p + 46 + nameLen <= cd.count else { break }
            let name = String(data: cd.subdata(in: (p + 46)..<(p + 46 + nameLen)), encoding: .utf8) ?? ""
            if !name.isEmpty, method <= 8 {
                t.entries[name] = Entry(off: localOff, size: comp, method: method)
            }
            p += 46 + nameLen + extraLen + cmtLen
        }
        return t.entries.isEmpty ? nil : t
    }
}

// MARK: - 小工具：按小端读字节

private extension Data {
    func u16(_ i: Int) -> UInt16 {
        guard i + 2 <= count else { return 0 }
        return UInt16(self[startIndex + i]) | (UInt16(self[startIndex + i + 1]) << 8)
    }
    func u32(_ i: Int) -> UInt32 {
        guard i + 4 <= count else { return 0 }
        return UInt32(self[startIndex + i])
            | (UInt32(self[startIndex + i + 1]) << 8)
            | (UInt32(self[startIndex + i + 2]) << 16)
            | (UInt32(self[startIndex + i + 3]) << 24)
    }
}

// MARK: - 装到手机上的猫（存哪、正在用哪只）

/// 一只猫的全部本地状态：目录、包、下载进度。
@MainActor
final class CatPackStore: ObservableObject {

    static let shared = CatPackStore()

    /// 下载进度 0…1（不是正在下就是 nil）
    @Published private(set) var progress: Double?
    /// 正在下的是哪只
    @Published private(set) var downloading: String?
    /// 正在用的那只（nil = App 自带那只）
    @Published private(set) var current: CatPack?

    /// ★★★ 2026-10-23：**自带那只也做成包了**。
    ///
    ///   原来它是「猫 + 房间合成在一整段 mp4」里的（Tools/_pip_compose.py 做的），
    ///   画面能看，但「猫」不是一张能移动的图 —— 主页框里抓不起来、也拖不动。
    ///
    ///   现在从 4K 透明原片切一套 384×216 的帧，打成跟台子上一模一样的包
    ///   （Tools/_make_builtin_pack.py → Resources/builtin_pack.zip）。
    ///   ⇒ 自带那只和装来的猫走**同一条渲染路**，抓 / 拖 / 走回中心全都成立。
    ///
    ///   ★ 它**不占 `current`**（`current == nil` 依然表示「用的是自带那只」），
    ///     因为界面上一堆地方拿 `current != nil` 判断「装过猫没有」，别去动那个含义。
    private(set) var builtin: CatPack?

    /// ★ 跟 `CatBrain.builtinId` 是同一个值，只留一份 —— 两处各写一个字符串，
    ///   迟早有一处改了另一处没改，表现是「钥匙存到了另一个名字下，怎么填都不生效」。
    static let builtinId = CatBrain.builtinId

    private static let keyCurrent = "still.catpack.current"
    /// 包更新过没有 —— 比字节数，够用且不用记版本号
    private static let keyBuiltinSize = "still.catpack.builtin.size"

    var root: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("cats", isDirectory: true)
        if !FileManager.default.fileExists(atPath: d.path) {
            try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        return d
    }

    private init() {
        builtin = Self.installBuiltinIfNeeded()
        if let id = UserDefaults.standard.string(forKey: Self.keyCurrent), !id.isEmpty {
            let dir = root.appendingPathComponent(id, isDirectory: true)
            if let p = CatPack(dir: dir) {
                current = p
            } else {
                // ★ 包在、但读不出来（下到一半、被系统清过）——
                //   别让 App 一直用一只读不出来的猫，直接回退到自带的。
                UserDefaults.standard.removeObject(forKey: Self.keyCurrent)
            }
        }
        // 钥匙挂在「现在这只」名下，先把身份告诉脑子那边
        CatBrain.currentCharId = current?.id ?? Self.builtinId
        CatBrain.currentCharTitle = current?.title ?? "自带的那只"
    }

    /// 把包里带的 `builtin_pack.zip` 落到沙盒里，再按普通包打开。
    ///
    /// ★ 为什么先复制、而不是直接从 Bundle 里读 zip：
    ///   `CatPack` 是拿 `FileHandle` 在 zip 上 seek 的，Bundle 里的文件是只读的、
    ///   而且升级时会被系统换掉（读到一半被换会崩）。复制一份到沙盒，代价 8.6MB，
    ///   换来「读的那个文件在 App 活着的时候不会变」。
    /// ★ 为什么比字节数：包换版本时文件大小几乎一定会变，而记版本号要在两处同步，
    ///   迟早忘一个 —— 忘了的表现是「装了新版，猫还是旧的」。
    private static func installBuiltinIfNeeded() -> CatPack? {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("cats", isDirectory: true)
            .appendingPathComponent(builtinId, isDirectory: true)
        let zip = dir.appendingPathComponent("pack.zip")

        // ★ 2026-12-09：老 iOS 把自带那只的包放在 __builtin 目录下。号归一成
        //   builtin 后先把旧包复制过来，存量用户不用重新解压，猫不会变。
        let 旧目录 = docs.appendingPathComponent("cats", isDirectory: true)
            .appendingPathComponent("__builtin", isDirectory: true)
        let 旧包 = 旧目录.appendingPathComponent("pack.zip")
        if !fm.fileExists(atPath: zip.path), fm.fileExists(atPath: 旧包.path) {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.copyItem(at: 旧包, to: zip)
        }

        guard let src = Bundle.main.url(forResource: "builtin_pack", withExtension: "zip") else {
            return nil
        }
        let attrs = try? fm.attributesOfItem(atPath: src.path)
        let srcSize = (attrs?[.size] as? NSNumber)?.intValue ?? 0
        let known = UserDefaults.standard.integer(forKey: keyBuiltinSize)

        if !fm.fileExists(atPath: zip.path) || known != srcSize {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            try? fm.removeItem(at: zip)
            try? fm.copyItem(at: src, to: zip)
            UserDefaults.standard.set(srcSize, forKey: keyBuiltinSize)
        }
        return CatPack(dir: dir)
    }

    func dir(of id: String) -> URL { root.appendingPathComponent(id, isDirectory: true) }

    /// 这只已经在本地了没有
    func isInstalled(_ id: String) -> Bool {
        FileManager.default.fileExists(atPath: dir(of: id).appendingPathComponent("pack.zip").path)
    }

    /// 本地已经打开的包（不再重读 zip 索引）
    func installed(_ id: String) -> CatPack? {
        if let c = current, c.id == id { return c }
        guard isInstalled(id) else { return nil }
        return CatPack(dir: dir(of: id))
    }

    // MARK: - 下

    /// 把这只猫的动作包下下来。
    /// - Returns: 装好、可以马上用的包；失败抛错。
    /// - 已经有了就直接返回，不重复下 43MB。
    func install(charId: String, force: Bool = false) async throws -> CatPack {
        var comp = URLComponents(string: ActLab.base + "/api/act/charpack")!
        comp.queryItems = [URLQueryItem(name: "char", value: charId)]
        return try await install(charId: charId, force: force, url: comp.url!)
    }

    /// ★ 2026-12-21：按指定地址下包。激活码兑换拿到的地址是 /api/redeem/pack，
    ///  不是动作库那个口；落盘位置、坏包校验、切换逻辑跟原来完全一套。
    func install(charId: String, force: Bool = false, url: URL) async throws -> CatPack {
        if !force, let p = installed(charId) { return p }

        let d = dir(of: charId)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)

        progress = 0
        downloading = charId

        defer {
            progress = nil
            downloading = nil
        }

        var req = URLRequest(url: url)
        req.stillStamp()      // ★ 登录制：贴票
        // 43–63MB，给足时间；不要让它 20 秒就放弃
        req.timeoutInterval = 300

        let (tmp, resp) = try await Self.fetchFile(req) { [weak self] f in
            Task { @MainActor in self?.progress = f }
        }
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ActLab.LabError("服务器没给动作画面（HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)）")
        }

        // 先落到临时的，成功了再换上去 —— 中途断网不会留下半个坏包
        let dst = d.appendingPathComponent("pack.zip")
        let part = d.appendingPathComponent("pack.part")
        try? FileManager.default.removeItem(at: part)
        try FileManager.default.moveItem(at: tmp, to: part)
        try? FileManager.default.removeItem(at: dst)
        try FileManager.default.moveItem(at: part, to: dst)

        guard let pack = CatPack(dir: d) else {
            // 包在但读不出来：删掉，别留个坏东西占着 40MB
            try? FileManager.default.removeItem(at: d)
            throw ActLab.LabError("下下来的包读不出来（说明书缺失或格式不对）")
        }
        return pack
    }

    // MARK: - 换

    /// 换到这只。nil = 换回 App 自带那只。
    func use(_ pack: CatPack?) {
        current = pack
        if let p = pack {
            UserDefaults.standard.set(p.id, forKey: Self.keyCurrent)
        } else {
            UserDefaults.standard.removeObject(forKey: Self.keyCurrent)
        }
        // ★ 换猫 = 换人设，钥匙也要换成那一只的（每只猫一把）
        CatBrain.currentCharId = pack?.id ?? Self.builtinId
        CatBrain.currentCharTitle = pack?.title ?? "自带的那只"
        BrainMemory.shared.clear()
        // 换猫 = 画面源变了，帧泵要重新准备底图和动作表
        PiPController.shared?.catSwitched()
    }

    func isCurrent(_ id: String) -> Bool { current?.id == id }

    /// 删掉一只（腾空间）。正在用的那只不许删，调用方先换走。
    ///
    /// ★ 2026-10-24 补一条：**App 自带那只永远不许删**。
    ///   他定的：那只官方毛毡猫是**所有用户都能用、一直都在**的公共猫。
    ///   虽然现在 UI 上没有删它的入口（列表只列台子上的角色），
    ///   但它一旦被删，要下次启动 `installBuiltinIfNeeded()` 才补回来 ——
    ///   中间这一整段会话里「换回自带那只」就是空的。这里直接堵死，最省事。
    func remove(_ id: String) {
        guard id != Self.builtinId else { return }
        guard !isCurrent(id) else { return }
        try? FileManager.default.removeItem(at: dir(of: id))
    }

    /// 本地占了多少
    func usedBytes() -> Int64 {
        var total: Int64 = 0
        if let es = try? FileManager.default.contentsOfDirectory(at: root,
                                                                includingPropertiesForKeys: [.fileSizeKey]) {
            for e in es {
                let f = e.appendingPathComponent("pack.zip")
                if let s = try? FileManager.default.attributesOfItem(atPath: f.path)[.size] as? Int64 {
                    total += s
                }
            }
        }
        return total
    }

    // MARK: - 下载一个文件（带进度）
    //
    // ★ 为什么不用 `URLSession.shared.download(for:)` 那个 async 版：
    //   它拿不到下载进度，40 多兆的东西没有进度条，用户只会以为卡死了。
    //   这里用老的 `downloadTask` + 定时读 `task.progress`，两样都能拿到。
    // ★ 回调给的那个临时文件**一返回就被系统删掉**，必须当场搬走。
    private static func fetchFile(_ req: URLRequest,
                                  onProgress: @escaping (Double) -> Void) async throws -> (URL, URLResponse) {
        try await withCheckedThrowingContinuation { cont in
            let task = URLSession.shared.downloadTask(with: req) { url, resp, err in
                if let err = err { cont.resume(throwing: err); return }
                guard let url, let resp else {
                    cont.resume(throwing: ActLab.LabError("没接到服务器的回话"))
                    return
                }
                let keep = FileManager.default.temporaryDirectory
                    .appendingPathComponent("stillpack-\(UUID().uuidString).part")
                do {
                    try? FileManager.default.removeItem(at: keep)
                    try FileManager.default.moveItem(at: url, to: keep)
                    cont.resume(returning: (keep, resp))
                } catch {
                    cont.resume(throwing: error)
                }
            }
            // 进度轮询：任务一结束自己退出（state 不再是 running）
            Task {
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    if task.state != .running { break }
                    let f = task.progress.fractionCompleted
                    if f > 0 { onProgress(f) }
                }
            }
            task.resume()
        }
    }
}
