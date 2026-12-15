import AVFoundation
import AVKit
import SwiftUI
import UIKit

/// 把 UIView 塞进 SwiftUI（画中画要求源视图真的在窗口里、真的可见）
struct PiPPreviewView: UIViewRepresentable {
    let view: UIView

    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - 画中画里显示的那个视图控制器

/// 画中画的窗口里放的是**真正的 UIKit 视图**，不是画出来的视频帧。
/// 好处：文字是活的 UILabel，系统字号、VoiceOver、按短语排版都能用，也不会出现整窗全黑。
final class SubtitleBannerViewController: AVPictureInPictureVideoCallViewController {

    private let translationLabel = UILabel()
    private let originalLabel = UILabel()
    private let statusLabel = UILabel()
    /// 极小的心跳角标：每秒跳一次。跳 = 窗口在实时刷新；不跳 = 画面被冻住了。
    private let tickLabel = UILabel()

    /// 最近一次要显示的内容，供窗口尺寸变化后重新排版用
    private var lastOriginal = ""
    private var lastTranslation = ""
    private var lastStatus = ""
    private var lastLaidOutSize: CGSize = .zero

    var bannerLines: Int = 2
    var fontScale: CGFloat = 1
    var bilingual: Bool = true

    /// 字幕条的画布尺寸：宽度固定，高度随字号 × 行数变化。
    /// 中文一行放不下一句是常态，所以**至少留两行**，不跟用户设置里的 1 行死磕。
    private var effectiveLines: Int { max(2, min(bannerLines, 4)) }

    var canvas: CGSize {
        let mainSize = 34 * fontScale
        let lines = CGFloat(effectiveLines)
        let subBlock = bilingual ? mainSize * 0.95 : 0
        let height = 24 + lines * mainSize * 1.28 + subBlock + 26
        return CGSize(width: 960, height: max(190, height.rounded()))
    }

    // MARK: 生命周期

    override func loadView() {
        let root = UIView()
        root.backgroundColor = UIColor(white: 0.04, alpha: 1)
        root.clipsToBounds = true
        view = root

        // 中文字体默认黑体（PingFang），纯白字
        translationLabel.textColor = .white
        translationLabel.numberOfLines = 0
        translationLabel.textAlignment = .center
        // 中文没有空格，必须按字符换行，否则整句往右排、超出部分直接被裁掉
        translationLabel.lineBreakMode = .byCharWrapping

        originalLabel.textColor = UIColor(white: 1, alpha: 0.72)
        originalLabel.numberOfLines = 2
        originalLabel.textAlignment = .center
        originalLabel.lineBreakMode = .byCharWrapping

        statusLabel.textColor = UIColor(white: 0.78, alpha: 1)
        statusLabel.numberOfLines = 2
        statusLabel.textAlignment = .center
        statusLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)

        tickLabel.textColor = UIColor(white: 1, alpha: 0.35)
        tickLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        tickLabel.textAlignment = .right
        tickLabel.text = ""

        view.addSubview(statusLabel)
        view.addSubview(translationLabel)
        view.addSubview(originalLabel)
        view.addSubview(tickLabel)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        layoutLabels()
        // 系统给的窗口尺寸出现变化时，必须按新框重新算字号，否则文字会一直按旧框裁着
        guard view.bounds.size != lastLaidOutSize, view.bounds.width > 1 else { return }
        lastLaidOutSize = view.bounds.size
        render()
    }

    // MARK: 排版

    private func layoutLabels() {
        // 视图还没拿到真实尺寸时，退回按画布尺寸排，绝不让标签停在 0 宽高点
        var width = view.bounds.width
        var height = view.bounds.height
        if width < 2 || height < 2 {
            width = canvas.width
            height = canvas.height
        }
        guard width > 1, height > 1 else { return }

        let pad: CGFloat = 12
        let statusH: CGFloat = 20
        let originalH = (bilingual && !originalLabel.isHidden) ? (22 * fontScale) * 1.5 : 0
        let mainH = max(30, height - pad * 2 - statusH - originalH - 2)

        statusLabel.frame = CGRect(x: pad, y: height - pad - statusH, width: width - pad * 2, height: statusH)
        translationLabel.frame = CGRect(x: pad, y: pad, width: width - pad * 2, height: mainH)
        originalLabel.frame = CGRect(x: pad, y: pad + mainH + 2, width: width - pad * 2, height: max(0, originalH))
        tickLabel.frame = CGRect(x: width - pad - 90, y: height - pad - 16, width: 90, height: 16)
    }

    // MARK: 把文字「装进框里」

    private func mainFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "PingFangSC-Semibold", size: size) ?? UIFont.systemFont(ofSize: size, weight: .bold)
    }

    private func subFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "PingFangSC-Regular", size: size) ?? UIFont.systemFont(ofSize: size, weight: .regular)
    }

    private func paragraphStyle(_ lineSpacing: CGFloat) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        // 中文按字符断行，绝不因为「一整个词」把整句排到右边外面去
        style.lineBreakMode = .byCharWrapping
        style.lineSpacing = lineSpacing
        return style
    }

    private func measuredHeight(_ text: String, font: UIFont, width: CGFloat) -> CGFloat {
        guard width > 1, !text.isEmpty else { return 0 }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .paragraphStyle: paragraphStyle(2)
        ]
        return (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                              options: [.usesLineFragmentOrigin, .usesFontLeading],
                                              attributes: attributes, context: nil).height
    }

    /// 先缩字号；缩到最小还放不下，就从**头部**裁掉旧内容、保住最新的尾巴。
    /// 看片时最要紧的是「刚说的那句」永远看得见。
    private func fittedText(_ text: String,
                            box: CGSize,
                            maxSize: CGFloat,
                            minFactor: CGFloat,
                            isMain: Bool) -> NSAttributedString? {
        guard box.width > 2, box.height > 2, !text.isEmpty else { return nil }
        let fontAt: (CGFloat) -> UIFont = { isMain ? self.mainFont($0) : self.subFont($0) }
        let minSize = max(12, maxSize * minFactor)
        var size = maxSize

        while size > minSize {
            if measuredHeight(text, font: fontAt(size), width: box.width) <= box.height + 0.5 { break }
            size -= 1
        }

        var content = text
        if measuredHeight(content, font: fontAt(size), width: box.width) > box.height + 0.5 {
            size = minSize
            var low = 1
            var high = content.count
            while low < high {
                let mid = (low + high + 1) / 2
                let candidate = "…" + String(content.suffix(mid))
                if measuredHeight(candidate, font: fontAt(size), width: box.width) <= box.height + 0.5 {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            content = low >= content.count ? content : "…" + String(content.suffix(low))
        }

        return NSAttributedString(string: content, attributes: [
            .font: fontAt(size),
            .paragraphStyle: paragraphStyle(2),
            .foregroundColor: isMain ? UIColor.white : UIColor(white: 1, alpha: 0.72)
        ])
    }

    // MARK: 内容

    func apply(lines: Int, fontScale: CGFloat, bilingual: Bool) {
        bannerLines = lines
        self.fontScale = min(max(fontScale, 0.7), 1.8)
        self.bilingual = bilingual
        // 行数交给框高和字号自适应去管，标签本身不限行，免得它自己截断
        translationLabel.numberOfLines = 0
        originalLabel.numberOfLines = 2
        view.setNeedsLayout()
        layoutLabels()
    }

    func show(original: String, translation: String, status: String) {
        lastOriginal = original
        lastTranslation = translation
        lastStatus = status
        render()
    }

    /// 每秒由控制器调用一次：角标数字跳动就说明这一帧是新的
    func setTick(_ value: Int) {
        tickLabel.text = value > 0 ? "⟳\(value)" : ""
    }

    private func render() {
        let main = lastTranslation.isEmpty ? lastOriginal : lastTranslation
        let showOriginal = bilingual && !lastOriginal.isEmpty && !lastTranslation.isEmpty

        // 先定显隐，再摆框（框高依赖显隐），最后按框算字号，顺序不能反
        translationLabel.isHidden = main.isEmpty
        originalLabel.isHidden = !showOriginal
        layoutLabels()

        if main.isEmpty {
            translationLabel.attributedText = nil
        } else {
            translationLabel.attributedText = fittedText(main,
                                                         box: translationLabel.bounds.size,
                                                         maxSize: 34 * fontScale,
                                                         minFactor: 0.55,
                                                         isMain: true)
        }

        if showOriginal {
            originalLabel.attributedText = fittedText(lastOriginal,
                                                     box: originalLabel.bounds.size,
                                                     maxSize: 22 * fontScale,
                                                     minFactor: 0.62,
                                                     isMain: false)
        } else {
            originalLabel.attributedText = nil
        }

        statusLabel.text = main.isEmpty ? (lastStatus.isEmpty ? "正在准备麦克风…" : lastStatus) : ""
    }
}

// MARK: - 控制器

/// 跨 App 的悬浮字幕：走视频通话型画中画，窗口里直接挂真视图。
final class PiPSubtitleController: NSObject, ObservableObject {

    static let shared = PiPSubtitleController()

    @Published private(set) var isActive = false
    @Published private(set) var supported = AVPictureInPictureController.isPictureInPictureSupported()
    @Published var message: String?

    /// 画中画的「源视图」：必须真实存在于窗口里且可见，所以做得极小、全透明，但绝不用 opacity 藏。
    let hostView = UIView(frame: CGRect(x: 0, y: 0, width: 8, height: 8))

    private let banner = SubtitleBannerViewController()
    private var controller: AVPictureInPictureController?
    private var startAttempts = 0
    private var heartbeat: Timer?

    private var statusText: String = ""
    private var lastOriginal: String = ""
    private var lastTranslation: String = ""
    private var lastContentAt: CFTimeInterval = 0
    private var started = false
    /// 心跳计数：每秒 +1，显示在条子右下角，用来判断窗口是不是在实时刷新
    private var tick = 0
    private var logFile: URL?

    private override init() {
        super.init()
        hostView.backgroundColor = .clear
        hostView.isUserInteractionEnabled = false
        hostView.isHidden = false
        hostView.alpha = 1
    }

    // MARK: 生命周期

    func prepare() {
        guard supported, controller == nil else { return }
        banner.loadViewIfNeeded()
        banner.preferredContentSize = banner.canvas
        banner.view.frame = CGRect(origin: .zero, size: banner.canvas)
        banner.show(original: "", translation: "", status: "实时字幕就绪")

        let source = AVPictureInPictureController.ContentSource(
            activeVideoCallSourceView: hostView,
            contentViewController: banner
        )
        let pip = AVPictureInPictureController(contentSource: source)
        pip.delegate = self
        controller = pip
    }

    func start() {
        prepare()
        guard let controller else {
            message = "这台设备不支持画中画"
            return
        }
        guard controller.isPictureInPicturePossible else {
            if startAttempts < 10 {
                startAttempts += 1
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in self?.start() }
            } else {
                startAttempts = 0
                message = "画中画没起来：让本页面在屏幕上停留一两秒再试"
            }
            return
        }
        startAttempts = 0
        started = true
        tick = 0
        log("start 画布=\(Int(banner.canvas.width))×\(Int(banner.canvas.height)) 真实尺寸=\(Int(banner.view.bounds.width))×\(Int(banner.view.bounds.height))")
        controller.startPictureInPicture()
        startHeartbeat()
    }

    func stop() {
        log("stop")
        heartbeat?.invalidate()
        heartbeat = nil
        started = false
        controller?.stopPictureInPicture()
    }

    // MARK: 内容更新

    func configure(lines: Int, fontScale: CGFloat, bilingual: Bool) {
        banner.apply(lines: lines, fontScale: fontScale, bilingual: bilingual)
        banner.preferredContentSize = banner.canvas
        banner.view.frame = CGRect(origin: .zero, size: banner.canvas)
        redraw()
    }

    func update(original: String, translation: String) {
        let empty = original.isEmpty && translation.isEmpty
        if empty {
            // 空内容不许盖掉已有字幕：连续 8 秒没有新内容才允许清空
            let now = CACurrentMediaTime()
            if lastContentAt > 0, now - lastContentAt < 8 { return }
        } else {
            lastContentAt = CACurrentMediaTime()
        }
        lastOriginal = original
        lastTranslation = translation
        log("update orig=\(original.count)字 「\(original.prefix(24))」 trans=\(translation.count)字 「\(translation.prefix(24))」")
        redraw()
    }

    func setStatus(_ text: String) {
        guard text != statusText else { return }
        statusText = text
        redraw()
    }

    private func redraw() {
        banner.show(original: lastOriginal, translation: lastTranslation, status: statusText)
        banner.setTick(tick)
    }

    private func startHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            guard let self, self.started else { return }
            self.tick += 1
            self.redraw()
        }
    }

    /// 轻量日志：写到「文件」App 里能看到的 pip.log，条子卡住时靠它判断是没推新内容还是没刷新
    private func log(_ line: String) {
        if logFile == nil {
            logFile = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
                .appendingPathComponent("pip.log")
        }
        guard let logFile else { return }
        let stamp = DateFormatter()
        stamp.dateFormat = "HH:mm:ss"
        let text = "\(stamp.string(from: Date())) \(line)\n"
        guard let data = text.data(using: .utf8) else { return }
        if let handle = try? FileHandle(forWritingTo: logFile) {
            defer { try? handle.close() }
            // 超过 256KB 就重来，别撑大
            if let size = try? handle.seekToEnd(), size > 262_144 {
                try? handle.truncate(atOffset: 0)
            }
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: logFile)
        }
    }
}

// MARK: - 代理

extension PiPSubtitleController: AVPictureInPictureControllerDelegate {

    func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isActive = true
        startHeartbeat()
        redraw()
    }

    func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        isActive = false
        heartbeat?.invalidate()
        heartbeat = nil
    }

    func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController,
                                    failedToStartPictureInPictureWithError error: Error) {
        isActive = false
        message = "画中画启动失败：\(error.localizedDescription)"
    }
}
