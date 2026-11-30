// SPDX-FileCopyrightText: 2026 CabinPlay.org
// SPDX-License-Identifier: AGPL-3.0-only
//
// CarLife 页：与 CarLink 完全独立的一套输出。
//
// 车机当客户端、手机当服务端；画面走 H.264，声音留在手机经蓝牙到车机。
// 这里只负责启动/停止、填车机地址、看状态；日志与 CarLink 那边同规格：
// 右上角橙色入口进二级日志页（上传/清除/导出都有），只记 CarLife 自己
// 的这一套，与 CarLink 的日志互不干扰。

import SwiftUI

struct CarLifeView: View {
    /// 会话由根层（ContentView）持有：它的隐藏显示层要常驻窗口（出画
    /// 判定靠首帧入队），才不会随 tab 切换被摘掉。
    @ObservedObject var session: CarLifeSession
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("cabinplay.carLifeAddress") private var carIP = ""
    // CarLife 自己的参数，和 CarLink 的设置互不影响：默认 720p30（这条
    // 协议的实际能力上限就是 1080p30），实际帧率仍以车机请求为准。
    @AppStorage("cabinplay.carLifeSize") private var sizeTag = "720"
    /// 本页自己的画中画开关；与 Carlink 页的开关互不影响。
    @AppStorage("cabinplay.pip.carLife") private var pipCarLife = true
    @AppStorage("cabinplay.carLifeFPS") private var fps = 30
    // CarLife 自己的一份 Wi-Fi 名字＋密码（与 Carlink 页那份分开存、
    // 分开读，两边各管各的）：本机 CarPlay 启动时要报给系统的是这一份。
    @State private var wifiSSID = ""
    @State private var wifiPassword = ""
    @State private var wifiOpenNetwork = false

    private var videoSize: (Int, Int) {
        switch sizeTag {
        case "1080": return (1920, 1080)
        case "auto":
            let key = "cabinplay.carLifeProvenSize.\(carIP.isEmpty ? "default" : carIP)"
            if UserDefaults.standard.string(forKey: key) == "1920x1080" { return (1920, 1080) }
            return (1280, 720)
        default: return (1280, 720)
        }
    }

    private var startDisabled: Bool { session.running }

    private func stepRow(_ title: String, done: Bool, active: Bool) -> some View {
        HStack(spacing: 8) {
            Image(systemName: done ? "checkmark.circle.fill" : (active ? "circle.dotted" : "circle"))
                .foregroundStyle(done ? Color.green : Color.secondary)
            Text(title)
            Spacer()
            Text(done ? "完成" : (active ? "进行中" : "未开始"))
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    var body: some View {
        Form {
                Section {
                    TextField("Wi-Fi 名称", text: $wifiSSID)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(session.running)
                    SecureField("Wi-Fi 密码", text: $wifiPassword)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(session.running || wifiOpenNetwork)
                    Toggle("这个网络没有密码（开放网络）", isOn: $wifiOpenNetwork)
                        .disabled(session.running)
                    Button("保存名字和密码") {
                        Haptics.tap()
                        let name = wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !name.isEmpty else { return }
                        LocalCarPlaySession.rememberWiFiPairManually(
                            ssid: name, password: wifiPassword,
                            isOpen: wifiOpenNetwork, scope: .carLife)
                    }
                    .disabled(session.running
                        || wifiSSID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                } header: {
                    Text("Wi-Fi 名称和密码（手填）")
                } footer: {
                    Text("本机 CarPlay 启动时要把当前 Wi-Fi 的名字和密码报给系统，画面才连得过来。这是 CarLife 自己的一份，跟 Carlink 那份分开存。一个网络填一次就行。")
                }

                Section("车机") {
                    TextField("车机 IP（可留空，靠 UDP 发现）", text: $carIP)
                        .keyboardType(.decimalPad)
                        .autocorrectionDisabled()
                        .textInputAutocapitalization(.never)
                        .disabled(session.running)
                    Text("无线 CarLife：车机与这台 iPhone 要连到同一个 Wi-Fi。找不到车机时把车机 IP 填上，只发单播通知。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("进度") {
                    stepRow("Wi-Fi 网络", done: session.networkReady, active: session.running)
                    stepRow("监听端口", done: session.listening, active: session.running)
                    stepRow("车机连上", done: session.peerConnected, active: session.running)
                    stepRow("画面在走", done: session.streaming, active: session.running)
                    if session.pausedByCar {
                        Text("车机侧暂停了画面（它会自己恢复）")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if session.keepAliveActive {
                        Text("保活已拉起：回桌面/锁屏也能撑住")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Section("输出") {
                    Picker("分辨率", selection: $sizeTag) {
                        Text("自动（按车记忆）").tag("auto")
                        Text("1280×720").tag("720")
                        Text("1920×1080").tag("1080")
                    }
                    .disabled(session.running)
                    Picker("帧率", selection: $fps) {
                        Text("30 fps").tag(30)
                        Text("60 fps（最多，实际听车机的）").tag(60)
                    }
                    .disabled(session.running)
                    Toggle("画中画保活（CarLife）", isOn: $pipCarLife)
                        .disabled(session.running)
                    HStack {
                        Text("声音")
                        Spacer()
                        Text("本机 → 蓝牙 A2DP")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    // 启动/停止：CarLink「连接车机」同款橙色长条、文字
                    // 居中；弧度照「开始探测」的系统按钮（胶囊形，车主
                    // 2026-11-28 定的）；停止时字仍是白色（同日改定，
                    // 此前定过的红字作废）。
                    Button {
                        Haptics.tap()
                        if session.running {
                            session.stop()
                        } else {
                            let size = videoSize
                            session.start(carIP: carIP, width: size.0, height: size.1, fps: fps)
                        }
                    } label: {
                        Text(session.running ? "停止" : "启动")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(Color.sunsetAccent, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

                    // 开启/关闭 CarPlay：同款长条，只在启动后、车机连上
                    // CarLife 才显示（车主定的）；流程与 CarLink 同款——
                    // 只动本机 CarPlay 会话，CarLife 的连接不断。
                    if session.peerConnected {
                        Button {
                            Haptics.tap()
                            session.toggleCarPlay()
                        } label: {
                            Text(session.carPlayOn ? "关闭 CarPlay" : "开启 CarPlay")
                                .font(.body.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                                .background(Color.sunsetAccent, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    }
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(session.status)
                        if let hint = session.hint {
                            Text(hint)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
        .scrollContentBackground(.hidden)
        .background(Color.pageBackground)
        // 隐藏显示层已上移到 ContentView 根层（切 tab 不被摘掉）。
        // 标题与设置页同款：交给系统导航栏（高度三页齐平，2026-11-28
        // 车主定）；原来多套的一层 NavigationStack 一并去掉（外层
        // ContentView 已有一层）。日志入口在导航栏右上角，样子见
        // LogToolbarLabel。
        .navigationTitle("CarLife")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                NavigationLink {
                    LogView(lines: session.logLines,
                            onClear: { session.clearLog() },
                            uploadTitle: "CabinPlay CarLife 日志",
                            filePrefix: "CabinPlay-CarLife-log")
                        .navigationTitle("日志")
                } label: {
                    LogToolbarLabel()
                }
                .tint(Color.sunsetAccent)
            }
        }
        .onAppear {
            let remembered = LocalCarPlaySession.rememberedInfraSSID(scope: .carLife)
            wifiSSID = remembered
            wifiPassword = LocalCarPlaySession.pairedPassword(for: remembered, scope: .carLife) ?? ""
            wifiOpenNetwork = LocalCarPlaySession.isOpenNetwork(remembered, scope: .carLife)
        }
        .onChange(of: scenePhase) { _, phase in
            // 画中画保活的联动：切后台时推一把让它自动吊起，
            // 回前台收尾（与 CarLink 主页同款，CarLife 原来缺这环）。
            switch phase {
            case .inactive: session.sceneBecameInactive()
            case .active: session.sceneReturnedToForeground()
            default: break
            }
        }
    }
}
