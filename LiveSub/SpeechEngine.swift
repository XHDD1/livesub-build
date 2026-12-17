import Foundation
import AVFoundation
import Speech

/// 音频来源：麦克风拾音，或屏幕广播抓到的系统音频
enum AudioFeed {
    case microphone
    case broadcast
}

/// 麦克风实时识别引擎。
///
/// 设计要点：
/// 1. iOS 没有「内录其他 App 声音」的接口，所以这里用麦克风拾取外放的声音（跟华为那套在 iOS 上的等效做法）。
/// 2. 音频会话用 .playAndRecord + .mixWithOthers，保证别的 App（B 站 / YouTube / 网课）还能继续放声。
/// 3. SFSpeechRecognizer 单次识别有 1 分钟左右的上限，说完一句（isFinal）后自动换新请求，做到连续不间断。
/// 4. 所有对外回调都在主线程。
final class SpeechEngine {

    // MARK: - 回调

    var onPartial: ((String) -> Void)?
    var onFinal: ((String) -> Void)?
    var onLevel: ((Float) -> Void)?
    var onError: ((String) -> Void)?
    /// 调试用：把内部状态实时吐给界面/画中画，方便定位「没字」卡在哪一步
    var onStatus: ((String) -> Void)?

    // MARK: - 内部状态

    private let audioEngine = AVAudioEngine()
    private var recognizer: SFSpeechRecognizer?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?

    private let lock = NSLock()
    private var isRunning = false
    /// 最后一次拿到识别结果的时间，用来做卡死看门狗
    private var lastResultAt = Date()
    private var watchdog: Timer?
    private var currentLevel: Float = 0
    private var tapInstalled = false
    private var generation = 0
    private var phrases: [String] = []
    private var gain: Float = 1
    private var preferOnDevice = true
    private var feed: AudioFeed = .microphone
    private var pumpTimer: DispatchSourceTimer?
    /// 系统音频模式下主 App 必须一直活着，靠一条近似静音的音轨吊住进程
    private var keepAlivePlayer: AVAudioPlayer?
    private let pumpQueue = DispatchQueue(label: "livesub.audiopump", qos: .userInitiated)
    private let pipeFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: AudioPipe.sampleRate,
                                           channels: 1,
                                           interleaved: false)
    private var lastLevelTime: CFTimeInterval = 0
    private var lastStatusTime: CFTimeInterval = 0
    private var statusBuffer: String = ""
    private var micLevelShown: Int = -1
    private var observers: [NSObjectProtocol] = []
    /// 连续失败次数（用来判断是不是端侧模型缺失、或者彻底跑不起来）
    private var consecutiveErrors = 0
    /// 端侧识别已经失败过一次，本次会话强制走在线识别
    private var forcedOnline = false

    // MARK: - 权限

    /// 只申请语音识别权限（系统音频模式下不需要麦克风）
    static func requestSpeechPermission(_ completion: @escaping (Bool) -> Void) {
        SFSpeechRecognizer.requestAuthorization { status in
            let granted = status == .authorized
            if Thread.isMainThread { completion(granted) } else { DispatchQueue.main.async { completion(granted) } }
        }
    }

    /// 麦克风权限
    static func requestMicPermission(_ completion: @escaping (Bool) -> Void) {
        if #available(iOS 17.0, *) {
            AVAudioApplication.requestRecordPermission { granted in
                if Thread.isMainThread { completion(granted) } else { DispatchQueue.main.async { completion(granted) } }
            }
        } else {
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                if Thread.isMainThread { completion(granted) } else { DispatchQueue.main.async { completion(granted) } }
            }
        }
    }

    // MARK: - 启停

    func start(localeID: String, phrases: [String], gain: Float = 1, preferOnDevice: Bool = true, feed: AudioFeed = .microphone) {
        self.phrases = phrases
        self.gain = min(max(gain, 1), 3)
        // 先试端侧；端侧不可用会由 forcedOnline 自动转在线
        self.preferOnDevice = preferOnDevice
        self.feed = feed
        self.consecutiveErrors = 0
        self.forcedOnline = false

        SpeechEngine.requestSpeechPermission { [weak self] granted in
            guard let self else { return }
            guard granted else {
                self.onError?("语音识别权限被拒绝。请到 设置 > 隐私与安全性 > 语音识别 中打开后重试。")
                return
            }
            if feed == .microphone {
                SpeechEngine.requestMicPermission { micGranted in
                    guard micGranted else {
                        self.onError?("麦克风权限被拒绝。请到 设置 > 隐私与安全性 > 麦克风 中打开后重试。")
                        return
                    }
                    self.beginMicrophone(localeID: localeID)
                }
            } else {
                self.beginBroadcast(localeID: localeID)
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        generation += 1
        stopPump()
        stopKeepAlive()

        task?.cancel()
        task = nil

        lock.lock()
        let pending = request
        request = nil
        lock.unlock()
        pending?.endAudio()

        watchdog?.invalidate()
        watchdog = nil
        teardownAudioGraph()
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        removeObservers()
        onLevel?(0)
    }

    // MARK: - 启动流程

    private func beginMicrophone(localeID: String) {
        guard !isRunning else { return }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else {
            onError?("「\(SubtitleLanguage.find(localeID).title)」的语音识别当前不可用。请检查网络，或在 设置 > 通用 > 键盘 > 听写 中开启后重试。")
            return
        }
        recognizer = rec

        do {
            let session = AVAudioSession.sharedInstance()
            // mixWithOthers：别的 App 继续放声；defaultToSpeaker：我们自己的（空）输出走扬声器
            // measurement：关掉系统那套通话降噪/自动增益，拾取音箱外放的声音明显更清楚
            try session.setCategory(.playAndRecord, mode: .measurement, options: [.mixWithOthers, .defaultToSpeaker])
            try session.setPreferredIOBufferDuration(0.02)
            try session.setActive(true)
        } catch {
            onError?("音频会话初始化失败：\(error.localizedDescription)")
            return
        }

        isRunning = true
        generation += 1
        startRecognitionRequest()

        do {
            try startAudioGraph()
        } catch {
            isRunning = false
            onError?("麦克风启动失败：\(error.localizedDescription)")
            return
        }
        observeNotifications()
        startWatchdog()
    }

    private func startAudioGraph() throws {
        let input = audioEngine.inputNode
        let format = input.inputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NSError(domain: "LiveSub", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "没有可用的麦克风输入（可能被其他 App 占用）"])
        }

        if tapInstalled {
            input.removeTap(onBus: 0)
            tapInstalled = false
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            self.lock.lock()
            let current = self.request
            self.lock.unlock()
            // 低语场景：先把音量抬起来再喂给识别器
            current?.append(self.boosted(buffer) ?? buffer)
            self.reportLevel(of: buffer)
        }
        tapInstalled = true

        audioEngine.prepare()
        try audioEngine.start()
    }

    /// 卡死看门狗：12 秒没有任何识别结果，但麦克风有声音，就重开一次请求
    private func startWatchdog() {
        watchdog?.invalidate()
        lastResultAt = Date()
        watchdog = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            guard let self, self.isRunning else { return }
            guard Date().timeIntervalSince(self.lastResultAt) > 12 else { return }
            guard self.currentLevel > 0.06 else { return }
            self.lastResultAt = Date()
            self.emitStatus("识别卡住了，正在重新连接…", force: true)
            self.restart(after: 0.1)
        }
    }

    private func teardownAudioGraph() {
        if tapInstalled {
            audioEngine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if audioEngine.isRunning { audioEngine.stop() }
    }

    // MARK: - 识别请求

    private func startRecognitionRequest() {
        guard isRunning, let recognizer else { return }
        task?.cancel()

        let req = SFSpeechAudioBufferRecognitionRequest()
        req.shouldReportPartialResults = true
        req.taskHint = .dictation
        req.addsPunctuation = true
        if !phrases.isEmpty { req.contextualStrings = phrases }
        if preferOnDevice, !forcedOnline, recognizer.supportsOnDeviceRecognition {
            req.requiresOnDeviceRecognition = true
            emitStatus("端侧识别中…")
        } else {
            req.requiresOnDeviceRecognition = false
            emitStatus("在线识别中（本机暂无日语离线包）", force: true)
        }

        lock.lock()
        request = req
        lock.unlock()

        generation += 1
        let gen = generation

        task = recognizer.recognitionTask(with: req) { [weak self] result, error in
            DispatchQueue.main.async {
                self?.handle(result: result, error: error, gen: gen)
            }
        }
    }

    private func handle(result: SFSpeechRecognitionResult?, error: Error?, gen: Int) {
        guard isRunning, gen == generation else { return }

        if let result {
            consecutiveErrors = 0
            lastResultAt = Date()
            let text = result.bestTranscription.formattedString
            emitStatus("已识别 \(text.count) 字")
            if result.isFinal {
                onFinal?(text)
                restart(after: 0.05)
            } else {
                onPartial?(text)
            }
            return
        }

        if error != nil {
            consecutiveErrors += 1
            let message = error?.localizedDescription ?? "未知"

            // 端侧连挂两次 → 说明本机没有日语离线包，改走在线识别，别死磕
            if preferOnDevice, consecutiveErrors >= 2 {
                preferOnDevice = false
                forcedOnline = true
                consecutiveErrors = 0
                emitStatus("本机没有日语离线包，已自动切在线识别", force: true)
                restart(after: 0.3)
                return
            }

            if preferOnDevice {
                emitStatus("端侧识别出错(\(consecutiveErrors))：\(message)", force: true)
            } else {
                emitStatus("在线识别中断，正在重连（第 \(consecutiveErrors) 次）", force: true)
            }
            // 无论在线还是端侧，都只是重开请求，不停止听
            restart(after: 0.35)
        }
    }

    /// 让旧请求的回调立即失效，然后重新开一个识别请求（连续识别不断流）
    private func restart(after delay: TimeInterval) {
        guard isRunning else { return }
        generation += 1
        let gen = generation

        lock.lock()
        let old = request
        request = nil
        lock.unlock()
        old?.endAudio()
        task?.cancel()
        task = nil

        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.isRunning, self.generation == gen else { return }
            self.startRecognitionRequest()
        }
    }

    // MARK: - 系统音频（屏幕广播）

    /// 广播模式：音频由扩展写进 App Group，这里只负责不停地取出来喂给识别器
    private func beginBroadcast(localeID: String) {
        guard !isRunning else { return }
        guard let rec = SFSpeechRecognizer(locale: Locale(identifier: localeID)), rec.isAvailable else {
            onError?("「\(SubtitleLanguage.find(localeID).title)」的语音识别当前不可用。请检查网络，或在 设置 > 通用 > 键盘 > 听写 中开启后重试。")
            return
        }
        recognizer = rec
        // 广播模式下不设置 .playAndRecord，迅雷自己放自己的，我们不抢音频会话
        isRunning = true
        generation += 1
        startKeepAlive()
        startRecognitionRequest()
        startPump()

        DispatchQueue.main.asyncAfter(deadline: .now() + 2.0) { [weak self] in
            guard let self, self.isRunning, self.feed == .broadcast else { return }
            guard AudioPipeListener.shared.isReceiving else {
                self.onError?("没收到系统音频。请回 App 的设置页，点「开始屏幕广播」那个图标，选「LiveSub 声音采集」，再回来点开始。")
                return
            }
        }
    }

    private func startPump() {
        stopPump()
        let timer = DispatchSource.makeTimerSource(queue: pumpQueue)
        timer.schedule(deadline: .now() + 0.08, repeating: 0.08, leeway: .milliseconds(20))
        timer.setEventHandler { [weak self] in self?.pumpOnce() }
        pumpTimer = timer
        timer.resume()
    }

    private func stopPump() {
        pumpTimer?.cancel()
        pumpTimer = nil
    }

    private func pumpOnce() {
        guard isRunning, feed == .broadcast else { return }
        let samples = AudioPipeListener.shared.drain()
        guard !samples.isEmpty, let buffer = makePipeBuffer(from: samples) else { return }
        lock.lock()
        let current = request
        lock.unlock()
        current?.append(buffer)
        report(levelOf: samples)
    }

    private func makePipeBuffer(from samples: [Int16]) -> AVAudioPCMBuffer? {
        guard let format = pipeFormat,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        for index in 0..<samples.count {
            channel[index] = Float(samples[index]) / 32_767
        }
        return buffer
    }

    private func report(levelOf samples: [Int16]) {
        let now = CACurrentMediaTime()
        guard now - lastLevelTime > 0.05 else { return }
        lastLevelTime = now

        var sum: Double = 0
        for sample in samples {
            let value = Double(sample) / 32_767
            sum += value * value
        }
        let rms = sqrt(sum / Double(max(samples.count, 1)))
        let db = 20 * log10(rms + 1e-7)
        let level = Float(max(0, min(1, (db + 55) / 55)))
        currentLevel = level
        onLevel?(level)
        let percent = Int(level * 100)
        if percent != micLevelShown, percent == 0 || percent >= micLevelShown + 5 || percent <= micLevelShown - 5 {
            micLevelShown = percent
            let hint = percent < 6 ? "（太小声，把音量开大）" : ""
            emitStatus("麦克风在听 · 音量 \(percent)%\(hint)")
        }
    }

    // MARK: - 电平

    /// 拾音增益：把麦克风采样整体放大（并限幅），用来对付耳语、气声、小声说话
    private func boosted(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard gain > 1.001, let source = buffer.floatChannelData else { return nil }
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength),
              let destination = copy.floatChannelData else { return nil }

        copy.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        let frames = Int(buffer.frameLength)

        for channel in 0..<channels {
            let src = source[channel]
            let dst = destination[channel]
            for index in 0..<frames {
                let value = src[index] * gain
                dst[index] = Swift.min(1, Swift.max(-1, value))
            }
        }
        return copy
    }

    private func emitStatus(_ text: String, force: Bool = false) {
        let now = CACurrentMediaTime()
        if !force, now - lastStatusTime < 0.4, text == statusBuffer { return }
        lastStatusTime = now
        statusBuffer = text
        if Thread.isMainThread { onStatus?(text) } else { DispatchQueue.main.async { [weak self] in self?.onStatus?(text) } }
    }

    private func reportLevel(of buffer: AVAudioPCMBuffer) {
        let now = CACurrentMediaTime()
        guard now - lastLevelTime > 0.05 else { return }
        lastLevelTime = now

        guard let data = buffer.floatChannelData?[0] else { return }
        let count = Int(buffer.frameLength)
        guard count > 0 else { return }

        var sum: Float = 0
        for i in 0..<count {
            let v = data[i]
            sum += v * v
        }
        let rms = sqrt(sum / Float(count))
        let db = 20 * log10(rms + 1e-7)
        let level = max(0, min(1, (db + 55) / 55))
        onLevel?(level)
    }

    // MARK: - 系统事件

    private func observeNotifications() {
        removeObservers()
        let center = NotificationCenter.default

        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification,
                                           object: nil, queue: .main) { [weak self] _ in
            self?.rebuildAudioGraph()
        })

        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification,
                                           object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
            switch type {
            case .began:
                self.teardownAudioGraph()
            case .ended:
                self.rebuildAudioGraph()
            @unknown default:
                break
            }
        })
    }

    private func removeObservers() {
        let center = NotificationCenter.default
        observers.forEach { center.removeObserver($0) }
        observers.removeAll()
    }

    private func rebuildAudioGraph() {
        guard isRunning else { return }
        teardownAudioGraph()
        do {
            try AVAudioSession.sharedInstance().setActive(true)
            try startAudioGraph()
        } catch {
            onError?("音频路由切换后重启失败：\(error.localizedDescription)，请重新开始")
        }
    }

    // MARK: - 后台保活

    /// 广播模式下音频由扩展采集，主 App 自己没有音频会话；
    /// 一旦切到迅雷，系统几秒内就会把主 App 挂起，识别和字幕全停。
    /// 这里用一条几乎听不见的音轨把 App 吊在后台（Info.plist 已声明 audio 后台模式）。
    private func startKeepAlive() {
        if keepAlivePlayer != nil {
            keepAlivePlayer?.play()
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

        guard let player = try? AVAudioPlayer(data: data) else { return }
        player.numberOfLoops = -1
        player.volume = 0.001
        player.prepareToPlay()
        player.play()
        keepAlivePlayer = player
    }

    private func stopKeepAlive() {
        keepAlivePlayer?.stop()
        keepAlivePlayer = nil
    }
}
