// SPDX-FileCopyrightText: 2026 CabinPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
//
// 构建标记。
//
// 起因：2026-12-02 一天之内连着几次真机日志跑的都是旧包——手机上同时躺着
// 好几个同 bundle id 的 ipa，装的时候点到哪个就是哪个，而「版本 0.1.3(1)」
// 在所有包里长得一模一样，光看它分不出来。结果是改完的代码压根没被验证过，
// 却按旧包的行为下了错误的结论。
//
// 所以：每次改动必须同步改下面的 stamp，它同时进启动横幅和「关于」页，
// 一眼可辨。executableDate 是兜底——即使忘了改 stamp，编译时间也能区分。

import Foundation

enum BuildInfo {
    /// 构建标记：每次改动都要改这一行。
    static let stamp = "12-03 音频回退恢复音乐（101→Opus+PCM）"

    /// 可执行文件的编译时间（CI 出包时间），全用最基础的 Foundation，
    /// 不碰任何带可用性疑问的 API。
    static var executableDate: String {
        guard let name = Bundle.main.infoDictionary?["CFBundleExecutable"] as? String else { return "-" }
        let url = Bundle.main.bundleURL.appendingPathComponent(name)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
              let date = attributes[.modificationDate] as? Date else { return "-" }
        let formatter = DateFormatter()
        formatter.dateFormat = "MM-dd HH:mm"
        return formatter.string(from: date)
    }

    /// 横幅里用的完整标记：stamp + 编译时间。
    static var banner: String { "\(stamp)/编于 \(executableDate)" }
}
