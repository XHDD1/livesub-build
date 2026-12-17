import Foundation
import Darwin
import QuartzCore

/// 主 App 与「屏幕广播扩展」之间的音频通道。
///
/// 为什么不用 App Group 共享文件：自签证书（别人名下的 Ad Hoc）注入不了
/// `com.apple.security.application-groups`，App Group 容器根本建不起来，
/// 扩展写、主 App 读两边都会失败——上一轮「迅雷里没反应」就是死在这里。
///
/// 改成同机 UDP 回环：扩展把 16kHz 单声道 Int16 发到 127.0.0.1 的固定端口，
/// 主 App 监听该端口。沙盒允许本地回环，不需要任何额外权限。
enum AudioPipe {

    /// 管道采样率（扩展侧已经重采样好，主 App 直接按这个格式还原）
    static let sampleRate: Double = 16_000
    /// 回环端口
    static let port: UInt16 = 51234
    static let relayHost = "127.0.0.1"

    // MARK: - 发送（扩展侧）

    private static var sendFD: Int32 = -1
    private static var sendAddress = sockaddr_in()

    static func send(samples: [Int16]) {
        guard !samples.isEmpty else { return }
        ensureSender()
        guard sendFD >= 0 else { return }

        samples.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            var address = sendAddress
            _ = withUnsafePointer(to: &address) { raw in
                raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    sendto(sendFD,
                           base,
                           pointer.count * MemoryLayout<Int16>.size,
                           0,
                           socketAddress,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }

    private static func ensureSender() {
        guard sendFD < 0 else { return }
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr(relayHost)

        sendAddress = address
        sendFD = descriptor
    }
}

/// 主 App 侧的接收端：监听回环端口，把收到的 Int16 采样交给识别引擎。
final class AudioPipeListener {

    static let shared = AudioPipeListener()

    /// 收到一段采样（16kHz 单声道 Int16）
    var onSamples: (([Int16]) -> Void)?
    /// 最近一次收到数据的时间，用来判断广播到底有没有接上
    private(set) var lastPacketAt: CFTimeInterval = 0

    /// 给老式「按需取」的识别器用的缓存，tap 式引擎用不到
    private var pending: [Int16] = []

    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?
    private let queue = DispatchQueue(label: "livesub.audiopipe.rx", qos: .userInitiated)

    private init() {}

    var isRunning: Bool { descriptor >= 0 }

    /// 广播是否还活着：3 秒内收到过数据就算活着
    var isReceiving: Bool {
        lastPacketAt > 0 && CACurrentMediaTime() - lastPacketAt < 3
    }

    func start() {
        guard descriptor < 0 else { return }

        let socketFD = socket(AF_INET, SOCK_DGRAM, 0)
        guard socketFD >= 0 else { return }

        var reuse: Int32 = 1
        setsockopt(socketFD, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = AudioPipe.port.bigEndian
        address.sin_addr.s_addr = inet_addr(AudioPipe.relayHost)

        let bound = withUnsafePointer(to: &address) { raw in
            raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                bind(socketFD, socketAddress, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            close(socketFD)
            return
        }

        descriptor = socketFD
        lastPacketAt = 0

        let readSource = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.receivePending()
        }
        readSource.resume()
        source = readSource
    }

    /// 取走缓存的采样（取完即清）
    func drain() -> [Int16] {
        var result: [Int16] = []
        queue.sync {
            result = pending
            pending.removeAll(keepingCapacity: true)
        }
        return result
    }

    func stop() {
        source?.cancel()
        source = nil
        if descriptor >= 0 {
            close(descriptor)
            descriptor = -1
        }
        lastPacketAt = 0
    }

    /// 把内核缓冲里的包读干净
    private func receivePending() {
        var storage = [Int16](repeating: 0, count: 8192)
        while descriptor >= 0 {
            let received = storage.withUnsafeMutableBytes { raw -> Int in
                recv(descriptor, raw.baseAddress, raw.count, MSG_DONTWAIT)
            }
            guard received > 0 else { break }
            let count = received / MemoryLayout<Int16>.size
            guard count > 0 else { break }
            lastPacketAt = CACurrentMediaTime()
            let samples = Array(storage[0..<count])
            if pending.count < 32_000 { pending.append(contentsOf: samples) }
            DispatchQueue.main.async { [weak self] in
                self?.onSamples?(samples)
            }
        }
    }
}
