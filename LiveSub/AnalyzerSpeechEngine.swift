#if swift(>=6.2)
import Foundation
import AVFoundation
import Speech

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

    private let audioEngine = AVAudioEngine()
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

    /// 当前这句话已经吐出来的文本，用来判断「不再增长 1.8 秒」就当作一句结束
    private var liveText = ""
    private var commitTask: Task<Void, Never>?

    // MARK: 支持性探测

    /// 这个语言能不能用 SpeechTranscriber（不要求已经下载资源）
    static func supports(localeID: String) async -> Bool {
        let locale = Locale(identifier: localeID)
        let supported = await SpeechTranscriber.supportedLocales
        let wanted = locale.identifier(.bcp47)
        return supported.contains { $0.identifier(.bcp47) == wanted }
    }

    // MARK: 启停

    func start(localeID: String) {
        guard !running else { return }
        running = true
        liveText = ""

        SpeechEngine.requestSpeechPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                DispatchQueue.main.async { self.onError?("语音识别权限被拒绝：请到 设置 > 隐私与安全性 > 语音识别 打开。") }
                self.running = false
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
        commitTask?.cancel()
        commitTask = nil
        resultsTask?.cancel()
        resultsTask = nil

        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }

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
            self.onStatus?("端侧识别中…")
            self.startAudio()
        }
    }

    // MARK: 麦克风

    private func startAudio() {
        guard running else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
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
        if let analyzerFormat {
            converter = AVAudioConverter(from: format, to: analyzerFormat)
        }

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
        reportLevel(of: buffer)

        guard let analyzerFormat, let converter else { return }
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
        onLevel?(Float(max(0, min(1, (db + 55) / 55))))
    }

    // MARK: 结果处理（三层：临时 → 稳定短语 → 整句）

    @MainActor
    private func handleResult(text: String, isFinal: Bool) {
        guard running else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isFinal {
            commitTask?.cancel()
            commitTask = nil
            liveText = ""
            onFinal?(trimmed)
            return
        }

        onPartial?(trimmed)
        liveText = trimmed
        onStatus?("端侧识别：\(trimmed.count) 字")

        // 1.8 秒不再增长 → 当成一句说完，先送去翻译，不等系统给 final
        commitTask?.cancel()
        commitTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            guard let self, !Task.isCancelled, self.running else { return }
            let text = self.liveText
            guard !text.isEmpty else { return }
            self.liveText = ""
            await MainActor.run { self.onFinal?(text) }
        }
    }
}
#endif
