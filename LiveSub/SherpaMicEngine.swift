import Foundation
import AVFoundation
import QuartzCore

/// 打包在 App 里的日语识别引擎（sherpa-onnx + Moonshine tiny-ja）。
///
/// 和系统识别最大的区别：模型跟着安装包一起装到手机上，不联网、不下载、不受地区限制，
/// 也不把声音送出手机。识别本身是非流式的，这里用「边听边把当前这段重跑一遍」的办法
/// 做成接近流式的效果，每 0.7 秒刷一次当前句。
final class SherpaMicEngine {

    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onStatus: ((String) -> Void)?
    var onError: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?

    private let sampleRate: Double = 16_000
    private let engine = AVAudioEngine()
    private let workQueue = DispatchQueue(label: "livesub.sherpa", qos: .userInitiated)
    private var recognizer: OpaquePointer?
    private var running = false
    private var tapInstalled = false

    /// 当前这句还在说的音频（16k 单声道 float）
    private var segment: [Float] = []
    private var silenceFrames = 0
    private var lastPreviewAt: CFTimeInterval = 0
    private var previewBusy = false
    private var generation = 0

    /// 静音判定：每 0.1 秒一帧
    private let frameLength = 1_600
    private let silenceRMS: Float = 0.004
    private let silenceNeedFrames = 5          // 0.5 秒没声 → 收句
    private let previewInterval: CFTimeInterval = 0.7
    private let maxSegmentSeconds: Double = 6  // 一句攒太久就强制收

    // MARK: - 启动

    func start() {
        guard !running else { return }
        guard loadRecognizer() else { return }
        running = true
        onStatus?("本机识别（打包模型）启动中…")

        AVAudioSession.sharedInstance().requestRecordPermission { [weak self] ok in
            guard let self else { return }
            guard ok else {
                DispatchQueue.main.async {
                    self.onError?("麦克风权限被拒绝：到 设置 > 隐私与安全性 > 麦克风 打开。")
                    self.running = false
                }
                return
            }
            DispatchQueue.main.async { self.openAudio() }
        }
        SpeechEngine.requestSpeechPermission { _ in }   // 只是把权限弹窗顺序固定下来
    }

    func stop() {
        guard running else { return }
        running = false
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        onLevel?(0)
        let rec = recognizer
        recognizer = nil
        if let rec { SherpaOnnxDestroyOfflineRecognizer(rec) }
        segment.removeAll()
        previewBusy = false
    }

    // MARK: - 模型

    private func modelPath(_ name: String, _ ext: String) -> String? {
        Bundle.main.path(forResource: name, ofType: ext, inDirectory: "models")
    }

    private func loadRecognizer() -> Bool {
        guard let encoder = modelPath("encoder_model", "ort"),
              let decoder = modelPath("decoder_model_merged", "ort"),
              let tokens = modelPath("tokens", "txt") else {
            onError?("安装包里没找到识别模型，请重新装一次。")
            return false
        }

        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(sampleRate)
        config.feat_config.feature_dim = 80
        config.model_config.moonshine.encoder = Self.dup(encoder)
        config.model_config.moonshine.uncached_decoder = Self.dup(decoder)
        config.model_config.moonshine.cached_decoder = Self.dup(decoder)
        config.model_config.tokens = Self.dup(tokens)
        config.model_config.num_threads = 2
        config.model_config.provider = Self.dup("cpu")
        config.model_config.debug = 0
        config.decoding_method = Self.dup("greedy_search")

        guard let rec = SherpaOnnxCreateOfflineRecognizer(&config) else {
            onError?("识别模型加载失败。")
            return false
        }
        recognizer = rec
        return true
    }

    /// C 字符串要活到 recognizer 建好为止，这里统一分配、进程内不回收（一次性几十字节）
    private static func dup(_ s: String) -> UnsafePointer<CChar>? {
        guard let c = strdup(s) else { return nil }
        return UnsafePointer(c)
    }

    // MARK: - 音频

    private func openAudio() {
        guard running else { return }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord,
                                    mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetooth, .mixWithOthers])
            try session.setActive(true)
        } catch {
            onError?("麦克风占用失败：\(error.localizedDescription)")
            running = false
            return
        }

        let input = engine.inputNode
        let inFormat = input.inputFormat(forBus: 0)
        guard inFormat.sampleRate > 0 else {
            onError?("没拿到可用的麦克风。")
            running = false
            return
        }

        guard let outFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                            sampleRate: sampleRate,
                                            channels: 1,
                                            interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            onError?("音频格式转换不可用。")
            running = false
            return
        }
        converter.sampleRateConverterQuality = .max

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2_048, format: inFormat) { [weak self] buffer, _ in
            guard let self, self.running else { return }
            let ratio = self.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: capacity) else { return }
            var error: NSError?
            var fed = false
            converter.convert(to: converted, error: &error) { _, status in
                if fed {
                    status.pointee = .noDataNow
                    return nil
                }
                fed = true
                status.pointee = .haveData
                return buffer
            }
            if error == nil, let data = converted.floatChannelData?[0] {
                let count = Int(converted.frameLength)
                if count > 0 {
                    let chunk = Array(UnsafeBufferPointer(start: data, count: count))
                    self.consume(chunk)
                }
            }
        }
        tapInstalled = true

        do {
            engine.prepare()
            try engine.start()
            onStatus?("本机识别中（打包模型，不联网）")
        } catch {
            onError?("麦克风启动失败：\(error.localizedDescription)")
            running = false
        }
    }

    // MARK: - 切句 + 识别

    private func consume(_ samples: [Float]) {
        guard running else { return }

        // 归一化：外放声音小的时候把电平抬起来，太响的削一下
        var peak: Float = 0
        for v in samples { peak = max(peak, abs(v)) }
        var gain: Float = 1
        if peak > 0.0005 { gain = min(8, max(0.6, 0.25 / peak)) }
        var boosted = samples
        if gain != 1 {
            for i in boosted.indices { boosted[i] = max(-1, min(1, boosted[i] * gain)) }
        }
        onLevel?(min(1, peak * 6))
        segment.append(contentsOf: boosted)

        let frame = frameLength
        var idx = 0
        while boosted.count - idx >= frame {
            var sum: Float = 0
            for j in idx..<(idx + frame) { sum += boosted[j] * boosted[j] }
            let rms = (sum / Float(frame)).squareRoot()
            idx += frame
            if rms < silenceRMS {
                silenceFrames += 1
                if silenceFrames == silenceNeedFrames {
                    commit(final: true)
                }
            } else {
                silenceFrames = 0
            }
        }

        let seconds = Double(segment.count) / sampleRate
        if seconds > maxSegmentSeconds {
            commit(final: true)
            return
        }

        let now = CACurrentMediaTime()
        if seconds > 0.7, now - lastPreviewAt >= previewInterval, !previewBusy {
            lastPreviewAt = now
            let snapshot = segment
            let gen = generation
            previewBusy = true
            workQueue.async { [weak self] in
                guard let self else { return }
                let text = self.recognize(snapshot)
                DispatchQueue.main.async {
                    self.previewBusy = false
                    guard gen == self.generation, self.running else { return }
                    let clean = Self.clean(text)
                    if !clean.isEmpty { self.onPartial?(clean) }
                }
            }
        }
    }

    private func commit(final: Bool) {
        let snapshot = segment
        segment.removeAll(keepingCapacity: true)
        silenceFrames = 0
        generation += 1
        guard !snapshot.isEmpty else { return }
        guard Double(snapshot.count) / sampleRate > 0.35 else { return }
        workQueue.async { [weak self] in
            guard let self else { return }
            let text = self.recognize(snapshot)
            let clean = Self.clean(text)
            guard !clean.isEmpty else { return }
            DispatchQueue.main.async {
                guard self.running else { return }
                self.onFinal?(clean)
            }
        }
    }

    private func recognize(_ samples: [Float]) -> String {
        guard let recognizer, !samples.isEmpty else { return "" }
        guard let stream = SherpaOnnxCreateOfflineStream(recognizer) else { return "" }
        samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return }
            SherpaOnnxAcceptWaveformOffline(stream, Int32(sampleRate), base, Int32(buf.count))
        }
        SherpaOnnxDecodeOfflineStream(recognizer, stream)
        var text = ""
        if let result = SherpaOnnxGetOfflineStreamResult(stream) {
            if let p = result.pointee.text {
                text = String(cString: p)
            }
            SherpaOnnxDestroyOfflineRecognizerResult(result)
        }
        SherpaOnnxDestroyOfflineStream(stream)
        return text
    }

    /// SenseVoice 这类模型会在开头塞语言/情绪标签，顺手清掉
    private static func clean(_ raw: String) -> String {
        var text = raw
        while let start = text.firstIndex(of: "<"), let end = text[start...].firstIndex(of: ">") {
            text.removeSubrange(start...end)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
