// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation
import AVFoundation
import CryptoKit
#if os(iOS)
import CallKit
#endif
import Darwin
import Network

private final class AudioDatagramPort {
    let port: UInt16
    private var source: DispatchSourceRead?
    var onPacket: ((Data) -> Void)?
    init(queue: DispatchQueue, peerAddress: String) throws {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var receiveBuffer: Int32 = 512 * 1024
        setsockopt(fd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, socklen_t(MemoryLayout<Int32>.size))
        var allowed = in_addr()
        guard inet_pton(AF_INET, peerAddress, &allowed) == 1 else { close(fd); throw ProtocolError.malformed(CWL("音频对端地址")) }
        var address = sockaddr_in(); address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); address.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { close(fd); throw POSIXError(.EIO) }
        var count = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &count) } }
        guard named == 0 else { close(fd); throw POSIXError(.EIO) }
        port = UInt16(bigEndian: address.sin_port)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue); self.source = source
        source.setEventHandler { [weak self] in
            guard let self else { return }
            // Bound the work per dispatch so media cannot starve control traffic.
            var bytes = [UInt8](repeating: 0, count: 65536)
            for _ in 0..<32 {
                var peer = sockaddr_in(); var size = socklen_t(MemoryLayout<sockaddr_in>.size)
                let length = withUnsafeMutablePointer(to: &peer) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &bytes, 65536, 0, $0, &size) } }
                guard length > 0 else { break }
                guard peer.sin_addr.s_addr == allowed.s_addr else { continue }
                self.onPacket?(Data(bytes.prefix(length)))
            }
        }
        source.setCancelHandler { close(fd) }; source.resume()
    }
    func stop() { source?.cancel(); source = nil; onPacket = nil }
    deinit { stop() }
}

final class CarPlayAudio {
    let dataPort: UInt16
    let controlPort: UInt16
    let format: ReceiverAudioFormat
    let connectionID: UInt64
    private let queue: DispatchQueue
    private let data: AudioDatagramPort
    private let control: AudioDatagramPort
    private let cipher: AudioStream
    // Construct the playback graph only when authenticated audio actually arrives. Creating
    // it during RTSP SETUP can block for seconds while iOS switches the CarPlay audio route.
    /// 车机已经在放这条声音时（CarLink media_audio 通道在推包），本机就
    /// 不再解码播放：iPhone 本机扬声器播放会和车机抢音频会话——实测
    /// 起播被 -50 拒绝、后台保活被顶掉、CarPlay 还会 TEARDOWN 音频流
    /// 重新 SETUP。桥那边首个包真正推进车机后把它置 true，CarLink 掉出
    /// 画时置回 false。
    static var carPlaysAudio = false

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?
    private let output: AVAudioFormat
    private let decoder: NativeAudioDecoder
    private var microphone: NativeMicrophone?
    /// 导航播报（101）在无线 CarPlay 上只能拿到 Opus（或 PCM）：本机解成
    /// PCM 之后再编回 AAC-LC，走音频桥和音乐同一条路送车机。原因见 12-03
    /// 12:02 日志：CarPlay 会话里 iPhone 会发 disableBluetooth，A2DP 不在线、
    /// 路由落本机 Speaker，本机播放的声音永远到不了车机喇叭；而车机音频桥
    /// 只收 AAC-LC。
    private var bridgeEncoder: NativeAACEncoder?
    /// 100（通话/朗读）桥接固定输出采样率：和音乐一致，车机解码器不重建。
    private static let voiceBridgeRate = 48_000
    private var voiceResampler: AVAudioConverter?
    private var voiceResamplerSourceRate: Int?
    private var voiceBridgeFailures = 0
    private var bridgePCM: [Float] = []
    private var bridgePCMStamp: UInt64 = 0
    private var bridgeFormat: ReceiverAudioFormat?
    private var bridgeEncodeFailures = 0
    /// 这一路 101 的包真的喂进车机核心了：此后本机不再重复播放它在扬声器上。
    private var navigationBridged = false
    private var queuedFrames = 0
    private var active = true
    private var playing = false
    private var rejected = 0
    private var firstTimestamp: UInt32?
    private var lastTimestamp: UInt32?
    private var buffering = true
    private var packets = 0
    private var latePackets = 0
    private var overflowPackets = 0
    private var underruns = 0
    private var nextStatistics = 0.0
    private var retryPlaybackAt = 0.0
    private let feedbackLock = NSLock()
    private var renderedSampleTime: UInt32?
    /// 桥接路径没有本机播放器时，用收到的 RTP 时间戳合成反馈时钟。
    /// 不给 feedback 里 sampleTime/timestamp，iPhone 发完第一个 priming
    /// 包就不肯再发——短信朗读「只有 1 个包、显示在朗读但没声音」就是它。
    private var bridgedSampleTime: UInt32?
    private var browserClock: (rtp: UInt32, host: UInt64)?
    private static let renderQueue = DispatchQueue(label: "TDSCarKit.audio", qos: .userInteractive)
    // Audio decoding never blocks the video/RTSP queue. All streams share this queue.
    private static var playingStreams = 0
    // 通话/语音流在场时暂停音乐：iOS 同一时刻只有一个类别，通话流会把
    // 类别切到 playAndRecord + 扬声器，音乐留在 A2DP 上会来回跳。
    //
    // 记账方式（12-05 通话记账）：不是一个总深度，而是按「流 + 用途」两本
    // 账：audio:<connectionID> 表示这条 100 流真的在送音频，mic:<connectionID>
    // 表示它的麦克风在采。谁停了就放谁的键，最后一个键离开才退出通话模式。
    // 短信朗读既不走 CXCall、也未必发 TEARDOWN，只靠系统事件会永远以为在通话。
    private static var callUsers: Set<String> = []
    private static let telephonyLock = NSLock()
    private static let musicInstances = NSHashTable<CarPlayAudio>.weakObjects()
    private var duplexRegistered = false
    // 只有真被通话按停过的流，通话结束才恢复；没在播的流不抢跑。
    private var suspendedByTelephony = false
    /// 通话/Siri 语音流的静默看门狗：CarPlay 的 100 流在挂断后不保证发
    /// TEARDOWN，实例不复位 -> 通话账永远挂着 -> 麦克风一直亮、音乐包全被
    /// 当成"通话中"丢掉。靠"没数据 + 系统没通话"兜底只释放本流的账。
    private var voiceWatchdog: DispatchSourceTimer?
    private var lastVoicePacketAt = ProcessInfo.processInfo.systemUptime
    /// 只对"被 releaseDuplex 放开过"的麦克风做重接：刚建流的实例也带
    /// microphone，如果不加这道门，首包会先重接一次、起播块再 start 一次，
    /// 同一个 inputNode 装两个 tap -> AVAudioEngine 抛异常 -> 整段闪退。
    private var micReleased = false
    /// 这一条 100 流的麦克风被系统路由占死（通话中 input 路由是 CarAudio，
    /// 激活 playAndRecord 直接 Session activation failed）。放弃上行，
    /// 但必须保住播放会话，不能让 App 被挂起、CarLink 心跳断掉。
    private var micUnavailable = false
    /// 100 流的 audio 键只记一次：首包记，停流放。
    private var audioCallRegistered = false
    /// 100 流真正喂进音频桥的包数：用来区分「iPhone 没发」和「发了但没送到车机」。
    private var voicePacketsBridged = 0
    private var decodedFrames = 0
    #if os(iOS)
    private static var hasSpeakerOverride = false
    #endif
    var onLog: ((String) -> Void)?
    /// 本实例对应的 CarPlay 流类型（100/101/102），由 CarPlayMedia
    /// Session 建实例时回填；主流 102 停时据此打累计包数日志。
    var streamType: Int?
    var onBrowserAudio: ((AVAudioPCMBuffer, UInt64) -> Void)?
    /// 编码音频/桥接音频 tap：交给车机的裸 AAC 访问单元、主机微秒时间戳，
    /// 以及这个单元该按什么格式登记给车机核心。导航播报是 Opus/PCM 在本机
    /// 解成 PCM 再编回 AAC-LC 的，格式与上游 SETUP 报的不一样，所以格式
    /// 必须随包带出去，不能沿用实例自己的 format。
    var onEncodedAudio: ((Data, UInt64, ReceiverAudioFormat) -> Void)?
    init(secret: SymmetricKey, peerAddress: String, connectionID: UInt64, format: ReceiverAudioFormat, microphonePort: UInt16? = nil) throws {
        self.queue = Self.renderQueue; self.connectionID = connectionID; self.format = format
        decoder = try NativeAudioDecoder(format: format)
        output = decoder.output
        cipher = AudioStream(secret: secret, connectionID: connectionID)
        data = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        control = try AudioDatagramPort(queue: Self.renderQueue, peerAddress: peerAddress)
        dataPort = data.port; controlPort = control.port
        if let microphonePort, !format.isAAC, format.channels == 1 {
            microphone = NativeMicrophone(secret: secret, connectionID: connectionID, address: peerAddress, port: microphonePort, format: format)
        }
        data.onPacket = { [weak self] in self?.receive($0) }
        // 所有实例都登记；暂停/恢复时只对当前在放音乐的实例生效。
        Self.musicInstances.add(self)
    }
    private func receive(_ wire: Data) {
        guard active else { return }
        // 通话/语音期间不接受音乐包：这些包已经过期，排进队列只会在
        // 通话结束后一次性砸出来。
        if Self.hasActiveCalls, streamType != 100, microphone == nil { return }
        do {
            let packet = try cipher.receive(wire)
            let arrival = DispatchTime.now().uptimeNanoseconds / 1000
            // Decode every accepted compressed packet to preserve the codec's overlap state.
            packets += 1
            // 通话/朗读的 100 流：记一次到达时刻，并在被释放过之后把麦克风接回来
            // （挂断再打进来不会重建流，只靠 init 里那一次会永远没麦克风）。
            if streamType == 100 {
                lastVoicePacketAt = ProcessInfo.processInfo.systemUptime
                if !audioCallRegistered {
                    audioCallRegistered = true
                    Self.acquireCall("audio:\(connectionID)", reason: "100 流开始送音频")
                    onLog?(CWL("通话账：audio 入册（在册 {1}）", [Self.callUserSummary()]))
                }
                // 100 流一进来就把上行接起来：不再等本机起播（桥接路径根本不
                // 会走到起播块），否则 iPhone 只发一个 priming 包就停，Siri/
                // 短信朗读既没声音、也容易把整场会话拖断。
                beginVoiceUplinkIfNeeded(reason: "100 流首包")
                resumeDuplexIfNeeded()
                // 朗读流通常没有麦克风（requestsMicrophone 为假），以前看门狗
                // 只在起麦时启动，于是「短信读完」没有任何路径去放掉通话账，
                // 音乐会一直停在 pause、后续 102 包全被丢弃。
                startVoiceWatchdog()
            }
            if let lastTimestamp, Int32(bitPattern: packet.timestamp &- lastTimestamp) <= 0 { latePackets += 1; return }
            lastTimestamp = packet.timestamp
            // 音频桥 tap：解码前把裸 AAC 访问单元多喂一份出去（送车机），
            // 时间戳与浏览器音频共用 browserTimestamp 锚点。101 这一路若
            // 拿到的是 Opus/PCM，就在解码之后编回 AAC-LC 再送桥。
            let stamp = browserTimestamp(packet.timestamp, arrival: arrival)
            // 100（通话/朗读）一律解成 PCM、重采样到 48 kHz、编回 AAC-LC
            // 48k/2ch 再送车机；101 只有不是 48k/2ch（如 24k 朗读）时才转。
            // 车机只有一路 AAC-LC 解码器，格式键从 48k/2ch 切到 24k/1ch
            // 再切回来时它跟不上，表现就是「朗读没声音、读完音乐也没声音」。
            let voiceNeedsTranscode = streamType == 100
                || (streamType == 101 && (format.sampleRate != 48_000 || format.channels != 2))
            if let onEncodedAudio, format.isAAC, !voiceNeedsTranscode {
                onEncodedAudio(packet.samples, stamp, format)
            }
            guard let buffer = try decoder.decode(packet.samples) else { return }
            decodedFrames += 1
            bridgedSampleTime = packet.timestamp &+ UInt32(buffer.frameLength)
            if let onEncodedAudio, voiceNeedsTranscode {
                forwardVoice(buffer, stamp: stamp, sourceRate: format.sampleRate)
                if streamType == 100 { voicePacketsBridged += 1 }
            } else if let onEncodedAudio, !format.isAAC, streamType == 101 {
                forwardNavigation(buffer, stamp: stamp)
            }
            // 车机自己在放这条声音：解码保持编解码器状态，但不起本机引擎。
            // 102（媒体流）一律让位；101（语音/提示）只有在包真的喂进了车机
            // 核心之后才让位——桥断掉时它还能在本机出声。
            // 100 有桥就一律走车机：本机引擎会在 Siri 朗读时抢 AVAudioSession，
            // 日志里每段朗读都出现「音频被系统中断（来电/抢占）」就是它。
            let bridgedWins = (streamType == 100 && onEncodedAudio != nil)
                || (Self.carPlaysAudio && (streamType == 102 || ((streamType == 101 || streamType == 100) && navigationBridged)))
            if bridgedWins, onBrowserAudio == nil { return }
            if let onBrowserAudio {
                onBrowserAudio(buffer, stamp)
                return
            }
            let frames = Int(buffer.frameLength)
            guard queuedFrames + frames <= format.sampleRate * 2 else { overflowPackets += 1; return }
            if !playing {
                let now = ProcessInfo.processInfo.systemUptime
                guard now >= retryPlaybackAt else { return }
                retryPlaybackAt = now + 0.5
                #if os(iOS)
                let session = AVAudioSession.sharedInstance()
                let routeOutputs = session.currentRoute.outputs
                let routeHasCarAudio = routeOutputs.contains { $0.portType == .carAudio }
                let routeHasA2DP = routeOutputs.contains { $0.portType == .bluetoothA2DP }
                // 类别（AUDIO-BT-ROUTE-DIFF）：需要 playAndRecord 的场
                // 合——带麦克风、已钉扬声器、或路由只有 CarPlay 口没
                // 有蓝牙（要钉扬声器避回路，得先切过去）。类别选项恒
                // 并入 .allowBluetoothA2DP：不给这个选项，被强制切的
                // playAndRecord 类别下蓝牙 A2DP 连候选资格都没有。
                // 通话流不掺和：这里从不设 .allowBluetooth（HFP），
                // 抢不到通话路由，通话维持手机扬声器＋手机麦克风。
                // 只有真在跑麦克风流才需要双工类别；音乐流一律 .playback，
                // 否则 playAndRecord + defaultToSpeaker 会把蓝牙 A2DP 挤掉。
                let needsDuplexCategory = microphone != nil
                var options: AVAudioSession.CategoryOptions = needsDuplexCategory ? [.defaultToSpeaker] : []
                options.insert(.allowBluetoothA2DP)
                if BackgroundKeepAlive.holdsAudioSession { options.insert(.mixWithOthers) }
                let category: AVAudioSession.Category = needsDuplexCategory ? .playAndRecord : .playback
                if session.category != category || session.mode != .default || session.categoryOptions != options {
                    try session.setCategory(category, mode: .default, options: options)
                }
                try session.setActive(true)
                Self.installRouteObserverIfNeeded()
                Self.installInterruptionObserverIfNeeded()
                Self.routeLogSink = { [weak self] message in self?.onLog?(message) }
                if let failure = Self.reevaluateRouteOverride(reason: "起播") {
                    Self.deactivateSessionIfIdle()
                    throw failure
                }
                #endif
                let engine: AVAudioEngine
                if let existing = self.engine { engine = existing }
                else {
                    engine = AVAudioEngine()
                    let player = AVAudioPlayerNode()
                    engine.attach(player); engine.connect(player, to: engine.mainMixerNode, format: output)
                    self.engine = engine; self.player = player
                }
                do { try engine.start() } catch {
                    #if os(iOS)
                    Self.deactivateSessionIfIdle()
                    #endif
                    throw error
                }
                playing = true; Self.playingStreams += 1
                if microphone != nil, !duplexRegistered {
                    duplexRegistered = true
                    lastVoicePacketAt = ProcessInfo.processInfo.systemUptime
                    Self.acquireCall("mic:\(connectionID)", reason: "麦克风起采")
                    onLog?(CWL("通话账：mic 入册（在册 {1}）", [Self.callUserSummary()]))
                    startVoiceWatchdog()
                }
                if let microphone {
                    microphone.onLog = onLog
                    DispatchQueue.main.async { microphone.start() }
                }
                firstTimestamp = packet.timestamp
                onLog?(CWL("原生 {1} 播放已开始：{2} Hz，{3} 声道", [String(describing: format.name), String(describing: format.sampleRate), String(describing: format.channels)]))
                #if os(iOS)
                onLog?(CWL("音频输出路由：{1}（模式 {2}，A2DP {3}）", [
                    AudioOutputPolicy.routeSummary,
                    AudioOutputPolicy.mode.rawValue,
                    AudioOutputPolicy.hasA2DP() ? "在线" : "不在线"
                ]))
                #endif
            }
            guard let player else { return }
            queuedFrames += frames
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                self?.queue.async { [weak self] in
                    guard let self, self.active else { return }
                    self.queuedFrames = max(0, self.queuedFrames - frames)
                    if self.queuedFrames == 0, !self.buffering {
                        self.player?.pause(); self.buffering = true; self.underruns += 1
                    }
                }
            }
            let prebuffer = format.sampleRate * (format.isAAC ? 180 : 40) / 1000
            if buffering, queuedFrames >= prebuffer {
                player.play(); buffering = false
            }
            updateFeedback()
            let now = ProcessInfo.processInfo.systemUptime
            if now >= nextStatistics {
                nextStatistics = now + 5
                onLog?(CWL("音频状态（流 {1}）：数据包={2}，队列={3}ms，欠载={4}，延迟={5}，溢出={6}，拒绝={7}", [streamType.map { String($0) } ?? "未知", String(describing: packets), String(describing: queuedFrames * 1000 / format.sampleRate), String(describing: underruns), String(describing: latePackets), String(describing: overflowPackets), String(describing: rejected)]))
            }

        } catch {
            rejected += 1
            if rejected <= 3 { onLog?(CWL("音频数据包被拒绝：{1}（第 {2} 次）", [String(describing: error.localizedDescription), String(describing: rejected)])) }
            // 起播失败按 0.5 秒重试（原有节奏）。2026-11-27 15:20 的实测
            // 表明「拆引擎+注销会话」会让后台保活停摆、CarPlay 直接
            // TEARDOWN 音频流 102 再 SETUP，反而更糟，所以撤销那套硬重置；
            // 真正的解法见 carPlaysAudio：车机在放这条声音时本机不抢音频。
        }
    }

    private func browserTimestamp(_ rtp: UInt32, arrival: UInt64) -> UInt64 {
        if let anchor = browserClock {
            let samples = Int64(Int32(bitPattern: rtp &- anchor.rtp))
            let position = Int64(anchor.host) + samples * 1_000_000 / Int64(format.sampleRate)
            // Keep source timing through packet bursts, and re-anchor after a genuine clock reset.
            if samples >= 0, position >= 0, abs(position - Int64(arrival)) < 500_000 {
                return UInt64(position)
            }
        }
        browserClock = (rtp, arrival)
        return arrival
    }

    /// 100（通话/朗读）的桥接口径：不论 iPhone 给的是 AAC 还是 Opus、
    /// 什么采样率，统一重采样到 48 kHz 单声道、编成 AAC-LC 48k/2ch，
    /// 和音乐用同一个格式键。车机核心因此不必在通话/朗读前后重建解码器。
    private func forwardVoice(_ buffer: AVAudioPCMBuffer, stamp: UInt64, sourceRate: Int) {
        guard let channel = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        let source = Array(UnsafeBufferPointer(start: channel, count: frames))
        if sourceRate == Self.voiceBridgeRate {
            appendVoicePCM(source, stamp: stamp)
            return
        }
        if voiceResampler == nil || voiceResamplerSourceRate != sourceRate {
            guard let output = AVAudioFormat(standardFormatWithSampleRate: Double(Self.voiceBridgeRate), channels: 1),
                  let converter = AVAudioConverter(from: buffer.format, to: output) else {
                if voiceBridgeFailures < 3 {
                    voiceBridgeFailures += 1
                    onLog?(CWL("通话/朗读：{1} Hz 转 48 kHz 的转换器建不起来，本段不送车机", [String(describing: sourceRate)]))
                }
                return
            }
            converter.primeMethod = .none
            voiceResampler = converter
            voiceResamplerSourceRate = sourceRate
        }
        guard let converter = voiceResampler else { return }
        let capacity = AVAudioFrameCount(ceil(Double(frames) * Double(Self.voiceBridgeRate) / Double(sourceRate))) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
        var supplied = false, error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return buffer
        }
        if status == .error {
            if voiceBridgeFailures < 3 {
                voiceBridgeFailures += 1
                onLog?(CWL("通话/朗读：重采样失败 {1}", [String(describing: error?.localizedDescription ?? "?")]))
            }
            return
        }
        guard let out = output.floatChannelData?[0] else { return }
        appendVoicePCM(Array(UnsafeBufferPointer(start: out, count: Int(output.frameLength))), stamp: stamp)
    }

    private func appendVoicePCM(_ samples: [Float], stamp: UInt64) {
        guard !samples.isEmpty else { return }
        if bridgePCM.isEmpty { bridgePCMStamp = stamp }
        bridgePCM.append(contentsOf: samples)
        drainBridgeFrames()
    }

    /// 攒够 1024 帧编一帧 AAC-LC 送桥。通话/朗读固定 48k/2ch，与音乐同键。
    private func drainBridgeFrames() {
        guard let onEncodedAudio else { return }
        if bridgeEncoder == nil {
            bridgeEncoder = try? NativeAACEncoder(rate: Self.voiceBridgeRate, channels: 2)
            if bridgeEncoder == nil, bridgeEncodeFailures < 3 {
                bridgeEncodeFailures += 1
                onLog?(CWL("通话/朗读：AAC 编码器建不起来，声音送不到车机"))
            }
        }
        guard let encoder = bridgeEncoder else { return }
        let bridged = bridgeFormat ?? ReceiverAudioFormat(bridgedAAC: encoder.sampleRate, channels: 2)
        bridgeFormat = bridged
        while bridgePCM.count >= encoder.framesPerPacket {
            let chunk = Array(bridgePCM.prefix(encoder.framesPerPacket))
            bridgePCM.removeFirst(encoder.framesPerPacket)
            do {
                if let aac = try encoder.encode(chunk) {
                    if !navigationBridged {
                        navigationBridged = true
                        onLog?(CWL("通话/朗读：已按 AAC-LC {1} Hz / 2 声道送音频桥（与音乐同一格式键）", [String(encoder.sampleRate)]))
                    }
                    onEncodedAudio(aac, bridgePCMStamp, bridged)
                }
            } catch {
                bridgeEncodeFailures += 1
                if bridgeEncodeFailures <= 3 {
                    onLog?(CWL("通话/朗读：AAC 编码失败 {1}", [String(describing: error.localizedDescription)]))
                }
                if bridgeEncodeFailures > 60 { bridgeEncoder = nil; bridgePCM.removeAll(); return }
            }
            bridgePCMStamp += UInt64(encoder.framesPerPacket) * 1_000_000 / UInt64(encoder.sampleRate)
        }
        if bridgePCM.count > encoder.framesPerPacket * 8 { bridgePCM.removeAll() }
    }

    /// 导航播报（101）同样走 48 kHz / 2 声道的统一桥接口径：与音乐同键，
    /// 播报前后车机解码器不重建。旧实现按输入采样率建编码器（24k 播报会
    /// 把格式键切成 24k/2ch），播报结束切回 48k 时车机偶尔跟不上。
    private func forwardNavigation(_ buffer: AVAudioPCMBuffer, stamp: UInt64) {
        forwardVoice(buffer, stamp: stamp, sourceRate: format.sampleRate)
    }

    private func updateFeedback() {
        guard let firstTimestamp, let player, let render = player.lastRenderTime,
              let position = player.playerTime(forNodeTime: render) else { return }
        let rendered = firstTimestamp &+ UInt32(truncatingIfNeeded: max(0, position.sampleTime))
        feedbackLock.lock()
        renderedSampleTime = rendered
        feedbackLock.unlock()
    }

    func feedback(type: Int, ntp: UInt64) -> [String: Any] {
        // Never wait for AVAudioEngine or an iOS route transition on the RTSP/video queue.
        feedbackLock.lock()
        let rendered = renderedSampleTime ?? bridgedSampleTime
        feedbackLock.unlock()
        var info: [String: Any] = ["type": type, "sampleRate": format.sampleRate]
        if let rendered {
            info["sampleTime"] = NSNumber(value: rendered)
            info["timestamp"] = NSNumber(value: ntp)
            info["streamConnectionID"] = NSNumber(value: connectionID)
        }
        return info
    }

    func stop() {
        // Keep this stream alive until its queued teardown completes; a replacement stream may
        // negotiate immediately, but the render queue always observes the old stop first.
        queue.async { self.stopOnQueue() }
    }
    static func endMediaSession() {
        #if os(iOS)
        renderQueue.async { deactivateSessionIfIdle(releaseSpeakerOverride: true) }
        #endif
    }
    private func stopOnQueue() {
        guard active else { return }; active = false
        // 主流（102）实例停时打一行本实例累计包数：iOS 这一轮到底送
        // 了多少声音包一眼可见，不用再靠 5 秒统计行推断（诊断
        // AUDIO-SILENT-DIFF：1645 轮整轮只有 1 个建流 priming 包，
        // 就是靠这种行才能一眼定性）。
        if streamType == 102 {
            onLog?(CWL("音频流 102 接收实例已停，本实例累计收到 {1} 个包", [String(describing: packets)]))
        }
        let hadDuplex = duplexRegistered
        if hadDuplex { duplexRegistered = false }
        stopVoiceWatchdog()
        if audioCallRegistered {
            audioCallRegistered = false
            Self.releaseCall("audio:\(connectionID)", reason: "100 流停止")
        }
        Self.releaseCall("mic:\(connectionID)", reason: "100 流停止")
        if streamType == 100 {
            onLog?(CWL("音频流 100 接收实例已停：收到 {1} 个包，桥接 {2} 个包，解码 {3} 帧（在册 {4}）", [
                String(describing: packets), String(describing: voicePacketsBridged),
                String(describing: decodedFrames), Self.callUserSummary()]))
        }
        if let microphone { DispatchQueue.main.async { microphone.stop() } }; microphone = nil
        if hadDuplex { Self.restorePlaybackIfNoDuplex(reason: CWL("语音流停止")) }
        data.stop(); control.stop(); player?.stop(); engine?.stop(); queuedFrames = 0
        bridgePCM.removeAll(); bridgeEncoder = nil; bridgeFormat = nil; navigationBridged = false
        bridgedSampleTime = nil; renderedSampleTime = nil
        if playing {
            playing = false; Self.playingStreams -= 1
            #if os(iOS)
            Self.deactivateSessionIfIdle()
            #endif
        }
    }
    #if os(iOS)
    /// 路由评估的日志出口（最近一条流的 onLog）：routeChange 通知是
    /// 系统回调、没有实例在手，借这个静态口把日志送回 App 日志。
    private static var routeLogSink: ((String) -> Void)?
    private static var routeObserverInstalled = false

    /// 扬声器钉子的统一评估（起播与路由变化共用，AUDIO-BT-ROUTE
    /// -DIFF 第 3 节）：路由含 CarPlay 音频口、且不含蓝牙 A2DP 时才
    /// 钉——carAudio 口对面是我们自己的接收端，解码声从那儿出会被
    /// 当作发给车机的音频送回本 App 再解码（回路、扬声器无声）；
    /// A2DP 是单向的、不回路，只避 CarPlay、放行蓝牙。没有「强制
    /// 蓝牙」的 API，放行只是给资格：虚拟 CarPlay 在场时 iOS 让不
    /// 让本 App 输出落 A2DP 只能真机验。每处规则变化打一行日志。
    /// 返回非 nil 表示「该钉没钉成」（与旧行为一致，调用方中止起播）。
    private static func reevaluateRouteOverride(reason: String) -> Error? {
        let session = AVAudioSession.sharedInstance()
        let outputs = session.currentRoute.outputs
        let hasCarAudio = outputs.contains { $0.portType == .carAudio }
        let hasA2DP = outputs.contains { $0.portType == .bluetoothA2DP }
        let log = routeLogSink
        let mode = AudioOutputPolicy.mode
        if AudioOutputPolicy.shouldPinSpeaker(hasCarAudio: hasCarAudio, hasA2DP: hasA2DP) {
            guard !hasSpeakerOverride else { return nil }
            do {
                try session.overrideOutputAudioPort(.speaker)
                hasSpeakerOverride = true
                log?(CWL("音频路由评估（{1}）：路由含 CarPlay 音频口、没有蓝牙 A2DP——钉住 iPhone 扬声器（避开 CarPlay 回路）", [reason]))
                return nil
            } catch {
                log?(CWL("音频路由评估（{1}）：想钉扬声器没钉成——{2}", [reason, error.localizedDescription]))
                return error
            }
        }
        if hasSpeakerOverride {
            try? session.overrideOutputAudioPort(.none)
            hasSpeakerOverride = false
            log?(CWL("音频路由评估（{1}）：路由已离开 CarPlay 独占，松开扬声器钉子，输出按系统路由走", [reason]))
        }
        if hasA2DP {
            log?(CWL("音频路由评估（{1}）：路由含蓝牙 A2DP（{2}），按 {3} 放行车机输出", [reason, AudioOutputPolicy.routeSummary, mode.rawValue]))
        } else if mode == .bluetooth {
            log?(CWL("音频路由评估（{1}）：优先蓝牙模式，但当前没有 A2DP（{2}）——请确认车机蓝牙已连上媒体音频", [reason, AudioOutputPolicy.routeSummary]))
        }
        return nil
    }

    static var hasActiveCalls: Bool {
        telephonyLock.lock(); defer { telephonyLock.unlock() }
        return !callUsers.isEmpty
    }

    /// 记账：第一个用户进来才进通话模式。
    private static func acquireCall(_ key: String, reason: String) {
        telephonyLock.lock()
        let first = callUsers.isEmpty
        let inserted = callUsers.insert(key).inserted
        telephonyLock.unlock()
        guard inserted else { return }
        if first { enterCallMode(reason: reason) }
    }

    /// 记账：最后一个用户离开才退出通话模式。
    private static func releaseCall(_ key: String, reason: String) {
        telephonyLock.lock()
        let removed = callUsers.remove(key) != nil
        let last = callUsers.isEmpty
        telephonyLock.unlock()
        guard removed else { return }
        if last { finishTelephony(reason: reason) }
    }

    /// 通话开始：把正在放的音乐暂停，避免类别切换时来回跳。
    private static func enterCallMode(reason: String) {
        for instance in musicInstances.allObjects {
            instance.suspendForTelephony()
        }
        #if os(iOS)
        // 通话结束的真实信号：CarPlay 的 100 流挂断后不保证发 TEARDOWN，
        // 只看流生命周期会一直以为还在通话。这一路只做「快路径」，
        // 真正兜底的是按流记账 + 静默看门狗。
        CallStateMonitor.shared.onAllCallsEnded = {
            CarPlayAudio.releaseTelephony(reason: "系统报告通话结束")
        }
        CallStateMonitor.shared.start()
        #endif
        routeLogSink?(CWL("{1}：音乐暂停（在册 {2}）", [reason, String(describing: callUserSummary())]))
    }

    static func callUserSummary() -> String {
        telephonyLock.lock(); defer { telephonyLock.unlock() }
        return callUsers.sorted().joined(separator: ",")
    }

    /// 不管流有没有 TEARDOWN，直接把"通话独占"全部放掉：账清零、
    /// 麦克风停采、类别回音乐、被压住的音乐继续。挂断后麦克风一直亮、
    /// 歌起不来就是缺这个出口。系统明确说通话结束时走这条。
    static func releaseTelephony(reason: String) {
        telephonyLock.lock()
        let busy = !callUsers.isEmpty
        let before = callUsers.sorted().joined(separator: ",")
        callUsers.removeAll()
        telephonyLock.unlock()
        guard busy else { return }
        for instance in musicInstances.allObjects {
            instance.releaseDuplex()
        }
        finishTelephony(reason: reason + "（释放 " + before + "）")
    }

    private static func finishTelephony(reason: String) {
        DispatchQueue.main.async {
        let session = AVAudioSession.sharedInstance()
        let keepAlive = BackgroundKeepAlive.holdsAudioSession
        var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
        if keepAlive { options.insert(.mixWithOthers) }
        try? session.setCategory(.playback, mode: .default, options: options)
        try? session.setActive(true)
        _ = reevaluateRouteOverride(reason: reason)
        for instance in musicInstances.allObjects {
            instance.resumeAfterTelephony()
        }
        routeLogSink?(CWL("{1}：音乐恢复，路由 {2}", [reason, AudioOutputPolicy.routeSummary]))
        }
    }

    fileprivate func suspendForTelephony() {
        queue.async { [weak self] in
            guard let self, self.active, let player = self.player else { return }
            if self.playing {
                player.pause()
                self.suspendedByTelephony = true
                self.buffering = true
                self.queuedFrames = 0
                self.onLog?(CWL("通话开始：本条音乐已暂停"))
            }
        }
    }

    fileprivate func resumeAfterTelephony() {
        queue.async { [weak self] in
            guard let self, self.active, self.suspendedByTelephony, let player = self.player else { return }
            self.suspendedByTelephony = false
            // 别在这里直接空播：队列是空的，play() 之后马上欠载。交给
            // 收包侧的预缓冲判断，攒够再 play。
            self.queuedFrames = 0
            self.buffering = true
            self.onLog?(CWL("通话结束：本条音乐恢复，等重新攒够缓冲再起播"))
        }
    }

    /// 放开这条流占的双工资源（只停采集，不销毁麦克风对象）：挂断后要让
    /// 系统看到麦克风熄灭，同时又得能应付下一通电话打进来。
    fileprivate func releaseDuplex() {
        queue.async { [weak self] in
            guard let self else { return }
            let hadDuplex = self.duplexRegistered
            if hadDuplex { self.duplexRegistered = false }
            self.stopVoiceWatchdog()
            // audio 账必须在这里一并放掉：以前只把标记清成 false、不销账，
            // 通话账永远挂在 audio:<id> 上，hasActiveCalls 一直为真，
            // 之后所有 102 音乐包都被当成「通话期间」丢掉——短信朗读完
            // 音乐再也没声就是这个。
            if self.audioCallRegistered {
                self.audioCallRegistered = false
                Self.releaseCall("audio:\(self.connectionID)", reason: "双工释放")
            }
            Self.releaseCall("mic:\(self.connectionID)", reason: "麦克风释放")
            if let microphone = self.microphone {
                self.micReleased = true
                DispatchQueue.main.async { microphone.suspendCapture() }
            }
            // 起麦时把共享会话切成了 playAndRecord + defaultToSpeaker，
            // 释放后必须拨回 playback。否则短信朗读一结束，后面音乐就被
            // iOS 留在手机扬声器上，只能再打个电话（finishTelephony 会把
            // 类别拨回 playback）才回到车机。
            if hadDuplex { Self.restorePlaybackIfNoDuplex(reason: CWL("麦克风释放")) }
        }
    }

    /// 所有实例都不再占用麦克风时，把共享音频会话拨回纯播放。
    private static func restorePlaybackIfNoDuplex(reason: String) {
        DispatchQueue.main.async {
            guard !musicInstances.allObjects.contains(where: { $0.duplexRegistered }) else { return }
            let session = AVAudioSession.sharedInstance()
            let keepAlive = BackgroundKeepAlive.holdsAudioSession
            var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
            if keepAlive { options.insert(.mixWithOthers) }
            try? session.setCategory(.playback, mode: .default, options: options)
            try? session.setActive(true)
            _ = reevaluateRouteOverride(reason: reason)
            routeLogSink?(CWL("{1}：音频会话已拨回播放，路由 {2}", [reason, AudioOutputPolicy.routeSummary]))
        }
    }

    /// 100 流一建好（SETUP）就预先把上行接起来：等首个音频包才起麦时，
    /// 系统通话往往已经把音频会话拿走，playAndRecord 激活必失败。提前
    /// 抢在通话建立前把麦拿到手，是这台车上行唯一有戏的时机。
    func prearmVoiceUplink() {
        queue.async { [weak self] in
            guard let self, self.streamType == 100 else { return }
            self.beginVoiceUplinkIfNeeded(reason: "100 流 SETUP 预接上行")
            self.startVoiceWatchdog()
        }
    }

    /// 100 流首包就把上行接起来：走桥接时不会起本机播放器，起播块永远
    /// 到不了，所以必须在这里单独起一次。duplexRegistered 保证只起一次。
    private func beginVoiceUplinkIfNeeded(reason: String) {
        guard streamType == 100, duplexRegistered == false, let microphone else { return }
        duplexRegistered = true
        micReleased = false
        micUnavailable = false
        microphone.onSessionActivationFailure = { [weak self] in
            self?.abandonVoiceUplinkForSystemRoute()
        }
        Self.acquireCall("mic:\(connectionID)", reason: reason)
        onLog?(CWL("通话账：mic 入册（{1}，在册 {2}）", [reason, Self.callUserSummary()]))
        lastVoicePacketAt = ProcessInfo.processInfo.systemUptime
        startVoiceWatchdog()
        onLog?(CWL("麦克风采集启动已排队"))
        let micLog = onLog
        // 音频会话切 playAndRecord + 激活会阻塞几百毫秒到数秒；以前在
        // 收包队列上做，后面的音乐包全排在它后面，08:17 日志里声音
        // 比画面晚 10 秒就是这么来的。挪到主线程，收包队列只记账。
        DispatchQueue.main.async {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try? session.setActive(true)
            #endif
            microphone.onLog = micLog
            microphone.start()
        }
    }

    /// 100 流再来包时把麦克风接回去（同一个流不会重建，setUp 只做一次）。
    private func resumeDuplexIfNeeded() {
        guard !micUnavailable, micReleased, streamType == 100, let microphone, !duplexRegistered else { return }
        micReleased = false
        duplexRegistered = true
        microphone.onSessionActivationFailure = { [weak self] in
            self?.abandonVoiceUplinkForSystemRoute()
        }
        Self.acquireCall("mic:\(connectionID)", reason: "麦克风重接")
        lastVoicePacketAt = ProcessInfo.processInfo.systemUptime
        startVoiceWatchdog()
        let micLog = onLog
        DispatchQueue.main.async {
            #if os(iOS)
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try? session.setActive(true)
            #endif
            microphone.onLog = micLog
            microphone.start()
        }
        onLog?(CWL("通话/语音流重新开始：麦克风已接回"))
    }

    /// 通话/朗读的 100 流把系统输入路由到了 CarAudio（本机没有车机麦克风），
    /// AVAudioSession 激活 playAndRecord 会直接失败。继续每秒重试只会把
    /// 音频会话反复打断，后台静音播放被停、App 被挂起——17:45 日志里
    /// 通话 27 秒后 CarLink heartbeat_timeout、Wi-Fi 掉光就是这么来的。
    /// 这里果断放弃本流麦克风，立刻把会话拨回 playback 保活；通话本身
    /// 和 CarLink 不断，代价是对方暂时听不到（下一步再试本机麦克风路由）。
    private func abandonVoiceUplinkForSystemRoute() {
        guard duplexRegistered else { return }
        duplexRegistered = false
        micReleased = true
        micUnavailable = true
        onLog?(CWL("麦克风被系统路由占用（CarAudio），放弃本流上行；立刻恢复播放会话保活，避免 CarLink 心跳断连"))
        Self.releaseCall("mic:\(connectionID)", reason: "系统音频路由占用")
        Self.restorePlaybackIfNoDuplex(reason: CWL("麦克风被系统占用"))
    }

    private func startVoiceWatchdog() {
        guard voiceWatchdog == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 3, repeating: 3)
        timer.setEventHandler { [weak self] in self?.checkVoiceIdle() }
        voiceWatchdog = timer
        timer.resume()
    }

    private func stopVoiceWatchdog() {
        voiceWatchdog?.cancel(); voiceWatchdog = nil
    }

    private func checkVoiceIdle() {
        // 只认「这条 100 流还在不在送音频」：朗读流没有麦克风，旧实现
        // 在这里直接退出，账永远放不掉。有没有麦克风与放账无关。
        guard streamType == 100, active else { stopVoiceWatchdog(); return }
        let idle = ProcessInfo.processInfo.systemUptime - lastVoicePacketAt
        #if os(iOS)
        let callActive = CallStateMonitor.shared.hasActiveCall
        #else
        let callActive = false
        #endif
        // 4 秒足够覆盖"两句朗读之间"的间隙，又不至于让下一条短信撞上
        // 上一段还占着麦克风的窗口。真有通话在走时不抢跑。
        guard idle > 4, !callActive else { return }
        onLog?(CWL("语音流已 {1} 秒没有数据、系统也没有通话：释放本流的账与麦克风", [String(format: "%.0f", idle)]))
        if duplexRegistered {
            releaseDuplex()
        } else if audioCallRegistered {
            audioCallRegistered = false
            Self.releaseCall("audio:\(connectionID)", reason: "语音流静默")
        }
        stopVoiceWatchdog()
    }

    /// 中断（来电、系统抢占）结束后重新激活会话并把播放器接回去；
    /// 旧实现被中断一次就整场静音，只能重连。
    private static var interruptionObserverInstalled = false

    private static func installInterruptionObserverIfNeeded() {
        guard !interruptionObserverInstalled else { return }
        interruptionObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
        ) { notification in
            guard let raw = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            let log = routeLogSink
            switch type {
            case .began:
                log?(CWL("音频被系统中断（来电/抢占），暂停输出"))
            case .ended:
                renderQueue.async {
                    guard playingStreams > 0 else { return }
                    let session = AVAudioSession.sharedInstance()
                    let keepAlive = BackgroundKeepAlive.holdsAudioSession
                    var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
                    if keepAlive { options.insert(.mixWithOthers) }
                    try? session.setCategory(.playback, mode: .default, options: options)
                    try? session.setActive(true)
                    _ = reevaluateRouteOverride(reason: "中断结束")
                    log?(CWL("音频中断结束，已重新激活输出（{1}）", [AudioOutputPolicy.routeSummary]))
                }
            @unknown default:
                break
            }
        }
    }

    /// 路由变化监听（只装一次）：离开 carAudio 落到 A2DP 时松钉、
    /// 回到只有 carAudio 时重新钉——旧实现整场不松，路由中途变了
    /// 也没人重估，蓝牙永远出不来。
    private static func installRouteObserverIfNeeded() {
        guard !routeObserverInstalled else { return }
        routeObserverInstalled = true
        NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
        ) { _ in
            // 只在还有流在播时重估：没流时钉子状态留给起播那一刻定。
            renderQueue.async {
                guard playingStreams > 0 else { return }
                _ = reevaluateRouteOverride(reason: "路由变化")
            }
        }
    }

    /// Releases the shared session after the last stream, unless the background keep-alive still
    /// plays in it: deactivating would stop that player too and iOS would suspend the app.
    private static func deactivateSessionIfIdle(releaseSpeakerOverride: Bool = false) {
        guard playingStreams == 0 else { return }
        let session = AVAudioSession.sharedInstance()
        let keepAlive = BackgroundKeepAlive.holdsAudioSession
        if hasSpeakerOverride {
            // A CarPlay audio format change tears down the old RTP stream. Keep the
            // output route through that replacement so iOS does not renegotiate again.
            guard releaseSpeakerOverride else { return }
            hasSpeakerOverride = false
            try? session.overrideOutputAudioPort(.none)
            var options: AVAudioSession.CategoryOptions = [.allowBluetoothA2DP]
            if keepAlive { options.insert(.mixWithOthers) }
            try? session.setCategory(.playback, mode: .default, options: options)
        }
        guard !keepAlive else { return }
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
    }
    #endif
}

/// Converts one authenticated RTP payload to native Float32 PCM.
/// AAC payloads are raw access units, not ADTS containers.
final class NativeAudioDecoder {
    let output: AVAudioFormat
    private let format: ReceiverAudioFormat
    private var converter: AVAudioConverter?
    private var compressed: AVAudioFormat?
    private var opusFramesPerPacket: UInt32?
    private var opusFallbackDone = false
    init(format: ReceiverAudioFormat) throws {
        self.format = format
        output = AVAudioFormat(standardFormatWithSampleRate: Double(format.sampleRate), channels: AVAudioChannelCount(format.channels))!
        if format.isAAC || format.isOpus {
            try configure(framesPerPacket: format.isOpus ? UInt32(format.sampleRate / 50) : 1024)
        }
    }
    /// 重建转换器。Opus 的 mFramesPerPacket 必须等于一个包里真解码出的帧数：
    /// iPhone 导航流按 TOC 报 10 ms（48k → 480 帧）时，与按 20 ms 写死的 960
    /// 对不上，AVAudioConverter 一律回 OSStatus -50（paramErr）。
    private func configure(framesPerPacket: UInt32) throws {
        var description = AudioStreamBasicDescription(mSampleRate: Double(format.sampleRate), mFormatID: format.isOpus ? kAudioFormatOpus : kAudioFormatMPEG4AAC,
            mFormatFlags: format.isOpus ? 0 : 2, mBytesPerPacket: 0, mFramesPerPacket: framesPerPacket, mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(format.channels), mBitsPerChannel: 0, mReserved: 0)
        guard let input = AVAudioFormat(streamDescription: &description), let codec = AVAudioConverter(from: input, to: output) else {
            throw ProtocolError.malformed(CWL("{1} 解码器不可用", [String(describing: format.name)]))
        }
        if format.isAAC { codec.magicCookie = Data(format.sampleRate == 44100 ? [0x12, 0x10] : [0x11, 0x90]) }
        codec.primeMethod = .none
        compressed = input; converter = codec
        opusFramesPerPacket = format.isOpus ? framesPerPacket : nil
    }
    /// Opus TOC 第一字节：config(5 bit) 给单帧时长，末尾 2 bit 是一个包里
    /// 打了几帧（0/1/2 固定，3 表示帧数写在下一字节的低 6 位）。
    static func opusPacketFrames(_ payload: Data, rate: Int) -> UInt32? {
        guard let toc = payload.first else { return nil }
        let config = Int(toc >> 3)
        let code = Int(toc & 0x03)
        let milliseconds: Double
        switch config {
        case 0...11: milliseconds = [10.0, 20.0, 40.0, 60.0][config % 4]
        case 12...15: milliseconds = config % 2 == 0 ? 10 : 20
        default: milliseconds = [2.5, 5.0, 10.0, 20.0][config % 4]
        }
        var count = 1
        if code == 1 || code == 2 { count = 2 }
        else if code == 3 {
            guard payload.count >= 2 else { return nil }
            count = Int(payload[payload.startIndex + 1] & 0x3f)
        }
        let frames = Int((Double(rate) * milliseconds / 1000).rounded()) * max(1, count)
        return frames > 0 ? UInt32(frames) : nil
    }
    func decode(_ payload: Data) throws -> AVAudioPCMBuffer? {
        guard !payload.isEmpty, payload.count <= 65507 else { throw ProtocolError.malformed(CWL("音频载荷大小")) }
        if format.isOpus, let observed = NativeAudioDecoder.opusPacketFrames(payload, rate: format.sampleRate),
           observed != opusFramesPerPacket {
            // 帧长变了（10 ms ↔ 20 ms）：按真实帧长重建，否则一直 -50。
            try configure(framesPerPacket: observed)
        }
        if format.isAAC || format.isOpus {
            do { return try decodeCompressed(payload) }
            catch {
                // Opus 兜底：万一 TOC 算出来的帧长仍与 AudioConverter 期望的不一致
                // （-50 paramErr），按常见帧长把转换器逐个重建试一次；试完为止。
                guard format.isOpus, !opusFallbackDone else { throw error }
                opusFallbackDone = true
                for candidate in [UInt32(480), 960, 1920, 240, 120] where candidate != opusFramesPerPacket {
                    do { try configure(framesPerPacket: candidate) } catch { continue }
                    if let pcm = try? decodeCompressed(payload) { return pcm }
                }
                throw error
            }
        }
        let frameBytes = format.channels * 2
        guard payload.count % frameBytes == 0 else { throw ProtocolError.malformed(CWL("PCM 帧大小")) }
        let frames = payload.count / frameBytes
        guard frames <= format.sampleRate / 4,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(frames)), let planes = buffer.floatChannelData else {
            throw ProtocolError.malformed(CWL("PCM 输出缓冲区"))
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        payload.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for frame in 0..<frames {
                for channel in 0..<format.channels {
                    let index = (frame * format.channels + channel) * 2
                    let sample = Int16(bitPattern: UInt16(bytes[index]) << 8 | UInt16(bytes[index + 1]))
                    planes[channel][frame] = Float(sample) / 32768
                }
            }
        }
        return buffer
    }
    /// 一包压缩音频（AAC 裸访问单元或 Opus 包）→ Float32 PCM。
    private func decodeCompressed(_ payload: Data) throws -> AVAudioPCMBuffer? {
        guard let converter, let compressed else { return nil }
        let input = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: payload.count)
        input.packetCount = 1; input.byteLength = UInt32(payload.count)
        payload.withUnsafeBytes { input.data.copyMemory(from: $0.baseAddress!, byteCount: payload.count) }
        input.packetDescriptions?.pointee = AudioStreamPacketDescription(mStartOffset: 0, mVariableFramesInPacket: format.isOpus ? 0 : 1024, mDataByteSize: UInt32(payload.count))
        guard let pcm = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: format.isOpus ? AVAudioFrameCount(format.sampleRate / 5) : 1024) else { throw ProtocolError.malformed(CWL("AAC 输出缓冲区")) }
        var supplied = false, error: NSError?
        let status = converter.convert(to: pcm, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? NSError(domain: "TDSAudio", code: 1) }
        return pcm.frameLength > 0 ? pcm : nil
    }
}

/// On-demand mono PCM/Opus capture for a negotiated voice uplink. All state is main-thread.
/// Music streams never request microphone permission or activate recording.
private final class NativeMicrophone {
    private let engine = AVAudioEngine()
    private let packetizer: MicrophonePacketizer
    private let connection: NWConnection
    private let rate: Int
    private let format: ReceiverAudioFormat
    private var opusEncoder: NativeOpusEncoder?
    private let slots = DispatchSemaphore(value: 4)
    private var converter: AVAudioConverter?
    private var active = true
    private var installedTap = false
    /// 授权回调是异步的，期间 start() 可能被再叫一次（起播块与重接路径
    /// 同时命中）；重复进 beginCapture 会在同一 inputNode 上装两个 tap。
    private var starting = false
    private var pending = Data()
    private var failures = 0
    private var sendFailures = 0
    private var startAttempts = 0
    private var retryWork: DispatchWorkItem?
    var onLog: ((String) -> Void)?
    /// 系统音频会话激活失败（通话中输入路由被 CarAudio 占住）时回调；
    /// 上层据此放弃本流麦克风、恢复播放会话保活。
    var onSessionActivationFailure: (() -> Void)?
    init(secret: SymmetricKey, connectionID: UInt64, address: String, port: UInt16, format: ReceiverAudioFormat) {
        self.rate = format.sampleRate; self.format = format
        packetizer = MicrophonePacketizer(secret: secret, connectionID: connectionID)
        connection = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: port)!, using: .udp)
    }
    func start() {
        guard active, !installedTap, !starting else {
            onLog?(CWL("麦克风启动被跳过：active={1}，已装 tap={2}，正在启动={3}", [String(describing: active), String(describing: installedTap), String(describing: starting)]))
            return
        }
        starting = true
        startAttempts = 0
        retryWork?.cancel(); retryWork = nil
        #if os(iOS)
        // 权限早就给过时同步进 beginCapture：之前一律走异步回调，SMS
        // 朗读这种只开几秒的 100 流会在「等回调」里整段错过，日志里
        // 只有 mic 入册、没有「麦克风已启动」。
        let permission = AVAudioSession.sharedInstance().recordPermission
        if permission == .granted {
            starting = false
            onLog?(CWL("麦克风采集启动（权限已给过，直接开始）"))
            beginCapture()
            return
        }
        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                self.starting = false
                guard self.active, !self.installedTap else { return }
                if granted { self.beginCapture() }
                else { self.onLog?(CWL("麦克风权限被拒绝，语音输入不可用")) }
            }
        }
        #else
        onLog?(CWL("麦克风采集需要使用 iPhone/iPad 目标"))
        #endif
    }
    private func beginCapture() {
        guard active, !installedTap, !starting else { return }
        starting = true
        defer { starting = false }
        do {
            if format.isOpus { opusEncoder = try NativeOpusEncoder(rate: rate) }
            #if os(iOS)
            // 通话中系统音频路由会先切到 voice/HFP，会话激活和输入格式
            // 都可能晚几百毫秒才稳。以前这里失败就直接 stop()，把
            // active 打成 false，同一通电话后面的 100 流重试全部被
            // 「active=false」跳过——对方就一直听不到。现在每次重试
            // 都重新拉一次会话，失败只退避重试，不放弃这个麦克风对象。
            let session = AVAudioSession.sharedInstance()
            do {
                let inputs = session.availableInputs?.map { "\($0.portType.rawValue):\($0.portName)" } ?? []
                onLog?(CWL("麦克风路由候选：{1}", [inputs.joined(separator: ",")]))
                try session.setCategory(.playAndRecord, mode: .default,
                                        options: [.defaultToSpeaker, .allowBluetooth, .allowBluetoothA2DP])
                // 通话中系统把输入路由成 CarAudio（车机虚拟麦）。若系统
                // 还列着本机麦克风，明确指定它，绕开空路由。
                if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
                    do {
                        try session.setPreferredInput(builtIn)
                        onLog?(CWL("麦克风已指定本机内置麦"))
                    } catch {
                        onLog?(CWL("麦克风指定本机内置麦失败：{1}", [String(describing: error.localizedDescription)]))
                    }
                }
                try session.setActive(true)
            } catch {
                onLog?(CWL("麦克风音频会话激活失败：{1}（路由候选 {2}）",
                            [String(describing: error.localizedDescription),
                             (session.availableInputs ?? []).map { $0.portType.rawValue }.joined(separator: ",")]))
                // 通话中（系统通话在走）激活失败是死路：继续重试会把音频
                // 会话反复打断，27 秒后 CarLink 心跳就断。这里立刻放弃上行、
                // 保住通话与投屏。不是通话（短信/Siri 朗读）时大概率是音乐
                // 或别的 App 正占着会话，退避重试几次通常能接上。
                if CallStateMonitor.shared.hasActiveCall {
                    onSessionActivationFailure?()
                    return
                }
                scheduleRetry()
                return
            }
            #endif
            let input = engine.inputNode.outputFormat(forBus: 0)
            guard input.sampleRate > 0, input.channelCount > 0 else {
                throw ProtocolError.malformed(CWL("麦克风输入为空（\(Int(input.sampleRate)) Hz / \(input.channelCount) 声道）"))
            }
            // 目标格式和输入完全一致时跳过 AVAudioConverter：48 kHz
            // 通话流正好命中这个分支（24 kHz 朗读流则正常创建转换器）。
            // 转换器在「同格式」上初始化失败会把整通电话的麦克风打死，
            // 直接按 Float32 单声道读输入即可。
            if input.sampleRate == Double(rate) && input.channelCount == 1 {
                self.converter = nil
            } else {
                guard let output = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1),
                      let converter = AVAudioConverter(from: input, to: output) else {
                    throw ProtocolError.malformed(CWL("麦克风格式：输入 \(Int(input.sampleRate)) Hz / \(input.channelCount) 声道 → \(rate) Hz / 1 声道"))
                }
                self.converter = converter
            }
            if case .setup = connection.state { connection.start(queue: .main) }
            let slots = self.slots
            engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
                guard slots.wait(timeout: .now()) == .success else { return }
                guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else { slots.signal(); return }
                copy.frameLength = buffer.frameLength
                let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let target = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
                for index in 0..<source.count {
                    if let src = source[index].mData, let dst = target[index].mData {
                        dst.copyMemory(from: src, byteCount: Int(source[index].mDataByteSize))
                    }
                }
                DispatchQueue.main.async { [weak self] in
                    defer { slots.signal() }
                    guard let self, self.active else { return }
                    self.send(copy)
                }
            }
            installedTap = true
            try engine.start()
            startAttempts = 0
            retryWork?.cancel(); retryWork = nil
            onLog?(CWL("{1} 麦克风已启动：{2} Hz 单声道", [String(describing: format.name), String(describing: rate)]))
        } catch {
            if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
            engine.stop()
            let current = engine.inputNode.outputFormat(forBus: 0)
            let session = AVAudioSession.sharedInstance()
            onLog?(CWL("无法启动麦克风：{1}（输入 {2} Hz/{3} 声道，会话 {4}/{5}，输入路由 {6}）",
                        [String(describing: error.localizedDescription), String(describing: Int(current.sampleRate)),
                         String(describing: current.channelCount), String(describing: session.category.rawValue),
                         String(describing: session.mode.rawValue),
                         session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: ",")]))
            scheduleRetry()
        }
    }
    /// 起采失败不销毁对象：通话/朗读的 100 流每 8–9 秒会重开一次，
    /// 只要保留 active，下一次 SETUP 或这里的退避重试还能接回来。
    private func scheduleRetry() {
        guard active, !installedTap else { return }
        startAttempts += 1
        guard startAttempts <= 8 else {
            onLog?(CWL("麦克风连续 {1} 次起采失败，等下一次 100 流 SETUP 再试", [String(describing: startAttempts)]))
            return
        }
        retryWork?.cancel()
        let delay = startAttempts == 1 ? 0.6 : 1.0
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.active, !self.installedTap, !self.starting else { return }
            self.onLog?(CWL("麦克风起采重试第 {1} 次", [String(describing: self.startAttempts)]))
            self.beginCapture()
        }
        retryWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
    private func send(_ input: AVAudioPCMBuffer) {
        do {
            let samples: UnsafeMutablePointer<Float>
            let frameCount: Int
            if let converter {
                let capacity = AVAudioFrameCount(ceil(Double(input.frameLength) * Double(rate) / input.format.sampleRate)) + 32
                guard let output = AVAudioPCMBuffer(pcmFormat: converter.outputFormat, frameCapacity: capacity) else { return }
                var supplied = false, error: NSError?
                let status = converter.convert(to: output, error: &error) { _, state in
                    if supplied { state.pointee = .noDataNow; return nil }
                    supplied = true; state.pointee = .haveData; return input
                }
                if status == .error { throw error ?? NSError(domain: "TDSMicrophone", code: 1) }
                guard let channel = output.floatChannelData?[0] else { return }
                samples = channel
                frameCount = Int(output.frameLength)
            } else {
                guard let channel = input.floatChannelData?[0] else { return }
                samples = channel
                frameCount = Int(input.frameLength)
            }
            for index in 0..<frameCount {
                let scaled = samples[index].isFinite ? max(-32768, min(32767, samples[index] * 32768)) : 0
                let sample = UInt16(bitPattern: Int16(scaled))
                pending.append(UInt8(truncatingIfNeeded: sample >> 8)); pending.append(UInt8(truncatingIfNeeded: sample))
            }
            let frames = rate / 50, bytes = frames * 2
            while pending.count >= bytes {
                let pcm = Data(pending.prefix(bytes))
                pending.removeFirst(bytes)
                let payload: Data
                if let opusEncoder {
                    guard let encoded = try opusEncoder.encode(pcm) else { continue }
                    payload = encoded
                } else { payload = pcm }
                let wire = try packetizer.seal(payload, frames: UInt32(frames))
                connection.send(content: wire, completion: .contentProcessed { [weak self] error in
                    // UDP 发失败不能把麦克风对象打死（以前 stop() 会把 active
                    // 置 false，同一通电话后面所有 100 流重试全被跳过）。
                    if let error, let self, self.sendFailures < 3 {
                        self.sendFailures += 1
                        self.onLog?(CWL("麦克风上行发送失败：{1}", [String(describing: error.localizedDescription)]))
                    }
                })
            }
        } catch {
            failures += 1
            if failures <= 3 { onLog?(CWL("麦克风转换失败：{1}", [String(describing: error.localizedDescription)])) }
        }
    }
    /// 挂断/朗读结束后停采集，但保留对象与连接：下一通电话还能 start() 接回来。
    func suspendCapture() {
        retryWork?.cancel(); retryWork = nil
        startAttempts = 0
        guard active, installedTap else { return }
        engine.inputNode.removeTap(onBus: 0); installedTap = false
        engine.stop(); pending.removeAll()
        onLog?(CWL("麦克风已释放（通话/朗读结束）"))
    }

    func stop() {
        guard active else { return }; active = false
        retryWork?.cancel(); retryWork = nil
        if installedTap { engine.inputNode.removeTap(onBus: 0); installedTap = false }
        engine.stop(); connection.cancel(); converter = nil; pending.removeAll()
    }
}

/// One 20-ms mono voice packet. Uses Apple's codec, with no Ogg/container header.
final class NativeOpusEncoder {
    private let converter: AVAudioConverter
    private let pcm: AVAudioFormat
    private let compressed: AVAudioFormat
    private let frames: Int
    init(rate: Int) throws {
        frames = rate / 50
        pcm = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: 1)!
        var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatOpus,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: 1, mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let codec = AVAudioConverter(from: pcm, to: format) else { throw ProtocolError.malformed(CWL("Opus 编码器不可用")) }
        compressed = format; converter = codec
        converter.primeMethod = .none
        converter.bitRate = rate == 48000 ? 64000 : 32000
    }
    func encode(_ bigEndianPCM: Data) throws -> Data? {
        guard bigEndianPCM.count == frames * 2,
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(frames)) else {
            throw ProtocolError.malformed(CWL("Opus 麦克风帧大小"))
        }
        input.frameLength = AVAudioFrameCount(frames)
        bigEndianPCM.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            for index in 0..<frames {
                input.floatChannelData![0][index] = Float(Int16(bitPattern: UInt16(bytes[index * 2]) << 8 | UInt16(bytes[index * 2 + 1]))) / 32768
            }
        }
        let packet = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: 4096)
        var supplied = false, error: NSError?
        let status = converter.convert(to: packet, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? NSError(domain: "TDSOpus", code: 1) }
        guard packet.packetCount > 0, packet.byteLength > 0 else { return nil }
        return Data(bytes: packet.data, count: Int(packet.byteLength))
    }
}

/// PCM Float32 单声道 → 裸 AAC-LC 访问单元（不带 ADTS 头，车机核心按采样率
/// 现算）。导航播报在无线 CarPlay 上只拿得到 Opus/PCM，而车机音频桥只吃
/// AAC-LC，所以要在本机编回来。
final class NativeAACEncoder {
    let framesPerPacket: Int
    let sampleRate: Int
    private let converter: AVAudioConverter
    private let pcm: AVAudioFormat
    private let compressed: AVAudioFormat
    init(rate: Int, channels: Int = 2) throws {
        let frames = 1024
        framesPerPacket = frames
        sampleRate = rate
        let channelCount = AVAudioChannelCount(max(1, channels))
        pcm = AVAudioFormat(standardFormatWithSampleRate: Double(rate), channels: channelCount)!
        var description = AudioStreamBasicDescription(mSampleRate: Double(rate), mFormatID: kAudioFormatMPEG4AAC,
            mFormatFlags: 0, mBytesPerPacket: 0, mFramesPerPacket: UInt32(frames), mBytesPerFrame: 0,
            mChannelsPerFrame: UInt32(channelCount), mBitsPerChannel: 0, mReserved: 0)
        guard let format = AVAudioFormat(streamDescription: &description),
              let codec = AVAudioConverter(from: pcm, to: format) else {
            throw ProtocolError.malformed(CWL("AAC 编码器不可用"))
        }
        compressed = format; converter = codec
        converter.primeMethod = .none
        converter.bitRate = 64000
    }
    /// 输入单声道样本，按立体声编（与音乐同一个格式键，车机核心不必为播报
    /// 重建解码器）。
    func encode(_ mono: [Float]) throws -> Data? {
        guard mono.count == framesPerPacket,
              let input = AVAudioPCMBuffer(pcmFormat: pcm, frameCapacity: AVAudioFrameCount(framesPerPacket)) else {
            throw ProtocolError.malformed(CWL("AAC 编码输入帧大小"))
        }
        input.frameLength = AVAudioFrameCount(framesPerPacket)
        let channelCount = Int(pcm.channelCount)
        if let planes = input.floatChannelData {
            for channel in 0..<channelCount {
                for index in 0..<framesPerPacket { planes[channel][index] = mono[index] }
            }
        }
        let packet = AVAudioCompressedBuffer(format: compressed, packetCapacity: 1, maximumPacketSize: 8192)
        var supplied = false, error: NSError?
        let status = converter.convert(to: packet, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if status == .error { throw error ?? NSError(domain: "TDSAAC", code: 1) }
        guard packet.packetCount > 0, packet.byteLength > 0 else { return nil }
        return Data(bytes: packet.data, count: Int(packet.byteLength))
    }
}


#if os(iOS)
/// 通话状态的可靠来源：CarPlay 100 流在挂断后不一定 TEARDOWN，只靠流生命周期
/// 收不到"通话结束"。CallKit 的 CXCallObserver 是系统级真相，直接用它。
final class CallStateMonitor: NSObject, CXCallObserverDelegate {
    static let shared = CallStateMonitor()
    private let observer = CXCallObserver()
    private var started = false
    /// 所有通话结束时回调（主线程）。
    var onAllCallsEnded: (() -> Void)?

    func start() {
        guard !started else { return }
        started = true
        observer.setDelegate(self, queue: .main)
    }

    var hasActiveCall: Bool { observer.calls.contains { !$0.hasEnded } }

    func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
        guard !callObserver.calls.contains(where: { !$0.hasEnded }) else { return }
        onAllCallsEnded?()
    }
}
#endif
