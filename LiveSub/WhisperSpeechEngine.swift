import Foundation
import AVFoundation
import WhisperKit

/// WhisperKit 端侧日语识别引擎。
///
/// 设计要点：
/// 1. 完全不依赖 Apple 的听写语言包 —— 模型由 WhisperKit 自己下载到 App 沙盒。
/// 2. 麦克风 16kHz 单声道进缓冲，每攒够一段就滑窗解码，只输出"变了的部分"当临时字幕。
/// 3. 说话停顿超过 0.8 秒就判定这句结束，交给上层去翻译。
/// 4. 所有对外回调都在主线程。
final class WhisperSpeechEngine {

    // MARK: 回调

    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    /// 模型准备进度 0~1，用来画进度条
    var onProgress: ((Double) -> Void)?

    // MARK: 内部状态

    private let audioEngine = AVAudioEngine()
    private let lock = NSLock()
    private var pipe: WhisperKit?
    private var running = false
    private var preparing = false
    private var decoding = false
    private var tapInstalled = false

    /// 16kHz 单声道缓冲
    private var buffer: [Float] = []
    private let targetFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                             sampleRate: 16_000,
                                             channels: 1,
                                             interleaved: false)
    private var converter: AVAudioConverter?

    /// 上一次送出的文本，用来只在变化时刷新字幕
    private var lastPartial = ""
    private var lastVoiceAt = Date()
    private var lastLevelTime: CFTimeInterval = 0
    private var modelReady = false

    /// 模型变体：small 约 250MB，日语够用且速度快；要更准可换 large-v3
    private var variant = "openai_whisper-small_216MB"
    private var ticker: Task<Void, Never>?

    private var logURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("whisper.log")
    }

    /// 首次加载过就留个标记，下次可以直接提示「已在缓存」
    private var readyMarker: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("model_ready_v1")
    }

    private func log(_ text: String) {
        let line = "\(Date())\(text)\n"
        NSLog("[WHISPER] %@", text)
        if let handle = try? FileHandle(forWritingTo: logURL) {
            handle.seekToEndOfFile()
            handle.write(line.data(using: .utf8) ?? Data())
            try? handle.close()
        } else {
            try? line.write(to: logURL, atomically: true, encoding: .utf8)
        }
    }

    /// 加载期间每秒刷一次状态，让人知道它在动、等了多久
    private func startTicker(cached: Bool) {
        ticker?.cancel()
        ticker = Task { [weak self] in
            var seconds = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self else { return }
                if self.modelReady || !self.running { return }
                seconds += 1
                let text: String
                if cached {
                    text = "正在加载内置日语模型…第 \(seconds) 秒"
                } else if seconds <= 8 {
                    text = "正在加载内置日语模型…"
                } else {
                    text = "首次启动要编译模型，已等 \(seconds) 秒（1～3 分钟属正常，请别退出）"
                }
                await MainActor.run { self.onStatus?(text) }
            }
        }
    }

    // MARK: 启停

    func start(variant: String = "openai_whisper-small_216MB") {
        guard !running else { return }
        self.variant = variant
        running = true
        lastPartial = ""
        lastVoiceAt = Date()

        SpeechEngine.requestMicPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                DispatchQueue.main.async { self.onError?("麦克风权限被拒绝：请到 设置 > 隐私与安全性 > 麦克风 打开。") }
                self.running = false
                return
            }
            if self.modelReady {
                self.beginAudio()
            } else {
                Task { await self.prepareModel() }
            }
        }
    }

    func stop() {
        ticker?.cancel()
        ticker = nil
        guard running else { return }
        running = false
        lock.lock()
        buffer.removeAll()
        lock.unlock()
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        onLevel?(0)
    }

    // MARK: 音频

    private func beginAudio() {
        do {
            let session = AVAudioSession.sharedInstance()
            // measurement：不做通话降噪，拾取音箱外放更清楚；mixWithOthers：别的 App 继续放声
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
        converter = AVAudioConverter(from: format, to: targetFormat ?? format)

        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }
        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            self?.handle(buffer: buffer)
        }
        tapInstalled = true

        audioEngine.prepare()
        do {
            try audioEngine.start()
            emitStatus("麦克风已开，开始听…")
        } catch {
            onError?("麦克风启动失败：\(error.localizedDescription)")
            running = false
        }
    }

    private func handle(buffer input: AVAudioPCMBuffer) {
        guard running else { return }
        reportLevel(of: input)

        guard let converted = convert(input) else { return }
        guard let channel = converted.floatChannelData?[0] else { return }
        let count = Int(converted.frameLength)
        guard count > 0 else { return }
        let chunk = Array(UnsafeBufferPointer(start: channel, count: count))

        lock.lock()
        buffer.append(contentsOf: chunk)
        // 只留最近 12 秒，避免内存一直涨
        let maxSamples = 16_000 * 12
        if buffer.count > maxSamples {
            buffer.removeFirst(buffer.count - maxSamples)
        }
        let filled = buffer.count
        lock.unlock()

        // 有声音就记一下时间，用来判断句子结束
        let rms = sqrt(chunk.reduce(0) { $0 + $1 * $1 } / Float(max(count, 1)))
        if rms > 0.012 { lastVoiceAt = Date() }

        // 攒够 2 秒就解一次
        if filled >= 32_000, !decoding {
            decodeChunk()
        }
    }

    private func convert(_ input: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard let targetFormat, let converter else { return nil }
        let ratio = targetFormat.sampleRate / input.format.sampleRate
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio + 64)
        guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return nil }

        var consumed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return input
        }
        if error != nil { return nil }
        return out.frameLength > 0 ? out : nil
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
        onLevel?(level)
    }

    // MARK: 模型

    private func prepareModel() async {
        if modelReady { return }
        guard !preparing else { return }
        preparing = true
        defer { preparing = false }

        let cached = FileManager.default.fileExists(atPath: readyMarker.path)
        log("prepare start, cached=\(cached)")
        startTicker(cached: cached)

        // 1) 优先用包里自带的模型（零下载）
        let bundled = Bundle.main.url(forResource: "openai_whisper-small_216MB",
                                      withExtension: nil,
                                      subdirectory: "WhisperModel")
        log("bundle folder = \(bundled?.path ?? "nil")")
        if let bundled {
            await MainActor.run { self.emitStatus(cached ? "正在加载内置日语模型…第 1 秒" : "正在加载内置日语模型…") }
            log("creating WhisperKitConfig")
            let started = Date()
            do {
                let config = WhisperKitConfig(modelFolder: bundled.path,
                                              verbose: false,
                                              logLevel: .error,
                                              load: true,
                                              download: false)
                log("WhisperKit init…")
                let instance = try await WhisperKit(config)
                log("WhisperKit ready in \(String(format: "%.1f", Date().timeIntervalSince(started)))s")
                try? Data("ok".utf8).write(to: self.readyMarker)
                await MainActor.run {
                    self.pipe = instance
                    self.modelReady = true
                    self.ticker?.cancel()
                    self.onProgress?(1)
                    self.emitStatus("内置日语模型就绪，开始听…")
                }
                self.beginAudio()
                return
            } catch {
                log("load failed: \(error)")
                await MainActor.run {
                    self.ticker?.cancel()
                    self.onError?("内置模型加载失败：\(error.localizedDescription)")
                    self.running = false
                }
                return
            }
        }

        // 2) 包里没有才联网下载
        emitStatus("正在下载日语识别模型（约 217MB），请保持网络…")
        do {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("WhisperModels", isDirectory: true)
            try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)

            let config = WhisperKitConfig(model: variant,
                                          downloadBase: base,
                                          verbose: false,
                                          logLevel: .error,
                                          load: true,
                                          download: true)
            let instance = try await WhisperKit(config)
            await MainActor.run {
                self.pipe = instance
                self.modelReady = true
                self.onProgress?(1)
                self.emitStatus("本地日语模型就绪，开始听…")
            }
        } catch {
            await MainActor.run {
                self.onError?("本地模型准备失败：\(error.localizedDescription)。请联网后重试，或换回系统识别。")
                self.running = false
            }
        }
    }

    // MARK: 解码

    private func decodeChunk() {
        guard let pipe, modelReady, running else { return }
        decoding = true

        lock.lock()
        let snapshot = buffer
        lock.unlock()

        Task {
            defer { decoding = false }
            do {
                let results = try await pipe.transcribe(audioArray: snapshot)
                let text = results.compactMap { $0.text }.joined()
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                await MainActor.run { self.handleDecoded(text) }
            } catch {
                await MainActor.run { self.emitStatus("本地识别出错：\(error.localizedDescription)", force: true) }
            }
        }
    }

    @MainActor
    private func handleDecoded(_ text: String) {
        guard running else { return }
        guard !text.isEmpty else { return }

        if text != lastPartial {
            lastPartial = text
            onPartial?(text)
            emitStatus("本地识别：\(text.count) 字")
        }

        // 静音超过 0.8 秒 → 这句说完了
        if Date().timeIntervalSince(lastVoiceAt) > 0.8 {
            onFinal?(text)
            lastPartial = ""
            lock.lock()
            buffer.removeAll()
            lock.unlock()
        }
    }

    // MARK: 状态

    private func emitStatus(_ text: String, force: Bool = false) {
        if Thread.isMainThread {
            onStatus?(text)
        } else {
            DispatchQueue.main.async { [weak self] in self?.onStatus?(text) }
        }
        _ = force
    }
}
