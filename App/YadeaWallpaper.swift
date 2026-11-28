import Foundation
import Network
import PhotosUI
import UIKit

/// 雅迪仪表壁纸上传（TCP 8880）。
/// 流程：START → 仪表回报画布 → 参数确认 → 1434 字节分片逐块应答 → END 确认生效。
/// 当前版本仅实现 JPEG（格式 2）；仪表要求杰理 RLE（格式 3）时会明确报错。
enum YadeaWallpaperCommand {
    static let startRequest: UInt8 = 0x10
    static let paramRequest: UInt8 = 0x11
    static let dataRequest: UInt8 = 0x12
    static let endRequest: UInt8 = 0x13
    static let heartbeat: UInt8 = 0x1F
    static let startResponse: UInt8 = 0x20
    static let paramResponse: UInt8 = 0x21
    static let endResponse: UInt8 = 0x23
    static let dataResponse: UInt8 = 0x24
    static let negativeResponse: UInt8 = 0xF1
}

struct YadeaWallpaperUploadResult {
    let width: Int
    let height: Int
    let imageBytes: Int
}

/// 供雅迪连接卡片调用的上传入口；全部工作在后台线程完成。
enum YadeaWallpaperUploader {
    static func upload(imageData: Data, address: String,
                       onStatus: @escaping (String) -> Void,
                       onLog: @escaping (String) -> Void,
                       completion: @escaping (Result<YadeaWallpaperUploadResult, Error>) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let session = YadeaWallpaperSession(address: address, onStatus: onStatus, onLog: onLog)
            let result = Result { try session.run(source: imageData) }
            DispatchQueue.main.async { completion(result) }
        }
    }
}

final class YadeaWallpaperSession {
    private let address: String
    private let onStatus: (String) -> Void
    private let onLog: (String) -> Void
    private let connection: YadeaWallpaperConnection
    private let heartbeatQueue = DispatchQueue(label: "CarWithin.yadea.wallpaper.heartbeat")
    private var heartbeatStopped = false

    init(address: String, onStatus: @escaping (String) -> Void, onLog: @escaping (String) -> Void) {
        self.address = address
        self.onStatus = onStatus
        self.onLog = onLog
        connection = YadeaWallpaperConnection(host: address, port: YadeaProtocol.wallpaperPort)
    }

    func run(source: Data) throws -> YadeaWallpaperUploadResult {
        onStatus(CWL("正在连接仪表壁纸服务"))
        try connection.connect(timeout: 4)
        guard !heartbeatStopped else { throw YadeaError.connectionFailed(CWL("已取消")) }

        onStatus(CWL("正在读取仪表壁纸参数"))
        try connection.send(YadeaProtocol.wallpaperFrame(inner: YadeaProtocol.wallpaperInner(
            cmd: YadeaWallpaperCommand.startRequest, payload: YadeaProtocol.wallpaperStartPayload)))
        startHeartbeat()

        let start = try awaitResponse(YadeaWallpaperCommand.startResponse)
        let display = try YadeaProtocol.parseWallpaperDisplay(start.data)
        onLog?(CWL("壁纸：仪表要求 {1}×{2}，格式={3}",
            [String(display.width), String(display.height), String(display.type)]))
        guard display.type == 2 else { throw YadeaError.unsupportedFormat(display.type) }

        onStatus(CWL("正在转换 {1}×{2} 图片", [String(display.width), String(display.height)]))
        let image = try YadeaWallpaperImage.scale(source, width: display.width, height: display.height)
        let encoded = try YadeaWallpaperImage.jpegData(image)
        onLog?(CWL("壁纸：转换后 {1} 字节", [String(encoded.count)]))
        let bytes = [UInt8](encoded)

        try connection.send(YadeaProtocol.wallpaperFrame(inner: YadeaProtocol.wallpaperInner(
            cmd: YadeaWallpaperCommand.paramRequest,
            payload: YadeaProtocol.uint32BE(bytes.count) + YadeaProtocol.wallpaperParamReserved)))
        let param = try awaitResponse(YadeaWallpaperCommand.paramResponse)
        guard let confirmed = YadeaProtocol.readUInt32BE(param.data, 0), confirmed == bytes.count else {
            throw YadeaError.lengthMismatch
        }

        let chunks = Int(ceil(Double(bytes.count) / Double(YadeaProtocol.chunkSize)))
        var offset = 0
        var index = 0
        while offset < bytes.count {
            let length = min(YadeaProtocol.chunkSize, bytes.count - offset)
            let payload = YadeaProtocol.wallpaperChunkPayload(image: bytes, offset: offset, length: length)
            payload.append(contentsOf: bytes[offset..<(offset + length)])
            try connection.send(YadeaProtocol.wallpaperFrame(inner: YadeaProtocol.wallpaperInner(
                cmd: YadeaWallpaperCommand.dataRequest, payload: payload)))
            let ack = try awaitResponse(YadeaWallpaperCommand.dataResponse)
            guard ack.data.first == 0 else {
                throw YadeaError.negativeResponse(ack.data.first ?? 0xFF)
            }
            index += 1
            offset += length
            let percent = (index * 100) / chunks
            if percent == 100 || index == 1 || percent % 10 == 0 {
                onStatus(CWL("正在上传壁纸 {1}%", [String(percent)]))
            }
        }

        onStatus(CWL("仪表确认壁纸 100%"))
        try connection.send(YadeaProtocol.wallpaperFrame(inner: YadeaProtocol.wallpaperInner(
            cmd: YadeaWallpaperCommand.endRequest, payload: YadeaProtocol.wallpaperEndSuccessPayload)))
        let end = try awaitResponse(YadeaWallpaperCommand.endResponse)
        guard let first = end.data.first, first & 3 != 0 else {
            throw YadeaError.connectionFailed(CWL("仪表未确认壁纸生效"))
        }
        stopHeartbeat()
        connection.close()
        onStatus(CWL("壁纸设置成功"))
        return YadeaWallpaperUploadResult(width: display.width, height: display.height, imageBytes: bytes.count)
    }

    /// 逐帧等待期望命令；心跳与未知命令按原实现忽略。
    private func awaitResponse(_ expected: UInt8) throws -> YadeaProtocol.WallpaperInnerFrame {
        try connection.receiveInner(expected: expected, timeout: 15, log: onLog)
    }

    private func startHeartbeat() {
        heartbeatQueue.async { [weak self] in
            guard let self else { return }
            while !self.heartbeatStopped {
                Thread.sleep(forTimeInterval: 1)
                if self.heartbeatStopped { break }
                do { try self.connection.sendHeartbeat() } catch { break }
            }
        }
    }

    private func stopHeartbeat() {
        heartbeatStopped = true
    }
}

/// 壁纸图片处理：等比缩放到画布尺寸 + JPEG 限幅（128 KiB，质量 100→5 步进 5）。
enum YadeaWallpaperImage {
    static let byteLimit = 128 * 1024

    static func scale(_ source: Data, width: Int, height: Int) throws -> UIImage {
        guard let image = UIImage(data: source) else { throw YadeaError.invalidDisplay }
        let size = CGSize(width: width, height: height)
        let renderer = UIGraphicsImageRenderer(size: size)
        let scaled = renderer.image { context in
            UIColor.white.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            // 原实现按目标画布直接缩放（可能变形），保持一致。
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled
    }

    static func jpegData(_ image: UIImage) throws -> Data {
        var quality = 100
        while quality >= 5 {
            if let data = image.jpegData(compressionQuality: CGFloat(quality) / 100), data.count <= byteLimit {
                return data
            }
            quality -= 5
        }
        throw YadeaError.lengthMismatch
    }
}

/// TCP 8880 连接封装：壁纸外层帧的收发与应答匹配。
final class YadeaWallpaperConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "CarWithin.yadea.wallpaper")
    private let lock = NSLock()
    private var buffer: [UInt8] = []
    private var fatal: Error?
    private let writeLock = NSLock()

    init(host: String, port: UInt16) {
        connection = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            if case .failed(let error) = state {
                lock.lock(); fatal = YadeaError.connectionFailed(error.localizedDescription); lock.unlock()
            }
        }
    }

    func connect(timeout: TimeInterval) throws {
        let semaphore = DispatchSemaphore(value: 0)
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                semaphore.signal()
            case .failed(let error):
                self.lock.lock()
                self.fatal = YadeaError.connectionFailed(error.localizedDescription)
                self.lock.unlock()
                semaphore.signal()
            case .cancelled:
                self.lock.lock()
                if self.fatal == nil { self.fatal = YadeaError.connectionFailed(CWL("连接已取消")) }
                self.lock.unlock()
                semaphore.signal()
            default:
                break
            }
        }
        connection.start(queue: queue)
        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            throw YadeaError.connectionFailed(CWL("连接超时"))
        }
        lock.lock(); let failure = fatal; lock.unlock()
        if let failure { throw failure }
    }

    func send(_ bytes: [UInt8]) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let semaphore = DispatchSemaphore(value: 0)
        var sendError: Error?
        connection.send(content: Data(bytes), completion: .contentProcessed { error in
            sendError = error
            semaphore.signal()
        })
        if semaphore.wait(timeout: .now() + 5) == .timedOut {
            throw YadeaError.connectionFailed(CWL("壁纸发送超时"))
        }
        if let sendError { throw YadeaError.connectionFailed(sendError.localizedDescription) }
        lock.lock(); let failure = fatal; lock.unlock()
        if let failure { throw failure }
    }

    func sendHeartbeat() throws {
        try send(YadeaProtocol.wallpaperFrame(inner: YadeaProtocol.wallpaperInner(
            cmd: YadeaWallpaperCommand.heartbeat, payload: YadeaProtocol.wallpaperHeartbeatPayload())))
    }

    /// 等待期望命令的内层帧；复刻原实现的固件校验和特例。
    func receiveInner(expected: UInt8, timeout: TimeInterval, log: @escaping (String) -> Void)
        throws -> YadeaProtocol.WallpaperInnerFrame {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            lock.lock()
            let parsed = parseOuterFrames(buffer, log: log)
            if parsed.consumedBytes > 0 { buffer.removeFirst(parsed.consumedBytes) }
            lock.unlock()
            for frame in parsed.frames {
                if frame.cmd == YadeaWallpaperCommand.negativeResponse {
                    throw YadeaError.negativeResponse(frame.data.first ?? 0)
                }
                if frame.cmd == expected { return frame }
                if frame.cmd != YadeaWallpaperCommand.dataResponse {
                    log(CWL("壁纸：忽略响应 CMD=0x{1}", [String(frame.cmd, radix: 16)]))
                }
            }
            receiveChunk()
            Thread.sleep(forTimeInterval: 0.03)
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

    /// YD + 0x4C + u32be(inner+3) + inner + checksum + KJ；返回完整帧与消耗字节数。
    private func parseOuterFrames(_ bytes: [UInt8], log: @escaping (String) -> Void)
        -> (frames: [YadeaProtocol.WallpaperInnerFrame], consumedBytes: Int) {
        var frames: [YadeaProtocol.WallpaperInnerFrame] = []
        var index = 0
        var consumed = 0
        while index + 5 + 5 <= bytes.count {
            while index + 1 < bytes.count, !(bytes[index] == 0x59 && bytes[index + 1] == 0x44) { index += 1 }
            guard index + 12 <= bytes.count else { break }
            guard bytes[index + 2] == YadeaProtocol.responseProtocolID,
                  let declared = YadeaProtocol.readUInt32BE(bytes, index + 3),
                  declared >= 3, declared <= 2_097_156 else { index += 1; continue }
            let end = index + declared + 7
            guard end <= bytes.count else { break }
            guard bytes[end - 2] == 0x4B, bytes[end - 1] == 0x4A else { index += 1; continue }
            let inner = Array(bytes[(index + 7)..<(end - 3)])
            guard inner.count >= 5,
                  let dataLength = YadeaProtocol.readUInt32BE(inner, 1),
                  inner.count == dataLength + 5 else { index += 1; continue }
            let stored = Int(bytes[end - 3])
            let expected = (Int(YadeaProtocol.responseProtocolID)
                + bytes[(index + 3)...(index + 6)].reduce(0) { $0 + Int($1) }
                + inner.reduce(0) { $0 + Int($1) }) & 0xFF
            if !Self.checksumAccepted(inner: inner, declared: declared, dataLength: dataLength,
                stored: stored, expected: expected) {
                log(CWL("壁纸帧校验和错误：CMD=0x{1}", [String(inner[0], radix: 16)]))
                index = end
                consumed = end
                continue
            }
            frames.append(YadeaProtocol.WallpaperInnerFrame(cmd: inner[0], data: Array(inner[5...])))
            index = end
            consumed = end
        }
        return (frames, consumed)
    }

    /// 原实现在部分响应上容忍固件校验和偏差，这里保持一致以避免误拒。
    private static func checksumAccepted(inner: [UInt8], declared: Int, dataLength: Int,
                                         stored: Int, expected: Int) -> Bool {
        if stored == expected { return true }
        let cmd = inner[0]
        if cmd == 0x21 && declared == 12 && dataLength == 8 { return true }
        if cmd == 0x21 && declared == 16 && dataLength == 8 && stored == (expected + 2) & 0xFF { return true }
        if cmd == 0x24 && declared == 9 && dataLength == 1 && stored == (expected - 1) & 0xFF { return true }
        if cmd == 0x23 && declared == 9 && dataLength == 1 {
            let headerChecksum = (Int(YadeaProtocol.responseProtocolID)
                + inner.prefix(5).reduce(0) { $0 + Int($1) }) & 0xFF
            if stored == headerChecksum { return true }
        }
        if cmd == 0x23 && declared == 16 && dataLength == 8 && stored == (expected + 2) & 0xFF { return true }
        return false
    }

    func close() {
        connection.stateUpdateHandler = nil
        connection.cancel()
    }
}

/// 雅迪壁纸选择页：从相册选图 → 上传到仪表（TCP 8880）。
final class YadeaWallpaperViewController: UIViewController, PHPickerViewControllerDelegate {
    private let address: String
    private let picker: PHPickerViewController
    private let preview = UIImageView()
    private let status = UILabel()
    private let uploadButton = UIButton(type: .system)
    private var pendingImageData: Data?
    private var uploading = false

    init(address: String) {
        self.address = address
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        picker = PHPickerViewController(configuration: config)
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        title = CWL("雅迪五寸壁纸")
        navigationItem.leftBarButtonItem = UIBarButtonItem(title: CWL("关闭"), style: .plain,
            target: self, action: #selector(closeTapped))

        preview.contentMode = .scaleAspectFit
        preview.backgroundColor = .secondarySystemBackground
        preview.layer.cornerRadius = 12
        preview.clipsToBounds = true
        preview.translatesAutoresizingMaskIntoConstraints = false

        status.numberOfLines = 0
        status.font = .preferredFont(forTextStyle: .footnote)
        status.textColor = .secondaryLabel
        status.text = CWL("选择一张照片上传为仪表壁纸。背景按仪表画布缩放，建议横图。")
        status.translatesAutoresizingMaskIntoConstraints = false

        uploadButton.configuration = .tinted()
        uploadButton.configuration?.title = CWL("上传壁纸")
        uploadButton.configuration?.cornerStyle = .large
        uploadButton.addTarget(self, action: #selector(uploadTapped), for: .touchUpInside)
        uploadButton.translatesAutoresizingMaskIntoConstraints = false

        let pickButton = UIButton(type: .system)
        pickButton.configuration = .filled()
        pickButton.configuration?.title = CWL("从相册选择")
        pickButton.configuration?.cornerStyle = .large
        pickButton.addAction(UIAction { [weak self] _ in
            guard let self else { return }
            self.present(self.picker, animated: true)
        }, for: .touchUpInside)
        pickButton.translatesAutoresizingMaskIntoConstraints = false

        let stack = UIStackView(arrangedSubviews: [preview, pickButton, uploadButton, status])
        stack.axis = .vertical
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        uploadButton.isEnabled = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: view.layoutMarginsGuide.topAnchor, constant: 8),
            preview.heightAnchor.constraint(equalTo: view.widthAnchor, multiplier: 0.6)
        ])
        picker.delegate = self
    }

    @objc private func closeTapped() { dismiss(animated: true) }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        guard let result = results.first else { return }
        result.itemProvider.loadObject(ofClass: UIImage.self) { [weak self] object, _ in
            DispatchQueue.main.async {
                guard let self, let image = object as? UIImage else { return }
                self.preview.image = image
                self.pendingImageData = image.jpegData(compressionQuality: 0.95)
                self.uploadButton.isEnabled = self.pendingImageData != nil
                self.status.text = CWL("已选择图片，点击「上传壁纸」。")
            }
        }
    }

    @objc private func uploadTapped() {
        guard !uploading, let imageData = pendingImageData else { return }
        uploading = true
        uploadButton.isEnabled = false
        YadeaWallpaperUploader.upload(imageData: imageData, address: address, onStatus: { [weak self] message in
            self?.status.text = message
        }, onLog: { _ in }, completion: { [weak self] result in
            guard let self else { return }
            self.uploading = false
            self.uploadButton.isEnabled = true
            switch result {
            case .success(let value):
                self.status.text = CWL("壁纸设置成功：{1}×{2}，{3} 字节。",
                    [String(value.width), String(value.height), String(value.imageBytes)])
            case .failure(let error):
                self.status.text = CWL("上传失败：{1}", [String(describing: error.localizedDescription)])
            }
        })
    }
}
