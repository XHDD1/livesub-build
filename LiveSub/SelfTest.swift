#if targetEnvironment(simulator)
import Foundation
import AVFoundation
import WhisperKit

/// 只在模拟器编译：启动时自动跑一遍「模型能不能加载 + 能不能出日文」，
/// 结果写到 App 沙盒的 Documents/selftest.txt，方便在 CI 里直接读出来。
enum SelfTest {

    static func run() {
        Task.detached(priority: .userInitiated) {
            var report = ""
            do {
                guard let folder = Bundle.main.url(forResource: "openai_whisper-small_216MB",
                                                  withExtension: nil,
                                                  subdirectory: "WhisperModel") else {
                    throw NSError(domain: "selftest", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: "bundle model missing"])
                }
                let config = WhisperKitConfig(modelFolder: folder.path,
                                              verbose: false,
                                              logLevel: .error,
                                              load: true,
                                              download: false)
                let pipe = try await WhisperKit(config)
                report += "MODEL_OK\n"

                if let wav = Bundle.main.url(forResource: "test", withExtension: "wav") {
                    let samples = try loadWav(wav)
                    report += "SAMPLES:\(samples.count) SEC:\(String(format: "%.2f", Double(samples.count) / 16000))\n"
                    if samples.count < 8_000 {
                        report += "NO_AUDIO_TOO_SHORT\n"
                    } else {
                        let results = try await pipe.transcribe(audioArray: samples)
                        let text = results.compactMap { $0.text }.joined()
                        report += "TEXT:\(text)\n"
                    }
                } else {
                    report += "NO_AUDIO\n"
                }
            } catch {
                report += "FAIL:\(error.localizedDescription)\n"
            }

            let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("selftest.txt")
            try? report.write(to: url, atomically: true, encoding: .utf8)
            NSLog("[SELFTEST] %@", report)
        }
    }

    private static func loadWav(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        guard let target = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                         sampleRate: 16_000,
                                         channels: 1,
                                         interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: target),
              let inBuf = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                           frameCapacity: AVAudioFrameCount(max(file.length, 1))) else {
            throw NSError(domain: "selftest", code: 2, userInfo: [NSLocalizedDescriptionKey: "audio init failed"])
        }
        try file.read(into: inBuf)

        let capacity = AVAudioFrameCount(Double(inBuf.frameLength) * 16_000 / inputFormat.sampleRate + 4096)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            throw NSError(domain: "selftest", code: 3, userInfo: [NSLocalizedDescriptionKey: "out buffer failed"])
        }

        var consumed = false
        var error: NSError?
        converter.convert(to: outBuf, error: &error) { _, status in
            if consumed {
                status.pointee = .noDataNow
                return nil
            }
            consumed = true
            status.pointee = .haveData
            return inBuf
        }
        if let error { throw error }
        guard let channel = outBuf.floatChannelData?[0] else {
            throw NSError(domain: "selftest", code: 4, userInfo: [NSLocalizedDescriptionKey: "no channel data"])
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outBuf.frameLength)))
    }
}
#endif
