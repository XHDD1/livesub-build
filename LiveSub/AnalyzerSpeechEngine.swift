#if compiler(>=6.2)
import Foundation
import AVFoundation
import Speech
import QuartzCore

/// iOS 26 的 SpeechAnalyzer / SpeechTranscriber 端侧流式识别。
///
/// 相比 SFSpeechRecognizer 的关键好处：
/// 1. 语言资源由 **App 自己**通过 AssetInventory 下载安装，不再受「设置 > 键盘 > 听写语言」那套开关摆布；
/// 2. 真正端侧流式，切到别的 App、退到后台也继续出字；
/// 3. 支持 volatile（临时）结果，能边听边刷。
@available(iOS 26.0, *)
final class AnalyzerSpeechEngine {

    // 与 SpeechEngine 保持一致的回调
    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?
    var onStatus: ((String) -> Void)?

    private var audioEngine = AVAudioEngine()
    private var analyzer: SpeechAnalyzer?
    private var transcriber: SpeechTranscriber?
    private var builder: AsyncStream<AnalyzerInput>.Continuation?
    private var converter: AVAudioConverter?
    private var analyzerFormat: AVAudioFormat?
    private var resultsTask: Task<Void, Never>?

    private var running = false
    private var tapInstalled = false
    private var lastFinalTime: CFTimeInterval = 0
    private var lastLevelTime: CFTimeInterval = 0

    /// 当前这一段临时结果里，已经被切成「正式字幕」吐出去的字符数。
    /// 系统给的临时结果是**一整段不断变长**的文本，靠这个游标保证同一句不会重复提交。
    private var emittedEnd = 0
    /// 最近一次临时结果原文（用来在静音时把残余尾巴补成一句）
    private var rawVolatile = ""
    private var commitTask: Task<Void, Never>?

    /// 一句话最长多少字。没有标点时超过它就按软断点强制切开。
    /// 切得短一点，字幕才跟得上嘴。
    private let maxRunChars = 15
    /// 静音多久算一句说完。原来是 1.6 秒，等于白等一秒多，压到 0.7 秒。
    private let silenceCommit: UInt64 = 700_000_000
    /// 当前这句是从什么时候开始攒的，用来兜底「攒太久没人提交」
    private var runStartedAt: CFTimeInterval = 0
    /// 状态行节流：临时结果几十毫秒来一次，每次都改状态会让整个界面跟着重绘
    private var lastStatusAt: CFTimeInterval = 0

    /// 拾音增益上限（灵敏度档位决定）
    private var maxMicGain: Float = 18
    private var booster: MicBooster?
    /// 拾音灵敏度档位（1/2/3），重连时要用同一个
    private var gainSensitivity: Float = 2

    // MARK: 系统音频 / 自愈相关
    /// true = 音源是屏幕广播回传的系统音频（不碰麦克风）
    private var externalAudio = false
    private var localeID: String = "ja-JP"
    private var micPosition: String = "auto"
    /// 最近一次拿到识别结果的时间 / 最近一次电平不为零的时间
    private var lastResultAt: CFTimeInterval = 0
    private var lastAudibleAt: CFTimeInterval = 0
    private var lastLevelValue: Float = 0
    private var watchdog: Timer?
    private var restarting = false
    private var restartCount = 0
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?

    /// 灵敏度 → 最大放大倍数
    static func maxGain(for sensitivity: Float) -> Float {
        switch sensitivity {
        case ..<1.5: return 3      // 标准：约 +9.5 dB
        case ..<2.5: return 8      // 增强：约 +18 dB
        default: return 18         // 强力：约 +25 dB（远场人声、外放很小声）
        }
    }

    // MARK: 支持性探测

    /// 这个语言能不能用 SpeechTranscriber（不要求已经下载资源）
    static func supports(localeID: String) async -> Bool {
        let locale = Locale(identifier: localeID)
        let supported = await SpeechTranscriber.supportedLocales
        let wanted = locale.identifier(.bcp47)
        return supported.contains { $0.identifier(.bcp47) == wanted }
    }

    // MARK: 启停

    func start(localeID: String, gain: Float = 1, external: Bool = false, micPosition: String = "auto") {
        guard !running else { return }
        running = true
        self.localeID = localeID
        self.externalAudio = external
        self.micPosition = micPosition
        gainSensitivity = gain
        maxMicGain = Self.maxGain(for: gain)
        emittedEnd = 0
        rawVolatile = ""
        lastResultAt = CACurrentMediaTime()
        lastAudibleAt = 0
        lastLevelValue = 0

        observeAudioSession()

        SpeechEngine.requestSpeechPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                DispatchQueue.main.async { self.onError?("语音识别权限被拒绝：请到 设置 > 隐私与安全性 > 语音识别 打开。") }
                self.running = false
                return
            }
            // 系统音频模式不用麦克风，就别去要麦克风权限
            if external {
                Task { await self.begin(localeID: localeID) }
                return
            }
            SpeechEngine.requestMicPermission { [weak self] micOK in
                guard let self else { return }
                guard micOK else {
                    DispatchQueue.main.async { self.onError?("麦克风权限被拒绝：请到 设置 > 隐私与安全性 > 麦克风 打开。") }
                    self.running = false
                    return
                }
                Task { await self.begin(localeID: localeID) }
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        watchdog?.invalidate()
        watchdog = nil
        removeAudioSessionObservers()
        commitTask?.cancel()
        commitTask = nil
        resultsTask?.cancel()
        resultsTask = nil

        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
        booster = nil

        builder?.finish()
        builder = nil

        let pendingAnalyzer = analyzer
        analyzer = nil
        let pendingTranscriber = transcriber
        transcriber = nil

        Task {
            if let pendingAnalyzer {
                await pendingAnalyzer.cancelAndFinishNow()
            }
            if let pendingTranscriber {
                // 资源保留在内存里，下次启动更快
                _ = pendingTranscriber
            }
        }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        onLevel?(0)
    }

    // MARK: 启动主体

    private func begin(localeID: String) async {
        let locale = Locale(identifier: localeID)
        let wanted = locale.identifier(.bcp47)

        let supported = await SpeechTranscriber.supportedLocales
        guard supported.contains(where: { $0.identifier(.bcp47) == wanted }) else {
            await MainActor.run {
                self.onError?("这台设备的 SpeechAnalyzer 不支持「\(localeID)」，将自动改用系统识别。")
                self.running = false
            }
            return
        }

        let transcriber = SpeechTranscriber(locale: locale,
                                            transcriptionOptions: [],
                                            reportingOptions: [.volatileResults],
                                            attributeOptions: [])
        self.transcriber = transcriber

        // 资源没有就自己下载，不依赖系统设置里的听写语言
        let installed = await SpeechTranscriber.installedLocales
        if !installed.contains(where: { $0.identifier(.bcp47) == wanted }) {
            await MainActor.run { self.onStatus?("正在下载 \(localeID) 端侧识别资源…") }
            do {
                if let request = try await AssetInventory.assetInstallationRequest(supporting: [transcriber]) {
                    try await request.downloadAndInstall()
                }
            } catch {
                await MainActor.run {
                    self.onError?("端侧识别资源下载失败：\(error.localizedDescription)")
                    self.running = false
                }
                return
            }
        }

        guard running else { return }

        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [transcriber]) else {
            await MainActor.run {
                self.onError?("这台设备没有可用的识别音频格式。")
                self.running = false
            }
            return
        }
        analyzerFormat = format

        let (stream, builder) = AsyncStream<AnalyzerInput>.makeStream()
        self.builder = builder

        let analyzer = SpeechAnalyzer(modules: [transcriber])
        self.analyzer = analyzer

        // 结果流
        resultsTask = Task { [weak self] in
            do {
                for try await result in transcriber.results {
                    guard let self else { return }
                    let text = String(result.text.characters)
                    let isFinal = result.isFinal
                    await MainActor.run {
                        self.handleResult(text: text, isFinal: isFinal)
                    }
                }
            } catch {
                await MainActor.run {
                    guard let self, self.running else { return }
                    self.onStatus?("端侧识别中断：\(error.localizedDescription)")
                }
            }
        }

        do {
            try await analyzer.start(inputSequence: stream)
        } catch {
            await MainActor.run {
                self.onError?("端侧识别启动失败：\(error.localizedDescription)")
                self.running = false
            }
            return
        }

        await MainActor.run {
            if self.externalAudio {
                self.onStatus?("端侧识别中（等系统音频）…")
            } else {
                self.onStatus?("端侧识别中…")
                self.startAudio()
            }
            self.startWatchdog()
        }
    }

    // MARK: 麦克风

    private func startAudio() {
        guard running, !externalAudio else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
            applyMicPosition()
        } catch {
            onError?("音频会话初始化失败：\(error.localizedDescription)")
            running = false
            return
        }

        let input = audioEngine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            onError?("没有可用的麦克风输入（可能被其他 App 占用）。")
            running = false
            return
        }
        converter = nil
        booster = MicBooster(sampleRate: Float(format.sampleRate), maxGain: maxMicGain)

        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.feed(buffer)
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            onError?("麦克风启动失败：\(error.localizedDescription)")
            running = false
        }
    }

    private func feed(_ buffer: AVAudioPCMBuffer) {
        guard running, let builder else { return }
        if externalAudio {
            // 系统音频是播放器自己的原声，不需要噪声门和增益
            reportLevel(of: buffer)
        } else {
            // 先做高通 / 噪声门 / 自动增益 / 限幅，再把声音交给识别器
            booster?.process(buffer)
            reportLevel(of: buffer)
        }

        guard let analyzerFormat else { return }
        if converter == nil {
            converter = AVAudioConverter(from: buffer.format, to: analyzerFormat)
        }
        guard let converter else { return }
        let ratio = analyzerFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: analyzerFormat, frameCapacity: capacity) else { return }

        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return buffer
        }
        guard error == nil, out.frameLength > 0 else { return }
        builder.yield(AnalyzerInput(buffer: out))
    }

    // MARK: - 系统音频（广播扩展经回环 UDP 送来的 PCM）

    /// 主 App 收到 16kHz 单声道 Int16 后调用
    func pushExternal(samples: [Int16]) {
        guard running, externalAudio, !samples.isEmpty else { return }
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: AudioPipe.sampleRate,
                                         channels: 1,
                                         interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format,
                                            frameCapacity: AVAudioFrameCount(samples.count)) else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        guard let channel = buffer.floatChannelData?[0] else { return }
        for index in 0..<samples.count {
            channel[index] = Float(samples[index]) / 32_767
        }
        feed(buffer)
    }

    // MARK: - 麦克风位置

    private func applyMicPosition() {
        guard micPosition != "auto" else { return }
        let session = AVAudioSession.sharedInstance()
        guard let inputs = session.availableInputs,
              let builtIn = inputs.first(where: { $0.portType == .builtInMic }) else { return }

        // 系统给的是 orientation（底部 / 正面 / 背面 三路），不是字符串名字
        let wanted: AVAudioSession.Orientation
        switch micPosition {
        case "bottom": wanted = .bottom
        case "front": wanted = .front
        case "back": wanted = .back
        default: return
        }

        if let source = builtIn.dataSources?.first(where: { $0.orientation == wanted }) {
            try? builtIn.setPreferredDataSource(source)
        }
        try? session.setPreferredInput(builtIn)
    }

    // MARK: - 自愈：看门狗 + 中断/换线重连

    /// 静音看门狗：15 秒没出任何结果、但耳朵听着是有声音的 → 认定会话僵死，整套重来
    private func startWatchdog() {
        watchdog?.invalidate()
        guard !externalAudio else { return }
        let timer = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.running, !self.restarting else { return }
            let now = CACurrentMediaTime()
            // 只有「确实有声音进来」却「15 秒没出字」才判定会话僵死，
            // 纯静音（片头没人说话、暂停中）不该触发重连
            guard self.lastAudibleAt > 0, now - self.lastAudibleAt < 3 else { return }
            guard now - self.lastResultAt > 15 else { return }
            self.hardRestart(reason: "有声音但 15 秒没出字")
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    private func observeAudioSession() {
        removeAudioSessionObservers()
        let center = NotificationCenter.default
        interruptionObserver = center.addObserver(forName: AVAudioSession.interruptionNotification,
                                                 object: nil,
                                                 queue: .main) { [weak self] note in
            guard let self, self.running, !self.externalAudio else { return }
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            if type == .ended {
                let options = (note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt).map(AVAudioSession.InterruptionOptions.init) ?? []
                if options.contains(.shouldResume) {
                    self.reopenMic(reason: "打断结束")
                }
            }
        }
        routeObserver = center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                           object: nil,
                                           queue: .main) { [weak self] note in
            guard let self, self.running, !self.externalAudio else { return }
            guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
            if reason == .oldDeviceUnavailable || reason == .newDeviceAvailable {
                self.reopenMic(reason: "输入设备变化")
            }
        }
    }

    private func removeAudioSessionObservers() {
        let center = NotificationCenter.default
        if let interruptionObserver { center.removeObserver(interruptionObserver) }
        if let routeObserver { center.removeObserver(routeObserver) }
        interruptionObserver = nil
        routeObserver = nil
    }

    /// 轻重启：只重建音频这一层，分析器保持不动（最快，1 秒内恢复）
    private func reopenMic(reason: String) {
        guard running, !externalAudio, !restarting else { return }
        restarting = true
        onStatus?("拾音重连中（\(reason)）…")
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
        audioEngine = AVAudioEngine()
        startAudio()
        lastResultAt = CACurrentMediaTime()
        restarting = false
        // 音频会话可能还被别的 App 占着，起不来就隔一会儿整套重来
        if !audioEngine.isRunning {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
                self?.hardRestart(reason: "麦克风没起来")
            }
        }
    }

    /// 重重启：连分析器一起重建（会话僵死时用）
    private func hardRestart(reason: String) {
        guard running, !restarting else { return }
        guard restartCount < 6 else {
            onStatus?("拾音反复中断，先手动停一下再开。")
            return
        }
        restarting = true
        restartCount += 1
        onStatus?("正在自动重连识别（\(reason)）…")
        let locale = localeID
        let gain = gainSensitivity
        let external = externalAudio
        let position = micPosition
        stop()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
            guard let self else { return }
            self.restarting = false
            self.start(localeID: locale, gain: gain, external: external, micPosition: position)
        }
    }

    private func reportLevel(of buffer: AVAudioPCMBuffer) {
        let now = CACurrentMediaTime()
        guard now - lastLevelTime > 0.05 else { return }
        lastLevelTime = now
        guard let data = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }
        var sum: Float = 0
        for index in 0..<count { sum += data[index] * data[index] }
        let rms = sqrt(sum / Float(count))
        let db = 20 * log10(max(rms, 1e-7))
        let level = Float(max(0, min(1, (db + 55) / 55)))
        lastLevelValue = level
        if level > 0.12 { lastAudibleAt = CACurrentMediaTime() }
        onLevel?(level)
    }

    // MARK: 结果处理（切句 → 整句 / 当前句）

    /// 系统的临时结果是一整段不断变长的文本。这里做两件事：
    /// 1. 每遇到句末标点就把这句「切下来」当正式字幕提交，游标 emittedEnd 防止重复；
    /// 2. 只把**还没说完的当前句**当作临时结果往上送，字幕条因此永远只拿一小段。
    /// 状态行最多 0.5 秒更新一次（它一变 SwiftUI 就要重画整页）
    private func reportStatus(_ text: String) {
        let now = CACurrentMediaTime()
        guard now - lastStatusAt > 0.5 else { return }
        lastStatusAt = now
        onStatus?(text)
    }

    @MainActor
    private func handleResult(text: String, isFinal: Bool) {
        guard running else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            lastResultAt = CACurrentMediaTime()
            restartCount = 0
        }

        if isFinal {
            commitTask?.cancel()
            commitTask = nil
            let chars = Array(trimmed)
            let rest = emittedEnd < chars.count
                ? String(chars[emittedEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
            emittedEnd = 0
            runStartedAt = 0
            rawVolatile = ""
            if !rest.isEmpty { onFinal?(rest) }
            return
        }

        guard !trimmed.isEmpty else { return }
        rawVolatile = trimmed
        let chars = Array(trimmed)
        // 识别器偶尔会把前面识别过的字改写、让文本变短。这时如果硬夹游标，
        // 会一直认为「这句话早就发完了」，既不发临时结果也不提交，窗口就静止好几秒。
        // 所以一旦变短就直接重新对齐。
        if chars.count < emittedEnd {
            emittedEnd = 0
            runStartedAt = 0
        }
        emittedEnd = min(emittedEnd, chars.count)

        let (pieces, consumed) = SentenceSegmenter.cut(trimmed, maxRun: maxRunChars)
        for piece in pieces where piece.end > emittedEnd {
            emittedEnd = piece.end
            onFinal?(piece.text)
        }
        emittedEnd = min(max(emittedEnd, consumed), chars.count)

        let rest = emittedEnd < chars.count
            ? String(chars[emittedEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
            : ""
        if !rest.isEmpty {
            if runStartedAt == 0 { runStartedAt = CACurrentMediaTime() }
            onPartial?(rest)
            reportStatus("端侧识别中 · 当前句 \(rest.count) 字")

            // 这句话攒着不提交超过 2 秒（既没撞到字数上限、也没等到静音），
            // 就先切一段送出去：宁可翻半句，也别让字幕条钉在那儿不动。
            if rest.count >= 6, CACurrentMediaTime() - runStartedAt >= 2.0 {
                emittedEnd = chars.count
                runStartedAt = 0
                onFinal?(rest)
            }
        } else {
            runStartedAt = 0
            reportStatus("端侧识别中…")
        }

        // 安静 0.7 秒 → 当前这句就当说完了，立刻送去翻译，不等系统给 final。
        // 但如果尾巴太短（一两个字），再等一轮，别把半句话切出去。
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            for attempt in 0..<3 {
                try? await Task.sleep(nanoseconds: self?.silenceCommit ?? 700_000_000)
                guard let self, !Task.isCancelled else { return }
                let committed = await MainActor.run { () -> Bool in
                    guard self.running, !self.rawVolatile.isEmpty else { return false }
                    let all = Array(self.rawVolatile)
                    guard self.emittedEnd < all.count else { return false }
                    let tail = String(all[self.emittedEnd...]).trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !tail.isEmpty else { return false }
                    // 太短的尾巴等一下，除非已经等够两轮
                    if tail.count < 4, attempt < 2 { return false }
                    self.emittedEnd = all.count
                    self.onFinal?(tail)
                    return true
                }
                if committed { return }
            }
        }
    }
}

// MARK: - 外放声音增强

/// 手机外放 → 空气 → 麦克风，这一圈下来电平很低，识别器容易把它当噪音。
/// 这里在送进识别之前做四件事：
/// 1. 高通（90Hz）滤掉空调、车流、桌面共振这类只占电平、不带人声信息的低频；
/// 2. 噪声门：环境声明显低于人声时不放大，免得把底噪喂给识别器乱出字；
/// 3. 自动增益：把人声拉到识别器舒服的电平，弱就多拉、强就少拉，并做平滑；
/// 4. 软限幅：拉起来之后突然的大声不会爆音糊掉。
///
/// 注意：这里**没有**用系统的回声消除/语音通话模式。音源本身就是外放的声音，
/// 开了回声消除等于把我们想听的内容当成回声消掉。
final class MicBooster {

    private var hpPrevIn: Float = 0
    private var hpPrevOut: Float = 0
    private let hpCoef: Float

    /// 平滑后的电平包络
    private var env: Float = 0
    /// 底噪估计（只缓慢向下靠）
    private var noiseFloor: Float = 0.0008
    private var gain: Float = 1

    /// 最大放大倍数，由灵敏度档位决定
    let maxGain: Float
    /// 目标电平（RMS），约 -26 dBFS
    private let targetRMS: Float = 0.05

    init(sampleRate: Float, maxGain: Float) {
        let rate = max(sampleRate, 8000)
        self.maxGain = max(1, maxGain)
        let fc: Float = 90
        let dt: Float = 1 / rate
        let rc: Float = 1 / (2 * .pi * fc)
        self.hpCoef = rc / (rc + dt)
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        guard let data = buffer.floatChannelData else { return }
        let frames = Int(buffer.frameLength)
        let channels = Int(buffer.format.channelCount)
        guard frames > 0, channels > 0 else { return }

        // 用第一声道估当前电平
        let first = data[0]
        var sum: Float = 0
        for index in 0..<frames {
            let value = first[index]
            sum += value * value
        }
        let rms = sqrt(sum / Float(frames))

        // 包络：涨得快、落得慢，避免一句话中间被压缩掉
        env += (rms - env) * (rms > env ? 0.35 : 0.02)

        // 底噪跟踪：往下靠得快，往上靠得极慢
        if rms < noiseFloor {
            noiseFloor += (rms - noiseFloor) * 0.05
        } else {
            noiseFloor += (rms - noiseFloor) * 0.0004
        }
        noiseFloor = max(noiseFloor, 1e-5)

        // 噪声门：低于「底噪的 2.2 倍」就认为没人说话，不放大
        let gate = max(noiseFloor * 2.2, 0.0012)
        var desired: Float = 1
        if env > gate {
            desired = min(maxGain, max(1, targetRMS / max(env, 1e-5)))
        }
        gain += (desired - gain) * 0.25

        // 高通 + 增益 + 软限幅（第一声道顺带更新滤波器状态）
        for index in 0..<frames {
            let input = first[index]
            let filtered = hpCoef * (hpPrevOut + input - hpPrevIn)
            hpPrevIn = input
            hpPrevOut = filtered
            first[index] = Self.limit(filtered * gain)
        }

        if channels > 1 {
            let applied = gain
            for channel in 1..<channels {
                let samples = data[channel]
                for index in 0..<frames {
                    samples[index] = Self.limit(samples[index] * applied)
                }
            }
        }
    }

    /// 0.7 以下原样通过，往上逐渐压，最后顶在 0.99，避免削出刺耳方波
    private static func limit(_ value: Float) -> Float {
        let magnitude = abs(value)
        if magnitude <= 0.7 { return value }
        let sign: Float = value < 0 ? -1 : 1
        return sign * min(0.99, 0.7 + (magnitude - 0.7) * 0.35)
    }
}

// MARK: - 切句

/// 纯粹的文本切分逻辑：不管识别引擎怎么给，都保证一句一句往外发。
enum SentenceSegmenter {

    /// 句末标点
    private static let enders: Set<Character> = ["。", "！", "？", "!", "?", "…", "‼️", "⁉️"]
    /// 没有句末标点时允许断开的地方
    private static let softBreaks: Set<Character> = ["、", ",", "，", "；", ";", ":", "：", " ", "　", "・", "—"]

    struct Piece {
        let text: String
        /// 这句在原文本里的结束位置（不含）
        let end: Int
    }

    /// 把一段不断变长的文本切成「已说完的句子」
    /// - Parameters:
    ///   - maxRun: 一句最多多少字，超过就找软断点强制切
    /// - Returns: 切出来的句子，以及已消费到的字符位置
    static func cut(_ text: String, maxRun: Int) -> (pieces: [Piece], consumed: Int) {
        let chars = Array(text)
        var pieces: [Piece] = []
        var start = 0
        var index = 0

        func flush(_ end: Int) {
            let raw = String(chars[start...end]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !raw.isEmpty {
                pieces.append(Piece(text: raw, end: end + 1))
            }
            start = end + 1
        }

        while index < chars.count {
            let current = chars[index]

            if enders.contains(current) {
                // 连续的标点并进同一句
                var end = index
                while end + 1 < chars.count, enders.contains(chars[end + 1]) { end += 1 }
                flush(end)
                index = end + 1
                continue
            }

            // 太长又一直没有句末标点：退到最近的软断点，实在没有就硬切
            if index - start + 1 >= maxRun {
                var breakAt = -1
                var cursor = index
                while cursor > start + 5 {
                    if softBreaks.contains(chars[cursor]) { breakAt = cursor; break }
                    cursor -= 1
                }
                let end = breakAt >= 0 ? breakAt : index
                flush(end)
                index = max(start, end + 1)
                continue
            }

            index += 1
        }

        return (pieces, min(start, chars.count))
    }
}
#endif
