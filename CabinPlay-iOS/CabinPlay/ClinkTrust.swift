// SPDX-FileCopyrightText: 2026 CabinPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
//
// ClinkTrust — 把「已配对」这件事从车机 IP 上解耦。
//
// 背景（12-03 免码复盘）：核心的信任库按 head_unit_id 存 peer 密钥，而
// head_unit_id 就是车机 IP（interfaces.rs：head_unit_ipv4.to_string()）。
// 这台车机每轮热点的地址都在变（实测 192.168.43.101 / .125 / .254），
// 于是每轮都 load_peer_key 不到上一轮的密钥 —— 核心判定「没配对过」，
// 直接走完整配对、必须给配对码。表现就是「明明配对过，每次还要输码」。
//
// 这里的做法不动核心：按车机稳定的身份（蓝牙 deviceId）另存一份密钥，
// 每轮启动前把这份「身份密钥」铺到核心要读的那条 IP 路径上，鉴权成功后
// 再把核心刚写下的密钥回收成身份密钥。核心读写的仍然是 peer-<IP>.key，
// 只是这一层保证换 IP 之后那条路径上也有一份对的密钥。
//
// 文件名与核心一致：peer-<head_unit_id>.key，非字母数字（. 和 - 除外）
// 全部换成下划线（oxp-clink-ios/src/lib.rs 的 peer_path）。身份密钥用
// peer-unit-<deviceId>.key，前缀仍是 peer-，不会被当作异常文件。

import Foundation

enum ClinkTrust {
    /// 与 ContentView 的 clinkStateDirectory 同一目录。
    static func directory() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("CabinPlay/clink", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 核心那边的文件名口径：只留 ASCII 字母数字、`.`、`-`，其余换 `_`。
    static func sanitized(_ text: String) -> String {
        text.map { character in
            if character.isASCII, character.isLetter || character.isNumber
                || character == "." || character == "-" {
                return String(character)
            }
            return "_"
        }.joined()
    }

    static func peerURL(headUnit: String) -> URL {
        directory().appendingPathComponent("peer-\(sanitized(headUnit)).key")
    }

    static func stableURL(unitKey: String) -> URL {
        directory().appendingPathComponent("peer-unit-\(sanitized(unitKey)).key")
    }

    static func hasStable(unitKey: String?) -> Bool {
        guard let unitKey, !unitKey.isEmpty else { return false }
        return FileManager.default.fileExists(atPath: stableURL(unitKey: unitKey).path)
    }

    /// 启动核心前调用：把身份密钥铺到这一轮车机 IP 对应的路径。
    /// 已有同 IP 的密钥就不覆盖（同 IP 复连时核心自己写的那份更新）。
    /// 返回 true 表示这一轮可以不带配对码起跑。
    @discardableResult
    static func restore(headUnit: String, unitKey: String?) -> Bool {
        guard let unitKey, !unitKey.isEmpty else { return false }
        let stable = stableURL(unitKey: unitKey)
        guard let data = try? Data(contentsOf: stable), !data.isEmpty else { return false }
        let peer = peerURL(headUnit: headUnit)
        if let existing = try? Data(contentsOf: peer), existing == data { return true }
        do {
            try data.write(to: peer, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// 鉴权成功后调用（核心已把这一轮的密钥写进 peer-<IP>.key）：
    /// 回收成身份密钥，下一轮换 IP 也能免码。
    @discardableResult
    static func publish(headUnit: String, unitKey: String?) -> Bool {
        guard let unitKey, !unitKey.isEmpty else { return false }
        let peer = peerURL(headUnit: headUnit)
        guard let data = try? Data(contentsOf: peer), !data.isEmpty else { return false }
        let stable = stableURL(unitKey: unitKey)
        do {
            try data.write(to: stable, options: .atomic)
            return true
        } catch {
            return false
        }
    }
}
