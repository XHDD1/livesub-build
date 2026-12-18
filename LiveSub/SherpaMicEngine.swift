import Foundation
import AVFoundation
import QuartzCore

/// 打包在 App 里的日语识别引擎（sherpa-onnx + SenseVoice 日语）。
///
/// 模型跟着安装包一起装进手机，不联网、不下载、不受地区限制，声音也不出手机。
/// 模型是非流式的，这里靠「边听边把当前这段重跑一遍」做成接近流式的效果。
///
/// v28 两个关键点：
/// 1) 模型加载挪到后台线程，主线程不再被 200MB 级的模型卡住（否则画中画根本来不及起来）。
/// 2) 加了语音活动检测：没说话时根本不往识别器送音频——以前把底噪放大后当人声送去识别，
///    模型会凭空编出「这个。」这种短句。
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
    private var converting: AVAudioConverter?
    private var outFormat: AVAudioFormat?

    /// 当前这句还在说的音频（16k 单声道 float）
    private var segment: [Float] = []
    /// 还没凑满一帧的零头
    private var pending: [Float] = []
    /// 说话前的预卷，避免把第一个字切掉
    private var preRoll: [Float] = []

    private var speaking = false
    private var aboveFrames = 0
    private var silenceFrames = 0
    private var noiseFloor: Float = 0.0015
    private var lastPreviewAt: CFTimeInterval = 0
    private var previewBusy = false
    private var generation = 0
    private var lastAccepted = ""

    /// 每 0.1 秒一帧
    private let frameLength = 1_600
    /// 收句需要连续多少帧安静（0.6 秒）
    private let silenceNeedFrames = 6
    /// 说话前留多少帧（0.4 秒）
    private let preRollFrames = 4
    private let previewInterval: CFTimeInterval = 0.9
    private let maxSegmentSeconds: Double = 5
    private let minUtteranceSeconds: Double = 0.65
    private let minPreviewSeconds: Double = 0.9
    /// 识别器看不懂的底噪，会把电平抬到这么响再送进去
    private let targetPeak: Float = 0.35

    // MARK: - 启动

    func start() {
        guard !running else { return }
        running = true
        onStatus?("本机识别模型加载中…")

        // 200MB 以上的模型，绝不能在主线程加载：那会把界面和画中画一起卡死
        workQueue.async { [weak self] in
            guard let self else { return }
            let ok = self.loadRecognizer()
            DispatchQueue.main.async {
                guard self.running else { return }
                guard ok else { return }
                self.onStatus?("本机模型已就绪")
                self.requestPermissionThenAudio()
            }
        }
    }

    private func requestPermissionThenAudio() {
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
        preRoll.removeAll()
        pending.removeAll()
        speaking = false
        aboveFrames = 0
        previewBusy = false
    }

    // MARK: - 模型

    private func modelPath(_ name: String, _ ext: String) -> String? {
        Bundle.main.path(forResource: name, ofType: ext, inDirectory: "models")
    }

    private func loadRecognizer() -> Bool {
        guard let model = modelPath("model.int8", "onnx"),
              let tokens = modelPath("tokens", "txt") else {
            onError?("安装包里没找到识别模型，请重新装一次。")
            return false
        }

        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = Int32(sampleRate)
        config.feat_config.feature_dim = 80
        config.model_config.sense_voice.model = Self.dup(model)
        config.model_config.sense_voice.language = Self.dup("ja")
        config.model_config.sense_voice.use_itn = 1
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

        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: sampleRate,
                                         channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: inFormat, to: target) else {
            onError?("音频格式转换不可用。")
            running = false
            return
        }
        converter.sampleRateConverterQuality = .max
        outFormat = target
        converting = converter

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 2_048, format: inFormat) { [weak self] buffer, _ in
            guard let self, self.running else { return }
            let ratio = self.sampleRate / inFormat.sampleRate
            let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 64
            guard let converted = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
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

    // MARK: - 语音活动检测 + 切句

    private func consume(_ samples: [Float]) {
        guard running else { return }

        var peak: Float = 0
        for v in samples { peak = max(peak, abs(v)) }
        onLevel?(min(1, peak * 6))

        pending.append(contentsOf: samples)
        var index = 0
        while pending.count - index >= frameLength {
            let frame = Array(pending[index..<(index + frameLength)])
            index += frameLength
            processFrame(frame)
        }
        if index > 0 {
            pending.removeFirst(index)
            // 别让零头无限涨（正常一帧就是 1600 个样本）
            if pending.count > frameLength * 4 { pending.removeFirst(pending.count - frameLength * 4) }
        }
    }

    private func processFrame(_ frame: [Float]) {
        var sum: Float = 0
        for v in frame { sum += v * v }
        let rms = (sum / Float(frame.count)).squareRoot()
        let threshold = max(Float(0.006), noiseFloor * 3.0)

        // 没在说话：只滚动记录环境底噪，并留一点预卷
        if !speaking {
            if rms < threshold {
                noiseFloor = max(0.0006, noiseFloor * 0.985 + rms * 0.015)
            }
            preRoll.append(contentsOf: frame)
            let maxPre = frameLength * preRollFrames
            if preRoll.count > maxPre { preRoll.removeFirst(preRoll.count - maxPre) }

            if rms > threshold {
                aboveFrames += 1
                if aboveFrames >= 2 {
                    speaking = true
                    aboveFrames = 0
                    silenceFrames = 0
                    segment = preRoll
                    segment.append(contentsOf: frame)
                    preRoll.removeAll(keepingCapacity: true)
                }
            } else {
                aboveFrames = 0
            }
            return
        }

        // 正在说话
        segment.append(contentsOf: frame)
        if rms > threshold { silenceFrames = 0 } else { silenceFrames += 1 }

        if silenceFrames >= silenceNeedFrames {
            commit()
            return
        }

        let seconds = Double(segment.count) / sampleRate
        if seconds > maxSegmentSeconds {
            commit()
            return
        }

        let now = CACurrentMediaTime()
        if seconds > minPreviewSeconds, now - lastPreviewAt >= previewInterval, !previewBusy {
            lastPreviewAt = now
            let snapshot = Self.trimEdges(segment, threshold: threshold, frame: frameLength)
            guard Double(snapshot.count) / sampleRate > 0.5 else { return }
            let gen = generation
            previewBusy = true
            workQueue.async { [weak self] in
                guard let self else { return }
                let text = self.recognize(Self.applyGain(snapshot, targetPeak: self.targetPeak))
                DispatchQueue.main.async {
                    self.previewBusy = false
                    guard gen == self.generation, self.running else { return }
                    guard let clean = self.accept(text, duration: Double(snapshot.count) / self.sampleRate, isFinal: false) else { return }
                    self.onPartial?(clean)
                }
            }
        }
    }

    private func commit() {
        let duration = Double(segment.count) / sampleRate
        let threshold = max(Float(0.006), noiseFloor * 3.0)
        let snapshot = Self.trimEdges(segment, threshold: threshold, frame: frameLength)

        segment.removeAll(keepingCapacity: true)
        preRoll.removeAll(keepingCapacity: true)
        speaking = false
        aboveFrames = 0
        silenceFrames = 0
        generation += 1

        guard duration >= minUtteranceSeconds, Double(snapshot.count) / sampleRate >= minUtteranceSeconds else { return }

        workQueue.async { [weak self] in
            guard let self else { return }
            let text = self.recognize(Self.applyGain(snapshot, targetPeak: self.targetPeak))
            DispatchQueue.main.async {
                guard self.running else { return }
                guard let clean = self.accept(text, duration: duration, isFinal: true) else { return }
                self.onFinal?(clean)
            }
        }
    }

    /// 收句和预览共用的过滤：宁可少一句，也别把「这个。」这种凭空编的句子塞进字幕
    private func accept(_ raw: String, duration: Double, isFinal: Bool) -> String? {
        let text = Self.clean(raw)
        let stripped = text.trimmingCharacters(in: CharacterSet.punctuationCharacters
            .union(.whitespacesAndNewlines).union(.symbols))
        guard stripped.count >= 2 else { return nil }

        // 太短的片段基本是模型在凑数
        if duration < 1.0, stripped.count <= 3 { return nil }
        if Self.hallucinations.contains(stripped) { return nil }
        if isFinal, !lastAccepted.isEmpty, text == lastAccepted { return nil }
        if isFinal { lastAccepted = text }
        return text
    }

    /// 静音底噪常见的「凭空句子」
    private static let hallucinations: Set<String> = [
        "这个", "那个", "嗯嗯", "谢谢观看", "谢谢大家", "字幕由", "请不吝点赞",
        "ご視聴ありがとうございました", "ご視聴ありがとうございます",
        "チャンネル登録お願いします", "おやすみなさい"
    ]

    // MARK: - 识别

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

    /// 切掉首尾的静音（SenseVoice 对头尾静音比较敏感）
    private static func trimEdges(_ samples: [Float], threshold: Float, frame: Int) -> [Float] {
        guard samples.count > frame * 2 else { return samples }

        func frameRMS(_ start: Int) -> Float {
            let end = min(samples.count, start + frame)
            guard end > start else { return 0 }
            var sum: Float = 0
            for i in start..<end { sum += samples[i] * samples[i] }
            return (sum / Float(end - start)).squareRoot()
        }

        let lowLimit = max(Float(0.004), threshold * 0.7)
        var start = 0
        while start + frame * 2 < samples.count, frameRMS(start) < lowLimit { start += frame }
        var end = samples.count
        while end - frame * 2 > start, frameRMS(end - frame) < lowLimit { end -= frame }
        if end - start < frame { return samples }
        return Array(samples[start..<end])
    }

    /// 外放声音小的时候把电平抬起来（只作用于送识别的那一份，不影响静音判定）
    private static func applyGain(_ samples: [Float], targetPeak: Float) -> [Float] {
        var peak: Float = 0
        for v in samples { peak = max(peak, abs(v)) }
        guard peak > 0.0008 else { return samples }
        let gain = min(6, max(0.8, targetPeak / peak))
        guard gain > 1.05 else { return samples }
        var out = samples
        for i in out.indices { out[i] = max(-1, min(1, out[i] * gain)) }
        return out
    }

    /// SenseVoice 会在开头塞语言/情绪标签，顺手清掉
    private static func clean(_ raw: String) -> String {
        var text = raw
        while let start = text.firstIndex(of: "<"), let end = text[start...].firstIndex(of: ">") {
            text.removeSubrange(start...end)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
