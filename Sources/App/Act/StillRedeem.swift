import Foundation

// MARK: - 激活码兑换（2026-12-21）
//
// 直播抽奖做出来的桌宠会给一串 STILL-XXXX-XXXX-XXXX。
// 在这儿贴进去 → 台子认人（App 票 + 豆包编号）→ 一码锁一个账号 →
// 自动下做好的形象包、设名字、切过去。
//
// ★ 只做「找台子换」这一步；下包走 CatPackStore.install(url:)，
//  建角色/切换走 CatPackStore.use()，都在设置页的兑换表里串起来。

enum StillRedeem {
    struct 结果 {
        let 角色号: String
        let 名字: String
        let 包地址: String
    }

    struct 兑换失败: LocalizedError {
        let 说明: String
        var errorDescription: String? { 说明 }
    }

    static func 兑换(_ code: String) async throws -> 结果 {
        let s = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw 兑换失败(说明: "先贴一串码") }

        var req = URLRequest(url: URL(string: ActLab.base + "/api/redeem")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 30
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.stillStamp()                       // ★ 贴 App 票；台子据此认人
        req.httpBody = try JSONSerialization.data(withJSONObject: ["码": s])

        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw 兑换失败(说明: "服务器回的是 HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        guard o["ok"] as? Bool == true else {
            throw 兑换失败(说明: (o["错误"] as? String) ?? "没换成")
        }
        let cid = (o["角色号"] as? String) ?? ""
        let name = (o["名字"] as? String) ?? ""
        let pack = (o["包地址"] as? String) ?? ""
        guard !cid.isEmpty, !pack.isEmpty else {
            throw 兑换失败(说明: "台子没给全角色信息")
        }
        return 结果(角色号: cid, 名字: name, 包地址: pack)
    }
}
