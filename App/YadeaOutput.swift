import CoreImage
import Foundation
import Network

/// 雅迪五寸仪表输出：TCP 8888 控制 + UDP 8889 JPEG 分片，目标 10 FPS。
/// 结构复刻 TailingOutput：H.264 → VideoToolbox 解码 → 画布缩放 → JPEG → 分片发送，
/// CarPlay 管线绝不被解码或 JPEG 编码阻塞。
final class YadeaOutput {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    private var session: YadeaOutputSession?

    // Called only on NativeReceiver.queue.
    func start(address: String) {
        stop()
        let run = YadeaOutputSession(address: address, log: onLog ?? { _ in })
        session = run
        run.onLog = onLog
        run.onKeyframeRequest = onKeyframeRequest
        let state = onState
        run.onState = { [weak run] message in
            DispatchQueue.main.async { [weak run] in
                guard let run, !run.isClosed else { return }
                state?(message)
            }
        }
        run.start()
    }

    func append(_ data: Data, codec: VideoCodec) {
        guard codec == .h264 else { return }
        session?.append(data)
    }

    func stop() { session?.close(); session = nil }
    deinit { session?.close() }
}

final class YadeaOutputSession: @unchecked Sendable {
    var onLog: ((String) -> Void)?
    var onState: ((String) -> Void)?
    var onKeyframeRequest: (() -> Void)?
    private let address: String
    private let logForParser: (String) -> Void
    private var control: YadeaControlConnection?
    private var imageConnection: NWConnection?
    private let condition = NSCondition()
    private var closed = false
    private var failed = false
    private var pending = 0
    private var skipping = false
    private var encoding = false
    private var latestJPEG: [UInt8]?
    private var latestSequence: UInt64 = 0
    private var decoderNeedsRecovery = false
    private var lastDecoderRecoveryAt: TimeInterval = -.infinity
    private var lastDecoderErrorAt: TimeInterval = -.infinity
    private var lastEncode: TimeInterval = 0
    private var decoder: TailingH264Decoder?
    private var parameters = VideoParameterSets(codec: .h264)
    private var waitingForKeyframe = true
    private var canvas = YadeaProtocol.DisplayConfig.fallback
    // 与台铃相同：锁屏后 GPU 上下文不可用，转换固定走 CPU。
    private let context = CIContext(options: [.cacheIntermediates: false, .useSoftwareRenderer: true])
    private let colorSpace = CGColorSpaceCreateDeviceRGB()

    init(address: String, log: @escaping (String) -> Void) {
        self.address = address
        self.logForParser = log
    }

    var isClosed: Bool { condition.lock(); defer { condition.unlock() }; return closed }
    private var isActive: Bool { condition.lock(); defer { condition.unlock() }; return !closed && !failed }

    func start() {
        onState?(CWL("正在连接雅迪仪表…"))
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let control = try YadeaControlConnection.connect(host: address, port: YadeaProtocol.controlPort,
                    attempts: 16, perAttemptTimeout: 0.7)
                guard isActive else { control.close(); return }
                self.control = control
                onLog?(CWL("导航投屏：TCP控制={1}:{2}，UDP图片={1}:{3}",
                    [address, String(YadeaProtocol.controlPort), String(YadeaProtocol.imagePort)]))
                try control.send(YadeaProtocol.navFrame(cmd: 0x1F, payload: YadeaProtocol.heartbeatPayload()))
                try control.send(YadeaProtocol.navFrame(cmd: 0x10,
                    payload: YadeaProtocol.navStartPayload(packetSize: YadeaProtocol.chunkSize)))
                let response = try control.receiveResponse(expected: 0x20, timeout: 8, log: logForParser)
                if response.cmd == 0xF1 || (response.data.first == 0xF1) {
                    throw YadeaError.negativeResponse(response.data.first ?? 0xF1)
                }
                canvas = YadeaProtocol.parseDisplayConfig(response.data)
                onLog?(CWL("导航投屏：仪表画布={1}×{2}，格式=0x{3}，能力=0x{4}，仪表最大FPS={5}",
                    [String(canvas.width), String(canvas.height), String(canvas.imageFormat, radix: 16),
                     String(canvas.capabilities, radix: 16), String(canvas.maxFPS)]))
                guard isActive else { return }
                onState?(CWL("仪表已连接 · {1}×{2} · JPEG · 目标 10 FPS", [String(canvas.width), String(canvas.height)]))
                try runSendLoop(control: control)
            } catch {
                guard isActive else { return }
                let message = CWL("雅迪投屏失败：{1}", [String(describing: error.localizedDescription)])
                onLog?(message)
                onState?(message)
                fail()
            }
        }
    }

    /// 10 FPS 发送循环：取最新 JPEG，UDP 分片发送，TCP 心跳按 1 秒节拍补发。
    private func runSendLoop(control: YadeaControlConnection) throws {
        let udp = NWConnection(host: NWEndpoint.Host(address), port: NWEndpoint.Port(rawValue: YadeaProtocol.imagePort)!,
            using: .udp)
        udp.start(queue: DispatchQueue(label: "CarWithin.yadea.udp"))
        imageConnection = udp
        var sequence = 1
        var lastHeartbeat = Date()
        var sentFirst = false
        var nextSend = Date.distantPast
        while !isClosed {
            condition.lock()
            while !closed && (latestJPEG == nil || Date() < nextSend) {
                _ = condition.wait(until: latestJPEG == nil ? Date().addingTimeInterval(0.5) : nextSend)
                if latestJPEG == nil { break }
            }
            let image = latestJPEG
            condition.unlock()
            if isClosed { break }
            guard let image else { continue }
            try sendImagePackets(udp: udp, image: image, sequence: sequence)
            sequence += 1
            if Date().timeIntervalSince(lastHeartbeat) >= 1 {
                try control.send(YadeaProtocol.navFrame(cmd: 0x1F, payload: YadeaProtocol.heartbeatPayload()))
                lastHeartbeat = Date()
            }
            nextSend = Date().addingTimeInterval(1.0 / 10)
            if !sentFirst {
                sentFirst = true
                onState?(CWL("正在投屏 · {1}×{2} · JPEG · 目标 10 FPS",
                    [String(canvas.width), String(canvas.height)]))
            }
        }
        // 结束帧尽力而为；车机不回执也不影响关闭。
        try? control.send(YadeaProtocol.navFrame(cmd: 0x13, payload: YadeaProtocol.navEndPayload))
    }

    private func sendImagePackets(udp: NWConnection, image: [UInt8], sequence: Int) throws {
        let target = NWEndpoint.hostPort(host: NWEndpoint.Host(address),
            port: NWEndpoint.Port(rawValue: YadeaProtocol.imagePort)!)
        var offset = 0
        let timestamp = UInt32(Date().timeIntervalSince1970 * 1000)
        while offset < image.count {
            let length = min(YadeaProtocol.chunkSize, image.count - offset)
            let payload = YadeaProtocol.imageChunkPayload(image: image, offset: offset,
                length: length, sequence: sequence, timestamp: timestamp)
            payload.append(contentsOf: image[offset..<(offset + length)])
            let frame = YadeaProtocol.navFrame(cmd: 0x12, payload: payload)
            udp.send(content: Data(frame), contentContext: .defaultMessage, isComplete: true,
                to: target, completion: .contentProcessed { _ in })
            offset += length
        }
    }

    func append(_ data: Data) {
        let keyframe = (try? AnnexB.units(in: data).contains { VideoCodec.h264.isRandomAccess($0) }) == true
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        if pending >= 8 || (skipping && !keyframe) {
            let request = !skipping
            skipping = true
            condition.unlock()
            if request { onKeyframeRequest?() }
            return
        }
        skipping = false
        pending += 1
        condition.unlock()
        decodeQueue.async { [self] in
            defer {
                condition.lock(); pending -= 1; condition.unlock()
            }
            guard isActive else { return }
            do {
                condition.lock()
                let recovery = decoderNeedsRecovery
                let mayRecover = ProcessInfo.processInfo.systemUptime - lastDecoderRecoveryAt >= 2
                if recovery && keyframe && mayRecover {
                    decoderNeedsRecovery = false
                    lastDecoderRecoveryAt = ProcessInfo.processInfo.systemUptime
                }
                condition.unlock()
                if recovery {
                    guard keyframe, mayRecover else { return }
                    decoder?.invalidate(); decoder = nil; waitingForKeyframe = true
                    onLog?(CWL("雅迪解码会话失效，正在从关键帧重建"))
                }
                let units = try AnnexB.units(in: data)
                var changed = false
                var picture: [Data] = []
                for unit in units {
                    if VideoCodec.h264.parameterSet(unit) != nil {
                        if parameters.absorb(unit) { changed = true }
                    } else { picture.append(unit) }
                }
                if parameters.isComplete && (changed || decoder == nil) {
                    guard keyframe else { onKeyframeRequest?(); return }
                    decoder?.invalidate()
                    decoder = try TailingH264Decoder(configuration: parameters.decoderConfigurationRecord(),
                        output: { [weak self] in self?.encode($0) },
                        failure: { [weak self] in self?.decoderFailed($0) })
                    onLog?(CWL("雅迪 H.264：{1}", [String(describing: decoder?.backendDescription ?? CWL("未创建"))]))
                    waitingForKeyframe = true
                }
                guard let decoder, !picture.isEmpty, !waitingForKeyframe || keyframe else { return }
                waitingForKeyframe = false
                try decoder.decode(AnnexB.lengthPrefixed(picture),
                    presentationTimeMicroseconds: Int64(ProcessInfo.processInfo.systemUptime * 1_000_000), isKeyframe: keyframe)
                decoder.waitForFrames()
            } catch {
                waitingForKeyframe = true
                decoderFailed(error)
            }
        }
    }

    private var decodeQueue = DispatchQueue(label: "CarWithin.yadea.decode", qos: .userInitiated)
    private var jpegQueue = DispatchQueue(label: "CarWithin.yadea.jpeg", qos: .userInitiated)

    private func decoderFailed(_ error: Error) {
        condition.lock()
        guard !closed, !failed else { condition.unlock(); return }
        decoderNeedsRecovery = true
        let now = ProcessInfo.processInfo.systemUptime
        let report = now - lastDecoderErrorAt >= 5
        if report { lastDecoderErrorAt = now }
        condition.unlock()
        if report { onLog?(CWL("雅迪 H.264 解码失败：{1}", [String(describing: error.localizedDescription)])) }
        onKeyframeRequest?()
    }

    /// JPEG 质量 60 起，超 240 KiB 时按原实现步进降质，下限 35。
    private func encode(_ buffer: CVPixelBuffer) {
        condition.lock()
        let now = ProcessInfo.processInfo.systemUptime
        guard !closed, !failed, !encoding, now - lastEncode >= 1.0 / 10 else { condition.unlock(); return }
        encoding = true; lastEncode = now
        condition.unlock()
        jpegQueue.async { [self] in
            defer {
                condition.lock(); encoding = false; condition.unlock()
            }
            guard isActive else { return }
            autoreleasepool {
                let source = CIImage(cvPixelBuffer: buffer)
                let width = canvas.width, height = canvas.height
                let bounds = CGRect(x: 0, y: 0, width: width, height: height)
                let scale = min(bounds.width / source.extent.width, bounds.height / source.extent.height)
                let scaled = source.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let centered = scaled.transformed(by: CGAffineTransform(
                    translationX: (bounds.width - scaled.extent.width) / 2 - scaled.extent.minX,
                    y: (bounds.height - scaled.extent.height) / 2 - scaled.extent.minY))
                let image = centered.composited(over: CIImage(color: .black).cropped(to: bounds)).cropped(to: bounds)
                do {
                    let encoded = try YadeaJPEGEncoder.encode(image, context: context, colorSpace: colorSpace)
                    condition.lock()
                    if !closed && !failed {
                        latestJPEG = encoded
                        latestSequence &+= 1; condition.broadcast()
                    }
                    condition.unlock()
                } catch {
                    if isActive { onLog?(CWL("雅迪跳过无法编码的画面：{1}", [String(describing: error.localizedDescription)])) }
                }
            }
        }
    }

    func close() {
        condition.lock(); closed = true; latestJPEG = nil; condition.broadcast(); condition.unlock()
        control?.close(); control = nil
        imageConnection?.cancel(); imageConnection = nil
        decodeQueue.async { [self] in decoder?.invalidate(); decoder = nil }
    }

    private func fail() {
        condition.lock(); failed = true; latestJPEG = nil; condition.unlock()
        control?.close(); control = nil
        imageConnection?.cancel(); imageConnection = nil
        decodeQueue.async { [self] in decoder?.invalidate(); decoder = nil }
    }
}

/// 复刻原实现的 JPEG 限幅策略：240 KiB 上限，质量 60 起步、步进 15、下限 35。
enum YadeaJPEGEncoder {
    static let byteLimit = 240 * 1024

    static func encode(_ image: CIImage, context: CIContext, colorSpace: CGColorSpace) throws -> [UInt8] {
        var quality = 60
        while true {
            guard let data = context.jpegRepresentation(of: image, colorSpace: colorSpace,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: CGFloat(quality) / 100]) else {
                throw YadeaEncodeError.unavailable
            }
            if data.count <= byteLimit { return [UInt8](data) }
            guard quality > 35 else { throw YadeaEncodeError.tooLarge }
            quality = max(35, quality - 15)
        }
    }

    private enum YadeaEncodeError: LocalizedError {
        case unavailable, tooLarge
        var errorDescription: String? {
            switch self {
            case .unavailable: CWL("JPEG 编码失败")
            case .tooLarge: CWL("JPEG 无法压缩到单帧 240 KiB 以下")
            }
        }
    }
}

/// 基于 NWConnection 的阻塞式控制连接，仅在会话后台线程使用。
final class YadeaControlConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "CarWithin.yadea.control")
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var fatal: Error?
    private let log: ((String) -> Void)?

    private init(host: String, port: UInt16, log: ((String) -> Void)?) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        self.log = log
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                lock.lock(); fatal = YadeaError.connectionFailed(error.localizedDescription); lock.unlock()
            }
        }
    }

    static func connect(host: String, port: UInt16, attempts: Int, perAttemptTimeout: TimeInterval,
                        log: ((String) -> Void)? = nil) throws -> YadeaControlConnection {
        var lastError: Error = YadeaError.connectionFailed(CWL("连接超时"))
        for attempt in 1...max(1, attempts) {
            let candidate = YadeaControlConnection(host: host, port: port, log: log)
            do {
                try candidate.start(timeout: perAttemptTimeout)
                return candidate
            } catch {
                lastError = error
                candidate.close()
                if attempt < attempts { Thread.sleep(forTimeInterval: 0.25) }
            }
        }
        throw lastError
    }

    private func start(timeout: TimeInterval) throws {
        let box = SemaphoreBox()
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                box.semaphore.signal()
            case .failed(let error):
                self.lock.lock()
                self.fatal = YadeaError.connectionFailed(error.localizedDescription)
                self.lock.unlock()
                box.semaphore.signal()
            case .cancelled:
                self.lock.lock()
                if self.fatal == nil { self.fatal = YadeaError.connectionFailed(CWL("连接已取消")) }
                self.lock.unlock()
                box.semaphore.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
        if box.semaphore.wait(timeout: .now() + timeout) == .timedOut {
            throw YadeaError.connectionFailed(CWL("连接超时"))
        }
        lock.lock(); let failure = fatal; lock.unlock()
        if let failure { throw failure }
    }

    func send(_ bytes: [UInt8]) throws {
        let box = SemaphoreBox()
        var sendError: Error?
        connection.send(content: Data(bytes), completion: .contentProcessed { error in
            sendError = error
            box.semaphore.signal()
        })
        if box.semaphore.wait(timeout: .now() + 5) == .timedOut {
            throw YadeaError.connectionFailed(CWL("控制发送超时"))
        }
        if let sendError { throw YadeaError.connectionFailed(sendError.localizedDescription) }
        lock.lock(); let failure = fatal; lock.unlock()
        if let failure { throw failure }
    }

    /// 累积接收并解析导航响应；超时抛错。等同于原 readNavResponse。
    func receiveResponse(expected: UInt8, timeout: TimeInterval, log: ((String) -> Void)?) throws -> YadeaProtocol.NavResponse {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let parsed = YadeaProtocol.parseNavResponses(buffer, log: log ?? self.log)
            if parsed.consumedBytes > 0 {
                buffer.removeFirst(parsed.consumedBytes)
            }
            lock.unlock()
            for response in parsed.responses {
                if response.cmd == 0xF1 {
                    throw YadeaError.negativeResponse(response.data.first ?? 0)
                }
                if response.cmd == expected { return response }
            }
            receiveChunk()
            Thread.sleep(forTimeInterval: 0.04)
        }
        throw YadeaError.timeout(expected)
    }

    private func receiveChunk() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 64 * 1024) { [weak self] content, _, isComplete, error in
            guard let self else { return }
            if let content, !content.isEmpty {
                lock.lock()
                buffer.append(contentsOf: [UInt8](content))
                lock.unlock()
            }
            if error != nil || (isComplete && content == nil) {
                lock.lock()
                if fatal == nil { fatal = YadeaError.connectionFailed(error?.localizedDescription ?? CWL("连接已关闭")) }
                lock.unlock()
            }
        }
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

/// 供多个回调共享同一个信号量的小包装。
final class SemaphoreBox: @unchecked Sendable {
    let semaphore = DispatchSemaphore(value: 0)
}
