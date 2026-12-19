import Foundation
import SwiftUI
import QuartzCore
import UIKit
import AVFoundation

/// 把「听」和「译」串起来：麦克风 → 识别 → 断句 → 翻译 → 字幕
@MainActor
final class SubtitleEngine: ObservableObject {

    @Published private(set) var lines: [SubtitleLine] = []
    @Published private(set) var partialOriginal: String = ""
    @Published private(set) var partialTranslation: String = ""
    @Published private(set) var level: Float = 0
    @Published private(set) var isRunning: Bool = false
    /// 一段时间没有新字幕就自动淡下去，看片时不刺眼
    @Published private(set) var dimmed: Bool = false
    @Published var errorMessage: String?
    /// 引擎内部状态（画中画里也会显示，方便在迅雷里直接看到卡在哪）
    @Published private(set) var statusText: String = ""

    let translator = TranslationCenter()

    private let speech = SpeechEngine()
    /// 端侧引擎句柄。存储类型用 AnyObject 兜着，因为「存储属性」不允许标 @available；
    /// 真正的类型检查放在下面的计算属性里。
    private var analyzerBox: AnyObject?
#if compiler(>=6.2)
    @available(iOS 26.0, *)
    private var analyzerEngine: AnalyzerSpeechEngine? {
        get { analyzerBox as? AnalyzerSpeechEngine }
        set { analyzerBox = newValue }
    }
#endif
    private var settings: AppSettings?
    private var previewInFlight = false
    private var previewPending: String?
    private var fadeTask: Task<Void, Never>?
    private var lastFinalText: String = ""
    private var lastFinalAt: CFTimeInterval = 0
    /// 字幕条第二行：当前这一句（可能还在翻）
    private var currentCN: String = ""
    /// 第二行**真正显示**的译文：整句译文一次性到达时，靠它一个字一个字吐出来，
    /// 不然窗口会在「空 → 一整句」之间硬切，看片时就是卡一下再猛跳。
    @Published private(set) var revealedCN: String = ""
    private var revealTask: Task<Void, Never>?
    private var lastPartialPushAt: CFTimeInterval = 0
    /// 字幕条第一行：上一句（已经翻完）
    private var previousCN: String = ""
    private var pipTimer: Timer?
    private var packagedEngine: SherpaMicEngine?
    /// 系统音频没接上时的提示只弹一次
    private var broadcastWarningShown = false

    // MARK: - 绑定

    func bind(_ settings: AppSettings) {
        self.settings = settings
        translator.configure(source: settings.sourceLanguageID, target: settings.targetLanguageID)
    }

    func applyLanguageChange() {
        guard let settings else { return }
        translator.configure(source: settings.sourceLanguageID, target: settings.targetLanguageID)
        if isRunning {
            stop()
            start()
        }
    }

    // MARK: - 启停

    func start() {
        guard let settings else { return }
        guard !isRunning else { return }

        errorMessage = nil
        partialOriginal = ""
        lastFinalText = ""
        currentCN = ""
        previousCN = ""
        revealTask?.cancel()
        revealTask = nil
        revealedCN = ""

        translator.configure(source: settings.sourceLanguageID, target: settings.targetLanguageID)
        // 片头就把翻译语言包预热掉，别等第一句台词才现加载（那第一句会明显卡一下）
        translator.warmUp()

        // 回到系统端侧流式识别（v25 的路子）：它本身就逐字出字，内存几乎为零，
        // 打包的大模型只作为「端侧不可用」时的兜底，不再默认启用。
        if #available(iOS 26.0, *) {
#if compiler(>=6.2)
            startWithAnalyzer(localeID: settings.sourceLanguageID)
#else
            startWithSystemRecognizer(settings: settings)
#endif
        } else {
            startWithSystemRecognizer(settings: settings)
        }
    }

    /// 打包在 App 里的本机识别（sherpa-onnx + Moonshine 日语模型）
    private func startWithPackagedModel(settings: AppSettings) {
        let engine = SherpaMicEngine()
        packagedEngine = engine

        // 画中画必须先起来，不能等模型加载完：模型有 200MB 级，
        // 以前同步加载会把主线程卡住好几秒，等你切到别的 App 时窗口就再也起不来了。
        statusText = "本机识别模型加载中…"
        beginPipIfNeeded()

        engine.onPartial = { [weak self] text in
            Task { @MainActor in self?.handlePartial(text) }
        }
        engine.onFinal = { [weak self] text in
            Task { @MainActor in self?.handleFinal(text) }
        }
        engine.onStatus = { [weak self] text in
            Task { @MainActor in
                self?.statusText = text
                PiPSubtitleController.shared.setStatus(text)
            }
        }
        engine.onError = { [weak self] message in
            Task { @MainActor in
                guard let self, let settings = self.settings else { return }
                // 打包模型都起不来（极少见）：退回系统识别，至少别黑着
                self.packagedEngine = nil
                self.statusText = "本机模型不可用，改用系统识别（\(message)）"
                self.isRunning = false
                self.startWithSystemRecognizer(settings: settings)
            }
        }
        engine.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        engine.start()
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        bumpActivity()
        beginPipIfNeeded()
    }

#if compiler(>=6.2)
    /// iOS 26+：端侧 SpeechAnalyzer，资源由 App 自己下载，不怕系统没有日语包
    @available(iOS 26.0, *)
    private func startWithAnalyzer(localeID: String) {
        let engine = AnalyzerSpeechEngine()
        analyzerEngine = engine

        engine.onPartial = { [weak self] text in
            Task { @MainActor in self?.handlePartial(text) }
        }
        engine.onFinal = { [weak self] text in
            Task { @MainActor in self?.handleFinal(text) }
        }
        engine.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        engine.onStatus = { [weak self] text in
            Task { @MainActor in
                self?.statusText = text
                PiPSubtitleController.shared.setStatus(text)
            }
        }
        engine.onError = { [weak self] message in
            Task { @MainActor in
                guard let self, let settings = self.settings else { return }
                // 端侧不可用时自动退回系统识别，别让用户面对一句报错就没声了
                self.analyzerEngine = nil
                self.statusText = "端侧识别不可用，改用本机打包模型（\(message)）"
                self.isRunning = false
                self.startWithPackagedModel(settings: settings)
            }
        }

        let usingSystemAudio = settings?.audioSource == .system
        if usingSystemAudio {
            SilentKeeper.shared.start()
            let listener = AudioPipeListener.shared
            listener.onSamples = { [weak engine] samples in
                engine?.pushExternal(samples: samples)
            }
            listener.start()
        }

        engine.start(localeID: localeID,
                     gain: Float(settings?.gainBoost ?? 1),
                     external: usingSystemAudio,
                     micPosition: settings?.micPosition.rawValue ?? "auto")
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        bumpActivity()
        beginPipIfNeeded()
    }
#endif

    /// iOS 18～25 或端侧不支持的语言：回到 SFSpeechRecognizer
    private func startWithSystemRecognizer(settings: AppSettings) {
        speech.onPartial = { [weak self] text in
            Task { @MainActor in self?.handlePartial(text) }
        }
        speech.onFinal = { [weak self] text in
            Task { @MainActor in self?.handleFinal(text) }
        }
        speech.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
        speech.onStatus = { [weak self] text in
            Task { @MainActor in
                self?.statusText = text
                PiPSubtitleController.shared.setStatus(text)
            }
        }
        speech.onError = { [weak self] message in
            Task { @MainActor in
                self?.errorMessage = message
                self?.finishRunning()
            }
        }

        let usingSystemAudio = settings.audioSource == .system
        if usingSystemAudio {
            // 广播回来的 PCM 由 AudioPipeListener 收，老引擎的 pump 从 drain() 取
            AudioPipeListener.shared.onSamples = nil
            AudioPipeListener.shared.start()
        }

        speech.start(localeID: settings.sourceLanguageID,
                     phrases: settings.phrases,
                     gain: Float(settings.gainBoost),
                     preferOnDevice: settings.recognitionEngine == .onDevice,
                     feed: settings.audioSource.feed)
        isRunning = true
        UIApplication.shared.isIdleTimerDisabled = true
        bumpActivity()
        beginPipIfNeeded()
    }

    private func beginPipIfNeeded() {
        guard let settings else { return }
        guard settings.pipEnabled else { return }
        PiPSubtitleController.shared.start()
        pipTimer?.invalidate()
        pipTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.pushPiP()
                self.checkAudioSourceHealth()
                self.keepPiPAlive()
            }
        }
    }

    func stop() {
        pipTimer?.invalidate()
        pipTimer = nil
        AudioPipeListener.shared.onSamples = nil
        AudioPipeListener.shared.stop()
        SilentKeeper.shared.stop()
#if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            analyzerEngine?.stop()
            analyzerEngine = nil
        }
#endif
        packagedEngine?.stop()
        packagedEngine = nil
        speech.stop()
        previewPending = nil
        fadeTask?.cancel()
        fadeTask = nil
        dimmed = false
        partialTranslation = ""
        PiPSubtitleController.shared.stop()
        finishRunning()
    }

    /// 画中画偶尔会「窗口在、内容不走」或者干脆没起来：
    /// 每 6 秒检查一次，没活着就再点一次，并把原因摆到状态行上。
    private var keepPiPTicks = 0
    private func keepPiPAlive() {
        guard isRunning, settings?.pipEnabled == true else { return }
        keepPiPTicks += 1
        let pip = PiPSubtitleController.shared
        if !pip.isActive, keepPiPTicks % 24 == 0 {
            pip.start()
        }
        if let message = pip.message, statusText != message {
            statusText = message
        }
    }

    /// 系统音频模式下盯一眼：广播没开 / 抓不到声音时给出明确提示，别让人干等
    private func checkAudioSourceHealth() {
        guard isRunning, let settings, settings.audioSource == .system else { return }
        let listener = AudioPipeListener.shared

        // 一直把音频通道的收发统计摆在状态行上：看得见才知道断在哪一段
        let detail = listener.diagnostics
        let line = listener.isReceiving
            ? "系统音频已接入 · \(detail)"
            : "等系统音频 · \(detail)"
        if statusText != line {
            statusText = line
            PiPSubtitleController.shared.setStatus(line)
        }
    }

    func restart() {
        guard isRunning else { return }
        stop()
        start()
    }

    private func finishRunning() {
        isRunning = false
        level = 0
        UIApplication.shared.isIdleTimerDisabled = false
    }

    func clear() {
        lines.removeAll()
        partialOriginal = ""
        partialTranslation = ""
        currentCN = ""
        previousCN = ""
        revealTask?.cancel()
        revealTask = nil
        revealedCN = ""
        pushPiP()
    }

    // MARK: - 识别结果

    /// 每来一段新字幕就取消淡出并重新计时
    private func bumpActivity() {
        if dimmed { dimmed = false }
        fadeTask?.cancel()
        guard let settings, settings.autoFadeSeconds > 0 else { return }
        let seconds = settings.autoFadeSeconds
        fadeTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled else { return }
            self?.dimmed = true
        }
    }

    private func handlePartial(_ text: String) {
        let trimmed = Self.constrainPartial(text)
        guard !trimmed.isEmpty else { return }
        partialOriginal = trimmed
        schedulePreviewTranslation(for: trimmed)
        let now = CACurrentMediaTime()
        if now - lastPartialPushAt >= 0.1 {
            lastPartialPushAt = now
            pushPiP()
        }
        bumpActivity()
    }

    /// 兜底：就算识别引擎整段往上送（系统识别偶尔会这样），
    /// 也只留最后一两句，避免字幕条里是一大段越来越长的文字。
    static func constrainPartial(_ text: String) -> String {
        var result = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !result.isEmpty else { return "" }

        // 先按句末标点切开，只留最后两句
        let enders: Set<Character> = ["。", "！", "？", "!", "?", "…"]
        var sentences: [String] = []
        var current = ""
        for character in result {
            current.append(character)
            if enders.contains(character) {
                sentences.append(current)
                current = ""
            }
        }
        if !current.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            sentences.append(current)
        }
        if sentences.count > 2 {
            result = sentences.suffix(2).joined()
        }

        // 单句太长（多半是没标点），保留最新的尾巴
        if result.count > 48 {
            result = "…" + String(result.suffix(46))
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func handleFinal(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        partialOriginal = ""
        partialTranslation = ""
        previewPending = nil

        guard !trimmed.isEmpty else { return }
        // 只挡「同一句在极短时间里重复上报」，不挡真的重复台词（日语里「はい」「そうか」太常见了）
        let now = CACurrentMediaTime()
        if trimmed == lastFinalText, now - lastFinalAt < 0.8 { return }
        lastFinalText = trimmed
        lastFinalAt = now

        // 这句正式成立：原来第二行的内容升到第一行，第二行腾出来等新译文
        if !currentCN.isEmpty {
            previousCN = currentCN
            currentCN = ""
        }
        revealTask?.cancel()
        revealTask = nil
        revealedCN = ""

        let line = SubtitleLine(original: trimmed, isTranslating: true)
        lines.append(line)
        if lines.count > 120 { lines.removeFirst(lines.count - 120) }
        pushPiP()
        bumpActivity()

        let id = line.id
        Task { [weak self] in
            guard let self else { return }
            let result = await self.translate(trimmed, priority: true)
            guard let index = self.lines.firstIndex(where: { $0.id == id }) else { return }
            if let result {
                self.lines[index].translation = result
                self.lines[index].failed = false
                self.currentCN = result
                self.revealTranslation(result)
            } else {
                self.lines[index].failed = true
            }
            self.lines[index].isTranslating = false
            self.pushPiP()
        }
    }

    /// 整句译文一次到达时按字吐出来（同行的「打字机」手法）。
    /// 不做这一步，第二行就是「空着 → 忽然一整句」，看片时最刺眼的就是这个。
    private func revealTranslation(_ text: String) {
        let target = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty else {
            revealTask?.cancel(); revealTask = nil; revealedCN = ""
            return
        }
        if revealedCN == target { return }
        if !target.hasPrefix(revealedCN) { revealedCN = "" }
        revealTask?.cancel()
        revealTask = Task { [weak self] in
            while true {
                guard let self, !Task.isCancelled else { return }
                let shown = self.revealedCN.count
                let total = target.count
                if shown >= total { return }
                // 剩得多就多吐几个，剩得少就慢下来，最后几个字不会一晃而过
                let step = max(1, min(3, (total - shown) / 5 + 1))
                self.revealedCN = String(target.prefix(shown + step))
                try? await Task.sleep(nanoseconds: 55_000_000)
            }
        }
    }

    /// 预览只翻「已经说定的部分」：最后一个标点之前的整段。
    /// 边翻边改的尾巴不动它，中文就不会来回抽搐。
    private static func stablePrefix(_ text: String) -> String {
        let marks: Set<Character> = ["、", "。", "，", "！", "？", "!", "?", "…", "」", "』"]
        var cut: String.Index?
        for index in text.indices where marks.contains(text[index]) {
            cut = text.index(after: index)
        }
        guard let cut else { return text }
        let head = String(text[..<cut]).trimmingCharacters(in: .whitespacesAndNewlines)
        let tail = String(text[cut...]).trimmingCharacters(in: .whitespacesAndNewlines)
        if tail.count > 8 { return text }
        return head.isEmpty ? text : head
    }

    /// 说话过程中不断刷「当前这句的预览译文」。
    /// 以前是每来新字就 cancel 上一个任务再睡 250ms —— 识别引擎几十毫秒就来一次，
    /// 任务永远睡不完，预览基本产不出来，窗口就一直停在上一句。
    /// 现在改成：同时只跑一个翻译，翻的过程中只记住「最新的那句话」，翻完立刻补翻最新的。
    private func schedulePreviewTranslation(for text: String) {
        guard let settings, settings.translatePartialPreview else {
            partialTranslation = ""
            return
        }
        let trimmed = Self.stablePrefix(text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return }
        previewPending = trimmed
        guard !previewInFlight else { return }
        previewInFlight = true
        Task { [weak self] in
            await self?.drainPreview()
        }
    }

    private func drainPreview() async {
        guard settings?.translatePartialPreview == true else {
            previewInFlight = false
            previewPending = nil
            return
        }
        while let text = previewPending {
            previewPending = nil
            guard text.count >= 2 else { break }
            // 正式字幕已经堆了两句以上就别插队了，等它翻完
            guard translator.pendingCount < 2 else {
                try? await Task.sleep(nanoseconds: 200_000_000)
                continue
            }
            let started = CACurrentMediaTime()
            let mapped = await translate(text, priority: false)
            if let mapped, !mapped.isEmpty {
                partialTranslation = mapped
                pushPiP()
            }
            // 两次预览之间留个最小间隔，别让画中画窗口的字抖成一片
            let spent = CACurrentMediaTime() - started
            if spent < 0.45 {
                try? await Task.sleep(nanoseconds: UInt64((0.45 - spent) * 1_000_000_000))
            }
        }
        previewInFlight = false
    }

    // MARK: - 翻译

    func translate(_ text: String, priority: Bool = true) async -> String? {
        guard let settings else { return nil }

        let styleKey = "\(settings.translatorKind.rawValue)-\(settings.translationStyle.rawValue)"
        let cacheKey = TranslationCache.key(text,
                                            source: settings.sourceLanguageID,
                                            target: settings.targetLanguageID,
                                            style: styleKey)

        // 同一句台词第二次出现时直接命中，等于 0 延迟
        if settings.cacheTranslations, let cached = TranslationCache.shared.value(for: cacheKey) {
            return cached
        }

        let context = contextLines(for: text)
        var result: String? = nil

        switch settings.translatorKind {
        case .apple:
            do {
                result = try await translator.translate(text, priority: priority)
            } catch {
                if !settings.apiKey.isEmpty,
                   let fallback = try? await RemoteTranslator.translate(text, settings: settings, context: context) {
                    result = fallback
                } else {
                    errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    result = nil
                }
            }
        case .remote:
            do {
                result = try await RemoteTranslator.translate(text, settings: settings, context: context)
            } catch {
                errorMessage = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                result = nil
            }
        }

        if let result, settings.cacheTranslations {
            TranslationCache.shared.store(result, for: cacheKey)
        }
        return result
    }

    /// 上一两句原文（去掉当前这句），给在线翻译做上下文
    private func contextLines(for text: String) -> [String] {
        lines
            .filter { $0.original != text }
            .suffix(2)
            .map { $0.original }
    }

    // MARK: - 悬浮窗 / 画中画

    var pipContent: PiPContent {
        // 关键：和 App 内那张卡片用同一份数据（lines）。
        // 以前第二行取 currentCN、它同时被「预览译文」和「整句译文」写，句与句交接时会空一拍，
        // 窗口看着就是「一下卡一下」。现在直接读 App 内已经显示出来的译文，两边永远一致。
        var current = ""
        var previous = ""
        if let last = lines.last {
            if last.isTranslating {
                current = partialTranslation
            } else if last.translation.hasPrefix(revealedCN), !revealedCN.isEmpty {
                current = revealedCN          // 正在打字机吐字
            } else {
                current = last.translation
            }
        }
        if current.isEmpty { current = partialTranslation }
        if lines.count >= 2 { previous = lines[lines.count - 2].translation }
        if previous.isEmpty { previous = previousCN }
        // 两行一模一样就只留第二行，避免重复
        if !previous.isEmpty, previous == current { previous = "" }
        return PiPContent(original: partialOriginal, translation: current, previous: previous)
    }

    private func pushPiP() {
        guard settings?.pipEnabled == true else { return }
        let content = pipContent
        PiPSubtitleController.shared.update(original: content.original,
                                            translation: content.translation,
                                            previous: content.previous)
    }

    // MARK: - 导出

    var plainTranscript: String {
        lines.map { line in
            let head = line.original
            let tail = line.translation.isEmpty ? "" : "\n\(line.translation)"
            return head + tail
        }.joined(separator: "\n\n")
    }
}


/// 系统音频模式下主 App 自己没有音频会话，切到别的 App 几秒就会被挂起，
/// 识别跟着一起停。这里放一条几乎听不见的音轨把进程吊住（Info.plist 已声明 audio 后台模式）。
final class SilentKeeper {

    static let shared = SilentKeeper()

    private var player: AVAudioPlayer?

    private init() {}

    func start() {
        if let player {
            if !player.isPlaying { player.play() }
            return
        }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setActive(true)

        let sampleRate = 8000
        let frames = sampleRate
        var data = Data()
        func append32(_ value: UInt32) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var little = value.littleEndian
            withUnsafeBytes(of: &little) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: Array("RIFF".utf8))
        append32(UInt32(36 + frames * 2))
        data.append(contentsOf: Array("WAVEfmt ".utf8))
        append32(16)
        append16(1)
        append16(1)
        append32(UInt32(sampleRate))
        append32(UInt32(sampleRate * 2))
        append16(2)
        append16(16)
        data.append(contentsOf: Array("data".utf8))
        append32(UInt32(frames * 2))
        data.append(Data(count: frames * 2))

        guard let created = try? AVAudioPlayer(data: data) else { return }
        created.numberOfLoops = -1
        created.volume = 0.001
        created.prepareToPlay()
        created.play()
        player = created
    }

    func stop() {
        player?.stop()
        player = nil
    }
}
