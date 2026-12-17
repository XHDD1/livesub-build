import Foundation
import Darwin
import QuartzCore

/// 主 App 与「屏幕广播扩展」之间的音频通道。
///
/// 为什么不用 App Group 共享文件：自签证书（别人名下的 Ad Hoc）注入不了
/// `com.apple.security.application-groups`，App Group 容器根本建不起来，
/// 扩展写、主 App 读两边都会失败，上一轮「迅雷里没反应」就是死在这里。
///
/// 改用同机 UDP 回环：扩展把 16kHz 单声道 Int16 发到 127.0.0.1 的固定端口，
/// 主 App 监听该端口。每一包前面带 8 字节包头（magic + 序号），
/// 这样主 App 能分清「扩展压根没发」「发了但收不到」「收到了但丢包」三种情况。
enum AudioPipe {

    /// 管道采样率（扩展侧已经重采样好，主 App 直接按这个格式还原）
    static let sampleRate: Double = 16_000
    /// 回环端口
    static let port: UInt16 = 51234
    static let relayHost = "127.0.0.1"
    /// 包头长度：magic(4) + 小端序号(4)
    static let headerSize = 8
    static let magic: [UInt8] = [0x4C, 0x53, 0x55, 0x42]  // "LSUB"

    // MARK: - 发送（扩展侧）

    private static var sendFD: Int32 = -1
    private static var sendAddress = sockaddr_in()
    private static var sequence: UInt32 = 0

    /// 握手包：序号固定 0、没有音频负载，用来告诉主 App「扩展活着、链路通」
    static func sendHandshake() {
        send(makeHeader(0))
    }

    static func send(samples: [Int16]) {
        guard !samples.isEmpty else { return }
        sequence &+= 1
        var bytes = makeHeader(sequence & 0x7FFF_FFFF)
        bytes.reserveCapacity(headerSize + samples.count * 2)
        for sample in samples {
            var little = sample.littleEndian
            withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        }
        send(bytes)
    }

    private static func makeHeader(_ seq: UInt32) -> [UInt8] {
        var bytes = magic
        var little = seq.littleEndian
        withUnsafeBytes(of: &little) { bytes.append(contentsOf: $0) }
        return bytes
    }

    private static func send(_ bytes: [UInt8]) {
        ensureSender()
        guard sendFD >= 0 else { return }
        bytes.withUnsafeBufferPointer { pointer in
            guard let base = pointer.baseAddress else { return }
            var address = sendAddress
            _ = withUnsafePointer(to: &address) { raw in
                raw.withMemoryRebound(to: sockaddr.self, capacity: 1) { socketAddress in
                    sendto(sendFD,
                           base,
                           pointer.count,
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

/// 主 App 侧的接收端：监听回环端口，把收到的 Int16 采样交给识别引擎，并记录收发统计便于排查
final class AudioPipeListener {

    static let shared = AudioPipeListener()

    /// 收到一段采样（16kHz 单声道 Int16）
    var onSamples: (([Int16]) -> Void)?

    private(set) var lastPacketAt: CFTimeInterval = 0
    private(set) var handshakeAt: CFTimeInterval = 0
    private(set) var receivedPackets = 0
    private(set) var receivedSamples = 0
    private(set) var lostPackets = 0
    private(set) var boundOK = false

    private var startedAt: CFTimeInterval = 0
    private var lastSequence: UInt32 = 0
    private var descriptor: Int32 = -1
    private var source: DispatchSourceRead?
    /// 给「按需取」的老引擎用的缓存
    private var pending: [Int16] = []
    private let queue = DispatchQueue(label: "livesub.audiopipe.rx", qos: .userInitiated)

    private init() {}

    var isRunning: Bool { descriptor >= 0 }

    /// 广播是否还活着：3 秒内收到过音频就算活着
    var isReceiving: Bool {
        lastPacketAt > 0 && CACurrentMediaTime() - lastPacketAt < 3
    }

    /// 给人看的排障摘要
    var diagnostics: String {
        guard isRunning else { return "音频端口没开" }
        guard boundOK else { return "本地端口绑定失败" }
        if handshakeAt == 0 && receivedPackets == 0 {
            let waited = Int(CACurrentMediaTime() - startedAt)
            return "等广播中，一包没收到（已等 \(waited) 秒）"
        }
        if receivedPackets == 0 {
            return "广播已连上，但还没有音频包"
        }
        return "收到 \(receivedPackets) 包 · \(receivedSamples) 采样 · 丢 \(lostPackets)"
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
        boundOK = bound == 0
        guard bound == 0 else {
            close(socketFD)
            return
        }

        descriptor = socketFD
        lastPacketAt = 0
        handshakeAt = 0
        receivedPackets = 0
        receivedSamples = 0
        lostPackets = 0
        lastSequence = 0
        startedAt = CACurrentMediaTime()

        let readSource = DispatchSource.makeReadSource(fileDescriptor: socketFD, queue: queue)
        readSource.setEventHandler { [weak self] in
            self?.receivePending()
        }
        readSource.resume()
        source = readSource
    }

    func stop() {
        source?.cancel()
        source = nil
        if descriptor >= 0 {
            close(descriptor)
            descriptor = -1
        }
        lastPacketAt = 0
        handshakeAt = 0
        boundOK = false
        pending.removeAll(keepingCapacity: true)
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

    /// 把内核缓冲里的包读干净
    private func receivePending() {
        var storage = [UInt8](repeating: 0, count: 16_384)
        while descriptor >= 0 {
            let received = storage.withUnsafeMutableBytes { raw -> Int in
                recv(descriptor, raw.baseAddress, raw.count, MSG_DONTWAIT)
            }
            guard received > AudioPipe.headerSize else { break }
            handle(storage, length: received)
        }
    }

    private func handle(_ bytes: [UInt8], length: Int) {
        // 校验 magic，防止把无关的包当音频
        guard Array(bytes[0..<4]) == AudioPipe.magic else { return }

        var seq: UInt32 = 0
        for index in 0..<4 {
            seq |= UInt32(bytes[4 + index]) << (8 * UInt32(index))
        }

        if seq == 0 {
            handshakeAt = CACurrentMediaTime()
            return
        }

        if lastSequence != 0, seq > lastSequence + 1 {
            lostPackets += Int(seq - lastSequence - 1)
        }
        lastSequence = seq

        let payload = length - AudioPipe.headerSize
        let count = payload / 2
        guard count > 0 else { return }

        var samples = [Int16](repeating: 0, count: count)
        for index in 0..<count {
            let low = UInt16(bytes[AudioPipe.headerSize + index * 2])
            let high = UInt16(bytes[AudioPipe.headerSize + index * 2 + 1]) << 8
            samples[index] = Int16(bitPattern: low | high)
        }

        receivedPackets += 1
        receivedSamples += count
        lastPacketAt = CACurrentMediaTime()
        if pending.count < 32_000 { pending.append(contentsOf: samples) }

        DispatchQueue.main.async { [weak self] in
            self?.onSamples?(samples)
        }
    }
}
