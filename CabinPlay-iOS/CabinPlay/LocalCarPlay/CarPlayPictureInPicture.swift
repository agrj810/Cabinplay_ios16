import AVFoundation
import AVKit
import UIKit

// 画中画保活（第二条腿）：2026-11-30 起改走「全局高刷」GlobalRefresh-PiP
// （Yoroin）的视频通话式画中画办法——只参照机制、代码自写：
// - 内容源不再是解码器的显示层。老办法（移植自 CarWithin）把画中画绑在
//   视频层上：启动要等首帧渲染（「系统画中画 4 秒内没有启动」「首帧未
//   渲染」那类失败）、视频管线断流重建/降档时画中画跟着抖、后台还要
//   一直把视频渲染进小窗。新办法的小窗里只放一张自绘的「保持中」卡
//   片，与视频管线彻底脱钩：不等首帧、不随断流抖、后台几乎不耗电。
// - 车机上的画面一点不受影响：画中画从来只是保活的壳。
// - 扬声器教训（LaunchShield 2026-11-19 实证）：视频通话式保活若加麦
//   克风采集＋通话音频模式，会把全机声音赶去听筒。GlobalRefresh 本
//   身不采集、走普通播放；这里照此办理——不碰麦克风、不切通话模式，
//   音频会话沿用既有的 .playback + .mixWithOthers。
// - 源视图挂主窗口根视图最底层、铺满窗口：必须是界面里实尺寸的正常
//   视图（LaunchShield 那个 8×8 小点是反例，窗口长不出来）；它被
//   SwiftUI 界面盖住，用户看不见，只作画中画的出发锚点。

/// Coordinates system Picture in Picture keep-alive with a self-drawn
/// video-call-style content view, decoupled from the video pipeline.
/// PiP is intentionally view-only; UIKit cannot receive arbitrary touches inside the system PiP window.
final class CarPlayPictureInPicture: NSObject {
    private var controller: AVPictureInPictureController?
    private var possibleObservation: NSKeyValueObservation?
    private var startDeadline: DispatchWorkItem?
    private var waitingForReadiness = false
    private var awaitingSystemStart = false
    private var acceptsStarts = true
    private(set) var isStarting = false
    var isActive: Bool { controller?.isPictureInPictureActive == true }
    var canKeepSessionInBackground: Bool { isStarting || isActive || awaitingSystemStart }
    var onLog: ((String) -> Void)?
    var onFailure: (() -> Void)?
    var onStopped: (() -> Void)?
    var onRestore: (() -> Void)?

    /// 画中画的出发锚点：挂进主窗口根视图最底层、铺满，永不改尺寸。
    private let sourceView: UIView = {
        let view = UIView()
        view.backgroundColor = .black
        view.isUserInteractionEnabled = false
        return view
    }()
    private let contentViewController = KeepAliveContentViewController()
    private var sourceAttached = false

    override init() {
        super.init()
        guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: sourceView,
            contentViewController: contentViewController)
        let controller = AVPictureInPictureController(contentSource: source)
        controller.delegate = self
        controller.requiresLinearPlayback = true
        self.controller = controller
        possibleObservation = controller.observe(\.isPictureInPicturePossible, options: [.new]) { [weak self] _, _ in
            DispatchQueue.main.async { [weak self] in self?.pipMayBeReady() }
        }
        // 窗口这时可能还没建好，挂载动作放到主队列尾，start 时还会再补。
        DispatchQueue.main.async { [weak self] in self?.attachSourceViewIfNeeded() }
    }

    /// 把源视图挂到主窗口根视图最底层（被界面盖住、看不见）。只挂一次。
    private func attachSourceViewIfNeeded() {
        guard !sourceAttached, sourceView.window == nil else {
            sourceAttached = sourceView.window != nil
            return
        }
        let window = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
            .first { $0.isKeyWindow }
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap { $0.windows }
                .first
        guard let rootView = window?.rootViewController?.view else { return }
        sourceView.frame = rootView.bounds
        sourceView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        rootView.insertSubview(sourceView, at: 0)
        sourceAttached = true
    }

    func setAutomatic(_ enabled: Bool) {
        if enabled { acceptsStarts = true }
        guard let controller, controller.canStartPictureInPictureAutomaticallyFromInline != enabled else { return }
        if enabled { prepareAudioSession() }
        controller.canStartPictureInPictureAutomaticallyFromInline = enabled
    }

    /// iOS owns the Home gesture transition. Allow its delegate callbacks to arrive before
    /// deciding whether a session without silent audio can survive in the background.
    func awaitAutomaticStart() {
        guard let controller, controller.canStartPictureInPictureAutomaticallyFromInline,
              !isStarting, !isActive, !awaitingSystemStart else { return }
        waitingForReadiness = false
        awaitingSystemStart = true
        setStartDeadline(after: 4, message: CWL("iOS 未自动开启画中画，请检查系统的自动画中画设置"))
    }

    func returnedToForeground() {
        guard awaitingSystemStart else { return }
        awaitingSystemStart = false
        cancelStartDeadline()
    }

    func cancelPendingStart() {
        guard waitingForReadiness else { return }
        waitingForReadiness = false
        cancelStartDeadline()
    }

    @discardableResult
    func start() -> Bool {
        guard controller != nil else {
            onLog?(CWL("当前设备不支持系统画中画"))
            return false
        }
        guard !isActive, !isStarting, !waitingForReadiness else { return true }
        acceptsStarts = true
        prepareAudioSession()
        attachSourceViewIfNeeded()
        waitingForReadiness = true
        setStartDeadline(after: 6, message: CWL("画中画未就绪：系统尚未允许启动"))
        pipMayBeReady()
        return true
    }

    private func pipMayBeReady() {
        guard waitingForReadiness, let controller,
              controller.isPictureInPicturePossible,
              UIApplication.shared.applicationState == .active else { return }
        waitingForReadiness = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
        controller.startPictureInPicture()
    }

    private func prepareAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            if session.category != .playback && session.category != .playAndRecord {
                try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try session.setActive(true)
        } catch {
            onLog?(CWL("画中画音频会话准备失败：{1}", [String(describing: error.localizedDescription)]))
        }
        #endif
    }

    private func setStartDeadline(after delay: TimeInterval, message: String) {
        cancelStartDeadline()
        let work = DispatchWorkItem { [weak self] in
            guard let self, !self.isActive else { return }
            self.clearStartState()
            self.onLog?(message)
            self.onFailure?()
        }
        startDeadline = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func cancelStartDeadline() {
        startDeadline?.cancel()
        startDeadline = nil
    }

    private func clearStartState() {
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = false
        cancelStartDeadline()
    }

    func stop() {
        acceptsStarts = false
        setAutomatic(false)
        clearStartState()
        if isActive { controller?.stopPictureInPicture() }
    }

}

/// 画中画小窗里的自绘内容：黑底＋落日橙标题＋「保持中」，没有视频、
/// 没有采集。preferredContentSize 定小窗尺寸（16:9，与原视频小窗同形）。
private final class KeepAliveContentViewController: AVPictureInPictureVideoCallViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preferredContentSize = CGSize(width: 320, height: 180)

        let title = UILabel()
        title.text = "CabinPlay"
        title.font = .systemFont(ofSize: 20, weight: .semibold)
        title.textColor = UIColor(red: 1.0, green: 0.62, blue: 0.34, alpha: 1.0)
        let subtitle = UILabel()
        subtitle.text = CWL("保持中")
        subtitle.font = .systemFont(ofSize: 13)
        subtitle.textColor = UIColor.white.withAlphaComponent(0.75)

        let stack = UIStackView(arrangedSubviews: [title, subtitle])
        stack.axis = .vertical
        stack.alignment = .center
        stack.spacing = 4
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: view.centerXAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor),
        ])
    }
}

extension CarPlayPictureInPicture: AVPictureInPictureControllerDelegate {
    func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        guard acceptsStarts else { return }
        waitingForReadiness = false
        awaitingSystemStart = false
        isStarting = true
        setStartDeadline(after: 4, message: CWL("系统画中画 4 秒内没有启动"))
    }

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        guard acceptsStarts else {
            pictureInPictureController.stopPictureInPicture()
            return
        }
        onLog?(CWL("系统画中画已开启"))
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        clearStartState()
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画启动失败：{1}", [String(describing: error.localizedDescription)]))
        onFailure?()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        clearStartState()
        guard acceptsStarts else { return }
        onLog?(CWL("系统画中画已关闭"))
        onStopped?()
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void) {
        onRestore?()
        completionHandler(true)
    }
}
