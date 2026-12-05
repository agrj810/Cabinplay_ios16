// SPDX-FileCopyrightText: 2026 CabinPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
//
// LocalCarPlaySession — 本机 CarPlay 会话编排（整合自 CarWithin 的同机模式）：
// 起 NativeReceiver（7001 端口）→ 监听就绪后 SameDeviceProbe 发布虚拟配件
// 端点走 iAP2 认证/识别 → iPhone 的 CarPlay 栈回连本 App → 媒体帧一路喂
// 本机预览、一路经 LocalCarPlayBridge 推给车机（CarLink）。
//
// 身份用 CabinPlay 自带的那套：包内 certificate.p7b + 转换出的 leaf.cer /
// private.x963，AccessoryIdentity 初始化时自验配对，错了当场报错。
// Wi-Fi 名/密码是 StartSession 时告诉 iOS 的凭据：只有本轮车机会话刚
// 带回的新鲜凭据才许用车机网络名，其余时候用当前网络身份——旧的车机
// DIRECT- 名指向的网络早已消失，拿它启动会把当前 Wi-Fi 顶掉。

import Foundation
import Combine
import CoreLocation

final class LocalCarPlaySession: ObservableObject {
    enum Phase: Equatable {
        case idle
        case starting
        case listening
        case linking
        case negotiating
        case streaming
        case failed(String)

        var text: String {
            switch self {
            case .idle: return "未启动"
            case .starting: return "正在启动…"
            case .listening: return "接收端已就绪，正在发布本机配件…"
            case .linking: return "正在和系统建立 CarPlay 链路…"
            case .negotiating: return "系统已回连，正在协商会话…"
            case .streaming: return "CarPlay 已出画"
            case .failed(let reason): return "启动失败：\(reason)"
            }
        }

        var isFailed: Bool {
            if case .failed = self { return true }
            return false
        }
    }

    /// Wi-Fi 名字—密码存哪一份：CarLink 与 CarLife 两边各管各的
    /// （车主 2026-11-28 定的），键、读取都按这个分开，互不串。
    enum WiFiScope { case carLink, carLife }

    /// 本实例读哪一份 Wi-Fi 存储：默认 CarLink 那份；CarLife 的会话
    /// 建好实例后改成 .carLife。
    var wifiScope: WiFiScope = .carLink

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var controlConnected = false
    /// 本轮会话是否真正连上过（控制连接建立过）：连上那一刻据此落
    /// 「上次会话连上过」标记，stop() 收尾时再冗余落一次
    /// （见 preRotationPending）。
    private var connectedThisSession = false

    /// 上次会话标记（持久化，原名预轮换标记）：会话真正连上（收到
    /// 控制连接）的那一刻就落下——onControlConnected 先清掉上一轮
    /// 的旧标记、再按本次连上重新落；stop() 里保留一处冗余写点。
    /// 落点提前到连上时，是因为用户点断开走的上层路径、杀 App 等
    /// 结束方式都不保证经过 stop()，等收尾才落会漏（ROTATION-
    /// MARKER-DIFF 实锤：1645 轮点断开从未调 stop()，标记永不落）。
    /// 2026-11-26 晚起它不再作轮换依据：RECONNECT-WAIT-DIFF 定案
    /// 回连等待与身份无关（没轮换同样等约 31 秒），轮换改反应式
    /// ——连接开头先用原标识、接续发起后约 35 秒不回连才换（见
    /// ContentView 的熔断）。标记读写点原样保留，只作「上次连上
    /// 过」的记录，不再被任何路径读作触发条件。
    static var preRotationPending: Bool {
        get { UserDefaults.standard.bool(forKey: "cabinplay.preRotateDeviceID") }
        set { UserDefaults.standard.set(newValue, forKey: "cabinplay.preRotateDeviceID") }
    }
    /// 本轮会话启动时绑定的本机地址（入网切网后上层据此判断要不要重开会话）。
    private(set) var boundAddress: String?
    /// 首个画面样本真正送入本机显示层的时刻（「已出画」的判定点，原版口径）。
    @Published private(set) var firstDisplayedAt: Date?

    var onLog: ((String) -> Void)?
    /// 本机预览帧（已在主线程）：喂 VideoDecoder 显示。
    var onPreviewFrame: ((Data, VideoCodec) -> Void)?
    var onPreviewConfig: ((Data, VideoCodec) -> Void)?

    let bridge = LocalCarPlayBridge()

    private let receiver = NativeReceiver()
    private var intentionalStop = false
    private var eventRecoveryAttempts = 0
    private var eventRecoveryWork: DispatchWorkItem?
    private let sameDevice = SameDeviceProbe()
    /// CarWithin 式保活：静音音频循环播放撑住 `audio` 后台模式，让会话
    /// 在回桌面/锁屏后不被系统挂起（实现文件与 CarWithin 原版逐字一致，
    /// CarPlayAudio 侧已有 holdsAudioSession 协调）。会话运行期间生效。
    private let keepAlive = BackgroundKeepAlive()
    @Published private(set) var keepAliveActive = false
    private var identity: AccessoryIdentity?
    private var configuration: ReceiverConfiguration?
    private var startParams: (width: Int, height: Int, fps: Int)?
    /// 本次启动的地址是上层兜底给的（不保证已在网卡上）：beginStart
    /// 校验时放宽「地址须属于本机」一项，靠地址看门狗事后对齐。
    private var startAddressWasOverride = false
    /// 因等定位授权而挂起的本次启动：授权结果回来后自动续启，不让
    /// 用户再点一次。stop() 会把它清掉，清掉后授权回调不再续启。
    private var pendingSSIDStart: (address: String, identity: AccessoryIdentity)?
    private var addressWatch: DispatchWorkItem?
    private var noCallbackHintWork: DispatchWorkItem?
    private var previewSets: VideoParameterSets?

    // MARK: Wi-Fi 凭据（车机热点）与新鲜度

    /// 两份 Wi-Fi 存储的键：CarLink 用原来的键（已存的凭据不能丢）；
    /// CarLife 用带 carlife. 的一套，两边各管各的。
    private static func scopedKey(_ base: String, scope: WiFiScope) -> String {
        scope == .carLink ? "cabinplay.\(base)" : "cabinplay.carlife.\(base)"
    }

    static var savedSSID: String {
        get { UserDefaults.standard.string(forKey: scopedKey("wifiSSID", scope: .carLink)) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: scopedKey("wifiSSID", scope: .carLink)) }
    }
    static var savedPassword: String {
        get { UserDefaults.standard.string(forKey: scopedKey("wifiPassword", scope: .carLink)) ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: scopedKey("wifiPassword", scope: .carLink)) }
    }

    static func savedSSID(scope: WiFiScope) -> String {
        UserDefaults.standard.string(forKey: scopedKey("wifiSSID", scope: scope)) ?? ""
    }
    static func savedPassword(scope: WiFiScope) -> String {
        UserDefaults.standard.string(forKey: scopedKey("wifiPassword", scope: scope)) ?? ""
    }

    /// 本进程的启动标识：凭据只有在本进程内、由本轮车机会话存入时才算
    /// 「新鲜」。App 重启后上轮存的 DIRECT- 名一律过期——车机每轮会话
    /// 现编一个新网络名，旧名指向的网络早已消失，拿它启动本机 CarPlay
    /// 会让系统去连死网络、把当前 Wi-Fi 顶掉（真机实测）。
    private static let processBootID = UUID().uuidString
    private static var credsSavedAt: TimeInterval {
        get { UserDefaults.standard.double(forKey: "cabinplay.wifiCredsSavedAt") }
        set { UserDefaults.standard.set(newValue, forKey: "cabinplay.wifiCredsSavedAt") }
    }
    private static var credsBootID: String {
        get { UserDefaults.standard.string(forKey: "cabinplay.wifiCredsBootID") ?? "" }
        set { UserDefaults.standard.set(newValue, forKey: "cabinplay.wifiCredsBootID") }
    }
    private static var credsFreshFlag: Bool {
        get { UserDefaults.standard.bool(forKey: "cabinplay.wifiCredsFresh") }
        set { UserDefaults.standard.set(newValue, forKey: "cabinplay.wifiCredsFresh") }
    }

    /// 本轮车机会话刚带回的凭据是否还新鲜：本进程存入、且车机会话
    /// 尚未结束（结束时由上层调 invalidateCarCredentials 作废）。
    static var carCredentialsFresh: Bool {
        credsFreshFlag && credsBootID == processBootID && !savedSSID.isEmpty
    }

    /// ServerInfo 带回车机网络凭据时走这里存：打时间戳＋本进程标记，
    /// 并标为新鲜。只有新鲜凭据才许报进本机 CarPlay 的启动配置。
    static func storeCarCredentials(ssid: String, password: String?) {
        savedSSID = ssid
        if let password { savedPassword = password }
        // psk 同时按网络名入成对存储（DIRECT- 名也存）：本轮新鲜凭据档
        // 之外再用到这个名字时（比如 App 重启后手机还连在这个网络上）
        // 能按名查对到密码，不改变新鲜度判据本身。
        if let password, !password.isEmpty {
            storePairedPassword(ssid: ssid, password: password)
        }
        credsSavedAt = Date().timeIntervalSince1970
        credsBootID = processBootID
        credsFreshFlag = true
    }

    /// 车机会话结束（断开/会话终了/入网失败）时作废新鲜标记：存下的
    /// DIRECT- 名从此不许再被本机 CarPlay 启动引用。
    static func invalidateCarCredentials() {
        credsFreshFlag = false
    }

    /// 读到过的「当前基础设施网络」名（非车机临时 DIRECT- 网络）：系统
    /// 读不到当前 SSID 时，用它当本机 CarPlay 的当前网络身份。
    private static var lastInfraSSID: String {
        get { lastInfraSSID(scope: .carLink) }
        set { setLastInfraSSID(newValue, scope: .carLink) }
    }

    static func lastInfraSSID(scope: WiFiScope) -> String {
        UserDefaults.standard.string(forKey: scopedKey("lastInfraSSID", scope: scope)) ?? ""
    }

    static func setLastInfraSSID(_ value: String, scope: WiFiScope) {
        UserDefaults.standard.set(value, forKey: scopedKey("lastInfraSSID", scope: scope))
    }

    /// 页面展示记住的 Wi-Fi 名时读这个。
    static var rememberedInfraSSID: String { lastInfraSSID }
    static func rememberedInfraSSID(scope: WiFiScope) -> String { lastInfraSSID(scope: scope) }

    // MARK: Wi-Fi 名字—密码成对存储（按 SSID 索引，照 CarWithin 成对存取口径）

    /// 按 SSID 索引的密码存储：键是网络名、值是该网络的密码。
    /// StartSession 报给系统的名字和密码必须成对：空密码在协议里等于
    /// 宣称「开放网络」，给 WPA2 的网络配空密码，iOS 会沉默不回连
    /// （真机实证：1457/1510 两轮喂的都是 WDNMD＋空密码，见
    /// STARTSESSION-DIFF）。旧口径里 lastInfraPassword 没有任何能写入
    /// 真实密码的路径、恒为空，就是那两轮卡死的根源，本轮起废除。
    private static var pairedPasswords: [String: String] {
        get { pairedPasswords(scope: .carLink) }
        set { setPairedPasswords(newValue, scope: .carLink) }
    }

    static func pairedPasswords(scope: WiFiScope) -> [String: String] {
        UserDefaults.standard.dictionary(forKey: scopedKey("wifiPasswordsBySSID", scope: scope)) as? [String: String] ?? [:]
    }

    static func setPairedPasswords(_ value: [String: String], scope: WiFiScope) {
        UserDefaults.standard.set(value, forKey: scopedKey("wifiPasswordsBySSID", scope: scope))
    }

    static func pairedPassword(for ssid: String) -> String? {
        pairedPassword(for: ssid, scope: .carLink)
    }

    static func pairedPassword(for ssid: String, scope: WiFiScope) -> String? {
        pairedPasswords(scope: scope)[ssid]
    }

    static func storePairedPassword(ssid: String, password: String) {
        storePairedPassword(ssid: ssid, password: password, scope: .carLink)
    }

    static func storePairedPassword(ssid: String, password: String, scope: WiFiScope) {
        guard !ssid.isEmpty, !password.isEmpty else { return }
        var store = pairedPasswords(scope: scope)
        store[ssid] = password
        setPairedPasswords(store, scope: scope)
    }

    /// 用户在页面上明确标成「无密码（开放网络）」的网络名集合：只有被
    /// 明确标过的网络才许用空密码启动——取不到密码绝不默认当开放网络。
    private static var openNetworkSSIDs: [String] {
        get { openNetworkSSIDs(scope: .carLink) }
        set { setOpenNetworkSSIDs(newValue, scope: .carLink) }
    }

    static func openNetworkSSIDs(scope: WiFiScope) -> [String] {
        UserDefaults.standard.stringArray(forKey: scopedKey("wifiOpenNetworks", scope: scope)) ?? []
    }

    static func setOpenNetworkSSIDs(_ value: [String], scope: WiFiScope) {
        UserDefaults.standard.set(value, forKey: scopedKey("wifiOpenNetworks", scope: scope))
    }

    static func isOpenNetwork(_ ssid: String) -> Bool {
        isOpenNetwork(ssid, scope: .carLink)
    }

    static func isOpenNetwork(_ ssid: String, scope: WiFiScope) -> Bool {
        openNetworkSSIDs(scope: scope).contains(ssid)
    }

    private static func setOpenNetwork(_ ssid: String, _ open: Bool) {
        setOpenNetwork(ssid, open, scope: .carLink)
    }

    private static func setOpenNetwork(_ ssid: String, _ open: Bool, scope: WiFiScope) {
        var list = openNetworkSSIDs(scope: scope)
        if open {
            if !list.contains(ssid) { list.append(ssid) }
        } else {
            list.removeAll { $0 == ssid }
        }
        setOpenNetworkSSIDs(list, scope: scope)
    }

    private static var pairMigrated: Bool {
        get { pairMigrated(scope: .carLink) }
        set { setPairMigrated(newValue, scope: .carLink) }
    }

    static func pairMigrated(scope: WiFiScope) -> Bool {
        UserDefaults.standard.bool(forKey: scopedKey("wifiPairMigrated", scope: scope))
    }

    static func setPairMigrated(_ value: Bool, scope: WiFiScope) {
        UserDefaults.standard.set(value, forKey: scopedKey("wifiPairMigrated", scope: scope))
    }

    /// 一次性迁移种子：旧 savedSSID/savedPassword 里若存着一对真实凭据
    /// （手填表时代的 WDNMD/gb613121），迁入成对存储，老用户不丢已存的
    /// 密码。只跑一次，跑过就打标记。
    private func migrateLegacyPairIfNeeded() {
        guard !Self.pairMigrated(scope: wifiScope) else { return }
        Self.setPairMigrated(true, scope: wifiScope)
        let ssid = Self.savedSSID(scope: wifiScope)
        let password = Self.savedPassword(scope: wifiScope)
        guard !ssid.isEmpty, !password.isEmpty else { return }
        Self.storePairedPassword(ssid: ssid, password: password, scope: wifiScope)
        onLog?("本机 CarPlay：已把以前存下的 Wi-Fi 凭据「\(ssid)」迁入名字—密码成对存储（密码 \(password.count) 位）")
    }

    /// 页面成对兜底保存：名字＋密码一起入成对存储；明确标了无密码就
    /// 清掉该名的密码并记下开放标记。非 DIRECT- 名顺带记为基础设施名。
    static func rememberWiFiPairManually(ssid: String, password: String, isOpen: Bool) {
        rememberWiFiPairManually(ssid: ssid, password: password, isOpen: isOpen, scope: .carLink)
    }

    static func rememberWiFiPairManually(ssid: String, password: String, isOpen: Bool, scope: WiFiScope) {
        if !ssid.hasPrefix("DIRECT-") { setLastInfraSSID(ssid, scope: scope) }
        if isOpen {
            setOpenNetwork(ssid, true, scope: scope)
            var store = pairedPasswords(scope: scope)
            store.removeValue(forKey: ssid)
            setPairedPasswords(store, scope: scope)
        } else {
            setOpenNetwork(ssid, false, scope: scope)
            storePairedPassword(ssid: ssid, password: password, scope: scope)
        }
    }

    /// 页面展示某个网络的密码状态：只说存没存、几位，绝不露原文。
    static func passwordStateText(for ssid: String) -> String {
        passwordStateText(for: ssid, scope: .carLink)
    }

    static func passwordStateText(for ssid: String, scope: WiFiScope) -> String {
        if ssid.isEmpty { return "—" }
        if isOpenNetwork(ssid, scope: scope) { return "已标无密码" }
        if let password = pairedPassword(for: ssid, scope: scope) { return "已存密码（\(password.count) 位）" }
        return "还没存密码"
    }

    /// 提示里「去哪填 Wi-Fi 名字密码」：两边各管各的，指各自页面的卡。
    private var wifiPairLocation: String {
        wifiScope == .carLink
            ? "Carlink 页的「Wi-Fi 名称和密码（手填）」"
            : "本页的「Wi-Fi 名称和密码（手填）」"
    }

    /// pickWiFiIdentity 的结果：选到成对身份／选到名字但缺密码／没名字。
    private enum WiFiIdentityPick {
        case ready(ssid: String, password: String, source: String)
        case missingPassword(ssid: String)
        case none
    }

    /// 选本机 CarPlay 启动时报给系统的 Wi-Fi 身份。名字按可信度排序，
    /// 密码一律从成对存储按名取（新鲜车机凭据档除外，它自带 psk）：
    /// 1. 本轮车机会话刚带回且仍新鲜的凭据（车机流程内重启专用）；
    /// 2. 系统此刻读到的当前网络名（读到顺手记下，非 DIRECT- 才记）；
    /// 3. 上次记下的基础设施网络名；
    /// 4. 此前存下、且不是车机临时 DIRECT- 名的凭据。
    /// 候选里先找第一个存过密码（或被明确标了无密码）的；一个都没有
    /// 密码 → missingPassword，绝不拼空密码硬启；连名字都没有 → none，
    /// 宁可不启动也不拿失效的 DIRECT- 名毒害。
    private func pickWiFiIdentity() -> WiFiIdentityPick {
        migrateLegacyPairIfNeeded()
        // 本轮车机会话带回的新鲜凭据是 CarLink 流程专属的：CarLife
        // 那份存储里没有它，也不许串过来用。
        if wifiScope == .carLink, Self.carCredentialsFresh {
            return .ready(ssid: Self.savedSSID, password: Self.savedPassword,
                          source: "本轮车机会话刚带回的凭据（新鲜）")
        }
        var candidates: [(ssid: String, source: String)] = []
        if let live = UCarNetworkJoiner.currentSSID(), !live.isEmpty {
            if !live.hasPrefix("DIRECT-") { Self.setLastInfraSSID(live, scope: wifiScope) }
            candidates.append((live, "系统读到的当前网络"))
        }
        let remembered = Self.lastInfraSSID(scope: wifiScope)
        if !remembered.isEmpty,
           !candidates.contains(where: { $0.ssid == remembered }) {
            candidates.append((remembered, "上次记下的当前网络（系统此刻读不到 SSID）"))
        }
        let saved = Self.savedSSID(scope: wifiScope)
        if !saved.isEmpty, !saved.hasPrefix("DIRECT-"),
           !candidates.contains(where: { $0.ssid == saved }) {
            candidates.append((saved, "此前存下的网络凭据（非车机临时网络）"))
        }
        for candidate in candidates {
            if let password = Self.pairedPassword(for: candidate.ssid, scope: wifiScope) {
                return .ready(ssid: candidate.ssid, password: password, source: candidate.source)
            }
            if Self.isOpenNetwork(candidate.ssid, scope: wifiScope) {
                return .ready(ssid: candidate.ssid, password: "",
                              source: candidate.source + "（已标无密码）")
            }
        }
        if let first = candidates.first {
            return .missingPassword(ssid: first.ssid)
        }
        return .none
    }

    var isRunning: Bool {
        switch phase {
        case .idle, .failed: return false
        default: return true
        }
    }

    // MARK: 启停

    /// addressOverride：无回连重试重开时上层轮询等过地址仍读不到，
    /// 用流程已知的本机地址兜底启动（见 ContentView 的等地址重开）。
    /// 覆盖地址不保证此刻就在网卡上，所以校验放宽「地址须属于本机」
    /// 这一项；地址真正落稳后，启动期地址看门狗会发现不一致并按真
    /// 地址自动重开对齐，不会长期用错地址跑。
    func start(width: Int, height: Int, fps: Int, addressOverride: String? = nil) {
        guard !isRunning else { return }
        intentionalStop = false
        // 互斥：CarLife 在跑时不再起第二路（同一个本机 CarPlay 会话 + 7001 端口）。
        if OutputCoordinator.carLifeActive, !OutputCoordinator.startingCarLife {
            phase = .failed("CarLife 正在运行")
            onLog?("本机 CarPlay：CarLife 正在运行，先停止 CarLife 再连 CarLink（两路输出互斥）")
            return
        }
        startParams = (width, height, fps)
        bridge.setFPS(Double(fps))
        let loadedIdentity: AccessoryIdentity
        do {
            loadedIdentity = try AccessoryIdentityStore.loadFromBundle()
        } catch {
            phase = .failed("身份材料不可用")
            onLog?("本机 CarPlay：身份加载失败——\(error.localizedDescription)。包内应有 CabinPlay 自带身份转换出的 leaf.cer / private.x963 与 certificate.p7b，配对自验没过就说明转换或文件不对")
            return
        }
        identity = loadedIdentity
        guard let address = addressOverride
                ?? ReceiverConfiguration.wifiIPv4Address()
                ?? LocalNetwork.ipv4Addresses().first else {
            phase = .failed("拿不到本机地址")
            onLog?("本机 CarPlay：拿不到本机 Wi-Fi 地址——先连上车机热点（或任意 Wi-Fi）再启动")
            return
        }
        if let addressOverride {
            startAddressWasOverride = true
            onLog?("本机 CarPlay：用流程已知地址 \(addressOverride) 兜底启动（en0 此刻读不到地址；地址落稳后会话会按真地址自动重开对齐）")
        } else {
            startAddressWasOverride = false
        }
        // Wi-Fi 身份按可信度选（见 pickWiFiIdentity）：只有本轮车机会话
        // 刚带回的新鲜凭据才许用车机 DIRECT- 名；其余情况一律用当前网
        // 络身份，绝不拿失效的旧 DIRECT- 名启动（系统会去连那个早已消
        // 失的网络、把当前 Wi-Fi 顶掉）。名字有了但密码没存过 → 明确
        // 中止（空密码等于谎报开放网络，iOS 会沉默不回连）；连名字都
        // 没有才落到下面的定位授权分流。
        switch pickWiFiIdentity() {
        case .ready(let ssid, let password, let source):
            beginStart(address: address, identity: loadedIdentity,
                       wifi: (ssid, password, source))
        case .missingPassword(let ssid):
            phase = .failed("「\(ssid)」的密码还没存过")
            onLog?("本机 CarPlay：启动中止——「\(ssid)」这个 Wi-Fi 的密码还没存过。去\(wifiPairLocation)把名字和密码成对填一次，以后就能直接启动")
        case .none:
            // 一个可用名字都没有：多半是卡在「读当前网络名」这一步——
            // iOS 没有定位授权时 CNCopy/fetchCurrent 都读不到当前 SSID
            // （真机实证：在家 Wi-Fi 连着也报无名可启）。按授权状态分
            // 流：未决定就先要授权、授权后自动续启；已被拒绝就拒启。
            resolveWiFiIdentityThenStart(address: address, identity: loadedIdentity)
        }
    }

    /// 身份选定后真正拉起接收端（start 直启与授权续启共用）。
    private func beginStart(address: String, identity loadedIdentity: AccessoryIdentity,
                            wifi: (ssid: String, password: String, source: String)) {
        let params = startParams ?? (1280, 720, 30)
        let width = params.width, height = params.height, fps = params.fps
        var config = ReceiverConfiguration(
            name: "CabinPlay",
            address: address,
            ssid: wifi.ssid,
            password: wifi.password,
            deviceID: ReceiverConfiguration.persistentDeviceID())
        config.port = 7001
        config.width = width
        config.height = height
        config.maxFPS = fps
        config.videoCodec = .h264
        // 「汽车」格图标:按上次/这次蓝牙认到的车名自动选车标,认不出
        // 用 CabinPlay 兜底(见 VehicleIcons)。只显示、不接点击操作。
        let vehicleIcon = VehicleIcons.icon(forCarName: UserDefaults.standard.string(forKey: "cabinplay.lastCarName"))
        config.oemIconPNG = vehicleIcon.data
        config.oemIconLabel = vehicleIcon.label
        onLog?("本机 CarPlay：CarPlay 界面「汽车」格图标选了「\(vehicleIcon.matched)」（\(vehicleIcon.data.count) 字节）")
        do {
            try config.validate(requiresLocalAddress: !startAddressWasOverride)
        } catch {
            phase = .failed(error.localizedDescription)
            onLog?("本机 CarPlay：配置没过校验——\(error.localizedDescription)")
            return
        }
        configuration = config
        boundAddress = address
        wireCallbacks()
        phase = .starting
        // 密码只打位数、绝不打原文：下一份日志能直接核对喂给
        // StartSession 的密码非空（空密码卡死就是这么对出来的）。
        let passwordNote = wifi.password.isEmpty ? "无密码（开放网络）" : "密码 \(wifi.password.count) 位"
        onLog?("本机 CarPlay：启动中——本机地址 \(address):7001，画面 \(width)×\(height) @\(fps)，Wi-Fi「\(wifi.ssid)」\(passwordNote)（来源：\(wifi.source)）")
        // 保活不在这里开：它一开就抢先激活音频会话（SoloAmbient），而
        // 今天卡 StartSession 的轮次（14:25/14:31/14:56）全都开了保活、
        // 出画的轮次（13:08/14:20）都没开——时机嫌疑最大。改为首帧送入
        // 显示层（previewDidDisplayFirstFrame）之后才开启。
        // 注：CarWithin 原版是在会话启动前就开的（其源码注释称等退到
        // 后台再开可能抢不到音频会话；保活文件本身与原版逐字一致）。
        // 本版按真机对账故意改晚做一次对照：若复验仍卡 StartSession，
        // 说明不是保活时机的事，再按原版口径改回。
        keepAlive.onLog = { [weak self] in self?.onLog?("本机 CarPlay：\($0)") }
        receiver.start(configuration: config, identity: loadedIdentity)
        watchStartupAddress(expected: address)
        scheduleNoCallbackHint()
    }

    /// 可信度链一个可用 Wi-Fi 名都没选出来时的分流处理：
    /// - 未决定：先打一句大白话说明，再请求定位授权；授权通过后立刻
    ///   fetchCurrent 读名、记下（非 DIRECT- 才记），自动续启本次启动，
    ///   不让用户再点一次；
    /// - 已拒绝/受限制：用一句话说清原因拒启，并指路手填兜底；
    /// - 已授权却仍读不到：保留原拒启口径（多半是真没连 Wi-Fi）。
    private func resolveWiFiIdentityThenStart(address: String, identity loadedIdentity: AccessoryIdentity) {
        switch WiFiNameAccess.authorizationStatus {
        case .notDetermined:
            pendingSSIDStart = (address, loadedIdentity)
            phase = .starting
            onLog?("本机 CarPlay：读不到当前 Wi-Fi 的名字——iOS 规定读这个名字要先拿到定位权限。接下来系统会弹框问你，这个权限只用来读当前连着的 Wi-Fi 叫什么名字，不记录你的位置。点「允许」后会自动继续启动，不用再点一次")
            WiFiNameAccess.shared.requestAuthorization { [weak self] status in
                self?.handleAuthorizationResult(status)
            }
        case .denied, .restricted:
            phase = .failed("没拿到定位授权，读不到当前 Wi-Fi 的名字")
            onLog?("本机 CarPlay：启动中止——定位授权没开，读不到当前 Wi-Fi 的名字。可以去系统设置给 CabinPlay 开定位权限，或在\(wifiPairLocation)把当前 Wi-Fi 的名称和密码成对填一次，填了就能启动")
        default:
            phase = .failed("没有可用的 Wi-Fi 名称")
            onLog?("本机 CarPlay：启动中止——定位授权已拿到，但当前网络名还是读不到，存下的又只有已失效的车机临时网络名。先连上一个 Wi-Fi，或在\(wifiPairLocation)把当前 Wi-Fi 的名称和密码成对填一次")
        }
    }

    /// 定位授权结果回来：通过就读名续启，没通过就说人话拒启。
    /// 期间用户若已点停（pendingSSIDStart 被 stop 清掉），不再续启。
    private func handleAuthorizationResult(_ status: CLAuthorizationStatus) {
        guard pendingSSIDStart != nil else { return }
        switch status {
        case .authorizedWhenInUse, .authorizedAlways:
            onLog?("本机 CarPlay：定位授权已允许，正在读当前 Wi-Fi 的名字…")
            WiFiNameAccess.fetchCurrentSSID { [weak self] fetched in
                guard let self, let pending = self.pendingSSIDStart else { return }
                self.pendingSSIDStart = nil
                if let fetched {
                    self.onLog?("本机 CarPlay：读到当前 Wi-Fi 名「\(fetched)」")
                    if !fetched.hasPrefix("DIRECT-") {
                        Self.setLastInfraSSID(fetched, scope: self.wifiScope)
                    }
                } else {
                    self.onLog?("本机 CarPlay：授权拿到了，但 fetchCurrent 还是没读到当前 Wi-Fi 名（可能暂时没连上 Wi-Fi）")
                }
                // 读到名只是第一步：密码必须从成对存储按名取，取不到就
                // 明确中止——旧口径在这里拼空密码硬启，正是卡死来源。
                switch self.pickWiFiIdentity() {
                case .ready(let ssid, let password, let source):
                    self.beginStart(address: pending.address, identity: pending.identity,
                                    wifi: (ssid, password, source))
                case .missingPassword(let ssid):
                    self.phase = .failed("「\(ssid)」的密码还没存过")
                    self.onLog?("本机 CarPlay：启动中止——名字读到了（「\(ssid)」），但这个 Wi-Fi 的密码还没存过。去\(wifiPairLocation)把名字和密码成对填一次，以后就能直接启动")
                case .none:
                    self.phase = .failed("没有可用的 Wi-Fi 名称")
                    self.onLog?("本机 CarPlay：启动中止——授权后仍读不到当前 Wi-Fi 名，也没有别的可用名字。在\(wifiPairLocation)把当前 Wi-Fi 的名称和密码成对填一次就能启动")
                }
            }
        default:
            pendingSSIDStart = nil
            phase = .failed("没拿到定位授权，读不到当前 Wi-Fi 的名字")
            onLog?("本机 CarPlay：定位授权没给，读不到当前 Wi-Fi 的名字，本次启动中止。可以去系统设置给 CabinPlay 开定位权限，或在\(wifiPairLocation)把当前 Wi-Fi 的名称和密码成对填一次，填了就能启动")
        }
    }

    /// 所有停止路径统一走这里并打明原因，别再出现无原因的「已停止」。
    func stop(reason: String = "用户手动停止") {
        intentionalStop = true
        eventRecoveryWork?.cancel()
        eventRecoveryWork = nil
        // 预轮换标记的冗余写点：标记在连上时已经落下（onControl
        // Connected），这里对真正连上过的会话再落一次兜底。
        if connectedThisSession {
            Self.preRotationPending = true
        }
        connectedThisSession = false
        pendingSSIDStart = nil
        addressWatch?.cancel()
        addressWatch = nil
        noCallbackHintWork?.cancel()
        noCallbackHintWork = nil
        sameDevice.stop()
        receiver.stop()
        keepAlive.stop()
        keepAliveActive = false
        phase = .idle
        controlConnected = false
        boundAddress = nil
        firstDisplayedAt = nil
        previewSets = nil
        onLog?("本机 CarPlay：已停止（原因：\(reason)）")
    }

    /// 出画前事件通道被 iPhone 关闭（forceKeyFrame 早发/会话状态机没稳）
    /// 时，自动把本机 CarPlay 会话重开一次——等价于用户手动关/开
    /// CarPlay。10:19 那轮就是这样卡了 19 秒、车机一直停在等待画面。
    private func scheduleEventChannelRecovery() {
        guard eventRecoveryAttempts < 2 else {
            onLog?("本机 CarPlay：事件通道反复被关闭，已自动重开 \(eventRecoveryAttempts) 次仍失败，不再重试")
            return
        }
        eventRecoveryAttempts += 1
        let params = startParams ?? (1280, 720, 30)
        let attempt = eventRecoveryAttempts
        onLog?("本机 CarPlay：出画前事件通道被关闭，1 秒后自动重开本机会话（第 \(attempt)/2 次）")
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, !self.intentionalStop else { return }
            self.stop(reason: "事件通道被关闭，自动重开（第 \(attempt)/2 次）")
            self.intentionalStop = false
            self.start(width: params.width, height: params.height, fps: params.fps)
        }
        eventRecoveryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
    }

    /// 启动期间 Wi-Fi 地址变了（切网/热点重连）就用新地址自动重开一次会话。
    private func watchStartupAddress(expected: String) {
        addressWatch?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, !self.controlConnected else { return }
            let now = ReceiverConfiguration.wifiIPv4Address()
            if let now, now != expected {
                self.onLog?("本机 CarPlay：因地址变化重开：旧 \(expected) → 新 \(now)（启动期间切了网络）")
                let params = self.startParams ?? (1280, 720, 30)
                self.sameDevice.stop()
                self.receiver.stop()
                self.phase = .idle
                self.start(width: params.width, height: params.height, fps: params.fps)
                return
            }
            self.watchStartupAddress(expected: expected)
        }
        addressWatch = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: item)
    }

    private func wireCallbacks() {
        receiver.onLog = { [weak self] in self?.onLog?("本机 CarPlay：\($0)") }
        sameDevice.onLog = { [weak self] in self?.onLog?("本机 CarPlay：\($0)") }
        bridge.onLog = { [weak self] in self?.onLog?($0) }
        receiver.onListening = { [weak self] port in
            guard let self, var config = self.configuration, let identity = self.identity else { return }
            config.port = port
            self.configuration = config
            self.phase = .linking
            self.onLog?("本机 CarPlay：接收端已在 \(port) 端口就绪，开始发布本机配件端点")
            self.sameDevice.start(configuration: config, identity: identity)
        }
        sameDevice.onFinished = { [weak self] message in
            guard let self else { return }
            if self.isRunning {
                self.phase = .failed(message)
            }
        }
        receiver.onControlConnected = { [weak self] in
            guard let self else { return }
            self.controlConnected = true
            self.connectedThisSession = true
            // 预轮换标记当场落：先清上一轮的旧标记，再按本次连上重新
            // 落——不等会话结束，因为断开/杀 App 等结束路径不保证经
            // 过 stop()（见 preRotationPending 的注释）。此刻起这轮会
            // 话无论怎么收场，下次连接都会先换新设备标识。
            Self.preRotationPending = false
            Self.preRotationPending = true
            self.onLog?("本机 CarPlay：已记住：下次连接先换新设备标识（这次会话已连上，标记先落好，免得结束时没走正常收尾又漏掉）")
            self.phase = .negotiating
            self.sameDevice.didConnectControl()
        }
        receiver.onFailure = { [weak self] in
            guard let self, self.isRunning else { return }
            self.phase = .failed("接收端失败，原因看日志")
        }
        receiver.onEventChannelClosed = { [weak self] in
            guard let self, self.isRunning, !self.intentionalStop else { return }
            // 正常播放中事件通道被关，画面还能靠已建好的视频流撑一会儿，
            // 但触控/命令已经废了；这里只在「车机还没拿到画面」时自动
            // 重开，避免听歌途中因为一次通道抖动把会话整个打断。
            guard !self.bridge.carHasPicture else { return }
            self.scheduleEventChannelRecovery()
        }
        receiver.onCarUIRequested = { [weak self] in
            self?.onLog?("本机 CarPlay：用户点了 CarPlay 主屏上的车按钮（requestUI）")
        }
        receiver.onVideoAccessUnit = { [weak self] data, codec in
            guard let self else { return }
            // 注意：收到 AU 不等于出画（32 字节的配置包也走这里）。「已出画」
            // 改由预览显示层首帧 enqueue 成功后经 previewDidDisplayFirstFrame 置位。
            self.bridge.append(data, codec: codec)
        }
        receiver.onEncodedAudio = { [weak self] stream, samples, stamp, format in
            self?.bridge.appendAudio(stream: stream, samples: samples,
                                     hostMicros: stamp, format: format)
        }
        receiver.onVideo = { [weak self] data, codec in
            guard let self else { return }
            // 本机预览：逐帧吸收参数集，凑齐/变化时先给解码器配置，再喂帧。
            var sets = (self.previewSets?.codec == codec)
                ? (self.previewSets ?? VideoParameterSets(codec: codec))
                : VideoParameterSets(codec: codec)
            var changed = false
            if let units = try? AnnexB.units(in: data) {
                for unit in units where sets.absorb(unit) { changed = true }
            }
            self.previewSets = sets
            if changed, sets.isComplete,
               let record = try? sets.decoderConfigurationRecord() {
                self.onPreviewConfig?(record, codec)
            }
            self.onPreviewFrame?(data, codec)
        }
    }

    // MARK: 触摸/按键回送（车机 → 本机 CarPlay 会话）

    func touchesFromCarLink(pressed: Bool, x: Double, y: Double) {
        if pressed {
            receiver.touches(source: "carlink", [TouchPoint(id: 0, x: x, y: y)])
        } else {
            receiver.touches(source: "carlink", [])
        }
    }

    /// CarLife 的触控：车机给的是一组归一化（0…1）触点，原样转给本机会话。
    func touchesFromCarLife(_ points: [TouchPoint]) {
        receiver.touches(source: "carlife", points)
    }

    /// clink 按键码（oxp-core KeyCode）：0 主页 1 返回 2 选择 3 旋钮左 4 旋钮右
    /// 7 播放暂停 8 下一首 9 上一首 10 语音；按下时才发（press 内部自带抬起）。
    func keyFromCarLink(code: UInt32, down: Bool) {
        guard down else { return }
        let control: CarPlayControl?
        switch code {
        // oxp-core KeyCode（车机 UIBC 键）
        case 0: control = .home
        case 1: control = .back
        case 2: control = .select
        case 3: control = .knobPrevious
        case 4: control = .knobNext
        case 7: control = .playPause
        case 8: control = .next
        case 9: control = .previous
        case 10: control = .siri
        // Android keycode（部分车机直接透传 AOSP 键值；3/4 与 oxp 键冲突，不重映射）
        case 19, 21: control = .knobPrevious
        case 20, 22: control = .knobNext
        case 23, 66: control = .select
        case 79: control = .hookSwitch
        case 85, 126, 127: control = .playPause
        case 87: control = .next
        case 88: control = .previous
        case 219, 231: control = .siri
        default: control = nil
        }
        if let control {
            onLog?("车机按键：键码 \(code) → \(control.title)")
            receiver.press(control)
        } else {
            onLog?("车机按键：收到键码 \(code)，暂时没有对应的 CarPlay 动作，先记下")
        }
    }

    /// 车机媒体键（蓝牙 AVRCP / MPRemoteCommand）转给 CarPlay 的媒体 HID。
    /// 车机音响的播放/暂停/上一曲/下一曲走蓝牙媒体命令，进不了 CarLink 的
    /// UIBC 通道；没挂 MPRemoteCommandCenter 时这些命令落到空实现，车机
    /// 按键就等于没反应。
    func pressRemote(_ control: CarPlayControl) {
        receiver.press(control)
    }

    /// 预览显示层把首个画面样本真正 enqueue 成功后由 ContentView 回调：
    /// 到这一步才置「已出画」（原版口径——首帧送入显示层才算，收到 AU 不算）。
    func previewDidDisplayFirstFrame() {
        guard isRunning, firstDisplayedAt == nil else { return }
        firstDisplayedAt = Date()
        phase = .streaming
        onLog?("本机 CarPlay：首帧已送入显示层，画面开始流动")
        // 会话出画后才开启后台保活（时机定案见 beginStart 的注释）：
        // 静音音频不再抢在 StartSession 之前激活音频会话。开启失败只
        // 记日志（keepAlive.start 内部会打），不影响会话本身。
        if !keepAliveActive {
            keepAliveActive = keepAlive.start()
            onLog?("本机 CarPlay：会话出画后开启后台保活（回桌面/锁屏靠它撑住会话）")
        }
    }

    /// StartSession 发出后久等不到系统回连时打一行大白话提示（0x4301
    /// 约每 3 秒重发一次，15 秒没回连就是重发 ≥4 次）：只提示、不停
    /// 会话——残留会话卡住时重启手机通常能清掉，它自己接上也会继续。
    private func scheduleNoCallbackHint() {
        noCallbackHintWork?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.isRunning, !self.controlConnected else { return }
            self.onLog?("本机 CarPlay：系统 CarPlay 一直没回连——今天连失败多次时系统里可能卡了残留会话，重启手机后再试通常能恢复（会话没停，它自己接上会继续走）")
        }
        noCallbackHintWork = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: item)
    }

    /// 预览显示层解码失败恢复时请求关键帧（接收端内部有节流与多次重试）。
    func previewNeedsKeyFrame(reason: String) {
        receiver.requestKeyFrame(reason: "本机预览恢复：\(reason)")
    }

    /// CarLink 进入出画时由 ContentView 调用：桥补配置 + 请求关键帧。
    func carLinkPlayingChanged(_ playing: Bool) {
        bridge.setClinkPlaying(playing) { [weak self] in
            self?.receiver.requestKeyFrame(reason: "CarLink 进入出画")
        }
    }
}
