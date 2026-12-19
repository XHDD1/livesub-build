import AVFoundation
import AVKit
import QuartzCore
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
///
/// 排版固定两行、**两行同一号字**：
/// - 第一行：上一句（已经译完），颜色略暗，用来给上下文
/// - 第二行：当前这句（可能就是正在翻译的半句），纯白，看得最清
/// 这样短句不会只剩一行字加两块空白，长句也不会横着往右挤出去。
final class SubtitleBannerViewController: AVPictureInPictureVideoCallViewController {

    private let topLabel = UILabel()
    private let bottomLabel = UILabel()
    private let statusLabel = UILabel()
    /// 极小的心跳角标：每秒跳一次。跳 = 窗口在实时刷新；不跳 = 画面被冻住了。
    private let tickLabel = UILabel()

    private var lastOriginal = ""
    private var lastTranslation = ""
    private var lastPrevious = ""
    private var lastStatus = ""
    private var lastLaidOutSize: CGSize = .zero

    var bannerLines: Int = 2
    var fontScale: CGFloat = 1
    /// 双语：第一行放日语原文，第二行放中文（此时不显示上一句）
    var bilingual: Bool = false

    /// 字幕条的画布尺寸：宽度固定，高度两行 + 状态行。窗口形态保持不变。
    var canvas: CGSize {
        let mainSize = 34 * fontScale
        let subBlock = bilingual ? mainSize * 0.95 : 0
        let height = 24 + 2 * mainSize * 1.28 + subBlock + 26
        return CGSize(width: 960, height: max(190, height.rounded()))
    }

    // MARK: 生命周期

    override func loadView() {
        let root = UIView()
        root.backgroundColor = UIColor(white: 0.04, alpha: 1)
        root.clipsToBounds = true
        view = root

        for label in [topLabel, bottomLabel] {
            label.numberOfLines = 1
            label.textAlignment = .center
            // 单行显示，超长我们自己缩字号 / 裁头部，交给系统截断会看不到最新的话
            label.lineBreakMode = .byClipping
            label.adjustsFontSizeToFitWidth = false
        }
        topLabel.textColor = UIColor(white: 1, alpha: 0.55)
        bottomLabel.textColor = .white

        statusLabel.textColor = UIColor(white: 0.78, alpha: 1)
        statusLabel.numberOfLines = 2
        statusLabel.textAlignment = .center
        statusLabel.font = UIFont.systemFont(ofSize: 16, weight: .medium)

        tickLabel.textColor = UIColor(white: 1, alpha: 0.32)
        tickLabel.font = UIFont.systemFont(ofSize: 13, weight: .regular)
        tickLabel.textAlignment = .right
        tickLabel.text = ""

        view.addSubview(statusLabel)
        view.addSubview(topLabel)
        view.addSubview(bottomLabel)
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
        let statusH: CGFloat = 18
        let usable = max(40, height - pad * 2 - statusH - 2)
        let rowH = usable / 2

        topLabel.frame = CGRect(x: pad, y: pad, width: width - pad * 2, height: rowH)
        bottomLabel.frame = CGRect(x: pad, y: pad + rowH, width: width - pad * 2, height: rowH)
        statusLabel.frame = CGRect(x: pad, y: height - pad - statusH, width: width - pad * 2, height: statusH)
        tickLabel.frame = CGRect(x: width - pad - 80, y: height - pad - 15, width: 80, height: 14)
    }

    // MARK: 单行适配

    private func mainFont(_ size: CGFloat) -> UIFont {
        UIFont(name: "PingFangSC-Semibold", size: size) ?? UIFont.systemFont(ofSize: size, weight: .bold)
    }

    private func textWidth(_ text: String, font: UIFont) -> CGFloat {
        (text as NSString).size(withAttributes: [.font: font]).width
    }

    /// 单行显示：字号固定不变；放不下就从**头部**裁掉旧内容，保住最新说的话。
    private func fittedSingleLine(_ text: String,
                                  width: CGFloat,
                                  maxSize: CGFloat,
                                  minFactor: CGFloat,
                                  color: UIColor) -> NSAttributedString? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard width > 2, !trimmed.isEmpty else { return nil }

        // 字号一律用给定的固定值，绝不按内容长短缩放——
        // 之前逐行缩字号，长句变 28 号、短句 34 号，看片时字忽大忽小，很跳。
        // 放不下的部分直接从头部裁掉加省略号，宁可少几个字，也不换字号。
        let size = maxSize

        var content = trimmed
        if textWidth(content, font: mainFont(size)) > width {
            var low = 1
            var high = content.count
            while low < high {
                let mid = (low + high + 1) / 2
                if textWidth("…" + String(content.suffix(mid)), font: mainFont(size)) <= width {
                    low = mid
                } else {
                    high = mid - 1
                }
            }
            content = low >= content.count ? content : "…" + String(content.suffix(low))
        }

        return NSAttributedString(string: content, attributes: [
            .font: mainFont(size),
            .foregroundColor: color
        ])
    }

    // MARK: 内容

    func apply(lines: Int, fontScale: CGFloat, bilingual: Bool) {
        bannerLines = lines
        self.fontScale = min(max(fontScale, 0.7), 1.8)
        self.bilingual = bilingual
        view.setNeedsLayout()
        layoutLabels()
    }

    func show(original: String, translation: String, previous: String, status: String) {
        lastOriginal = original
        lastTranslation = translation
        lastPrevious = previous
        lastStatus = status
        render()
    }

    /// 每秒由控制器调用一次：角标数字跳动就说明这一帧是新的
    func setTick(_ value: Int) {
        tickLabel.text = value > 0 ? "⟳\(value)" : ""
    }

    private func render() {
        let mainSize = 34 * fontScale
        let cur = lastTranslation.trimmingCharacters(in: .whitespacesAndNewlines)

        if bilingual {
            // 双语模式：上行日语原文，下行中文
            let jp = lastOriginal.trimmingCharacters(in: .whitespacesAndNewlines)
            topLabel.attributedText = fittedSingleLine(jp, width: topLabel.bounds.width,
                                                       maxSize: mainSize * 0.86, minFactor: 1,
                                                       color: UIColor(white: 1, alpha: 0.62))
            bottomLabel.attributedText = fittedSingleLine(cur.isEmpty ? jp : cur,
                                                          width: bottomLabel.bounds.width,
                                                          maxSize: mainSize, minFactor: 1, color: .white)
        } else if cur.isEmpty {
            // 句与句之间：上一句留在第一行别动，第二行留白，等新的一句进来。
            // 以前这里会把两行清空，窗口于是「空一下、再跳出下一句」，看着就是卡。
            if lastPrevious.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                topLabel.attributedText = nil
                bottomLabel.attributedText = nil
            } else {
                topLabel.attributedText = fittedSingleLine(lastPrevious, width: topLabel.bounds.width,
                                                           maxSize: mainSize, minFactor: 1,
                                                           color: UIColor(white: 1, alpha: 0.55))
                bottomLabel.attributedText = nil
            }
        } else if lastPrevious.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            // 还没有上一句：当前句先占第一行，免得只有下半行有字
            topLabel.attributedText = fittedSingleLine(cur, width: topLabel.bounds.width,
                                                       maxSize: mainSize, minFactor: 1, color: .white)
            bottomLabel.attributedText = nil
        } else {
            topLabel.attributedText = fittedSingleLine(lastPrevious, width: topLabel.bounds.width,
                                                       maxSize: mainSize, minFactor: 1,
                                                       color: UIColor(white: 1, alpha: 0.55))
            bottomLabel.attributedText = fittedSingleLine(cur, width: bottomLabel.bounds.width,
                                                          maxSize: mainSize, minFactor: 1, color: .white)
        }

        statusLabel.text = cur.isEmpty ? (lastStatus.isEmpty ? "正在准备麦克风…" : lastStatus) : ""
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
    private var lastPrevious: String = ""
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
        banner.show(original: "", translation: "", previous: "", status: "实时字幕就绪")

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
            // 系统在「刚启动、界面还在布局、App 刚回前台」这些时刻都会短时间返回 false，
            // 以前只重试 4 秒就放弃，画中画于是整场都没起来。现在退避着一直试到成功。
            message = "画中画准备中…（若一直不出现，把本页面留在前台一两秒）"
            guard startAttempts < 60 else { return }
            startAttempts += 1
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                guard let self, self.started || self.startAttempts > 0 else { return }
                self.start()
            }
            return
        }
        startAttempts = 0
        message = nil
        started = true
        tick = 0
        log("start 画布=\(Int(banner.canvas.width))×\(Int(banner.canvas.height)) 真实尺寸=\(Int(banner.view.bounds.width))×\(Int(banner.view.bounds.height))")
        controller.startPictureInPicture()
        startHeartbeat()
    }

    func stop() {
        startAttempts = 0
        message = nil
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

    func update(original: String, translation: String, previous: String = "") {
        let empty = original.isEmpty && translation.isEmpty && previous.isEmpty
        if empty {
            // 空内容不许盖掉已有字幕：连续 8 秒没有新内容才允许清空
            let now = CACurrentMediaTime()
            if lastContentAt > 0, now - lastContentAt < 1.2 { return }
        } else {
            lastContentAt = CACurrentMediaTime()
        }
        if original == lastOriginal, translation == lastTranslation, previous == lastPrevious {
            return
        }
        lastOriginal = original
        lastTranslation = translation
        lastPrevious = previous
        redraw()
    }

    func setStatus(_ text: String) {
        guard text != statusText else { return }
        statusText = text
        redraw()
    }

    private func redraw() {
        // 逐字刷新时别让 UIKit 走隐式动画，否则每一帧都在做淡入，看着反而发飘
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        banner.show(original: lastOriginal, translation: lastTranslation,
                    previous: lastPrevious, status: statusText)
        banner.setTick(tick)
        CATransaction.commit()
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
