import Foundation

/// 雅迪五寸仪表协议（逆向自「投屏·壁纸·皮肤」v1.0.5，仅用于个人设备互联）。
/// 导航投屏走 TCP 8888 控制 + UDP 8889 图像分片；壁纸走 TCP 8880。
/// 三个通道共用 "YD … KJ" 帧格式，但控制帧与壁纸帧的长度字段含义不同。
enum YadeaProtocol {
    static let requestProtocolID: UInt8 = 60        // 0x3C
    static let responseProtocolID: UInt8 = 76       // 0x4C
    /// 导航控制端口（TCP）与图像分片端口（UDP）。
    static let controlPort: UInt16 = 8888
    static let imagePort: UInt16 = 8889
    /// 壁纸端口（TCP）。
    static let wallpaperPort: UInt16 = 8880
    /// 图像分片大小，投屏与壁纸共用（原实现取 InstrumentWallpaperClient.CHUNK_SIZE）。
    static let chunkSize = 1434
    /// 默认仪表地址（车机 AP 网段）。
    static let defaultAddress = "192.168.7.1"

    // MARK: - 数值编解码

    static func uint16BE(_ value: Int) -> [UInt8] { [UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)] }
    static func uint16LE(_ value: Int) -> [UInt8] { [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)] }
    static func uint32BE(_ value: Int) -> [UInt8] {
        [UInt8((value >> 24) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 8) & 0xFF), UInt8(value & 0xFF)]
    }
    static func readUInt16BE(_ bytes: [UInt8], _ offset: Int) -> Int? {
        guard offset >= 0, offset + 2 <= bytes.count else { return nil }
        return (Int(bytes[offset]) << 8) | Int(bytes[offset + 1])
    }
    static func readUInt32BE(_ bytes: [UInt8], _ offset: Int) -> Int? {
        guard offset >= 0, offset + 4 <= bytes.count else { return nil }
        return (Int(bytes[offset]) << 24) | (Int(bytes[offset + 1]) << 16)
            | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
    }

    /// CRC16/MODBUS，返回低字节在前的两字节（原协议按小端写入）。
    static func crc16Modbus(_ bytes: [UInt8]) -> [UInt8] {
        var crc = 0xFFFF
        for byte in bytes {
            crc ^= Int(byte)
            for _ in 0..<8 {
                let lsb = crc & 1
                crc >>= 1
                if lsb != 0 { crc ^= 0xA001 }
            }
        }
        return [UInt8(crc & 0xFF), UInt8((crc >> 8) & 0xFF)]
    }

    // MARK: - 导航帧（TCP 8888 / UDP 8889）

    /// [0x59,0x44,0x3C] + u32be(len+8) + cmd + u32be(len) + data + checksum + [0x4B,0x4A]
    static func navFrame(cmd: UInt8, payload: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [0x59, 0x44, requestProtocolID]
        frame.append(contentsOf: uint32BE(payload.count + 8))
        frame.append(cmd)
        frame.append(contentsOf: uint32BE(payload.count))
        frame.append(contentsOf: payload)
        let checksumIndex = frame.count - 3
        frame[checksumIndex] = UInt8(navChecksum(frame, end: checksumIndex) & 0xFF)
        frame[frame.count - 2] = 0x4B
        frame[frame.count - 1] = 0x4A
        return frame
    }

    /// 从偏移 2 起做字节和（原 navChecksum 从 2 开始，跳过 "YD"）。
    static func navChecksum(_ bytes: [UInt8], end: Int) -> Int {
        var sum = 0
        guard end > 2 else { return 0 }
        for index in 2..<min(end, bytes.count) { sum = (sum + Int(bytes[index])) & 0xFF }
        return sum
    }

    /// 心跳载荷：{年-2000, 月, 日, 时, 分, 秒, 0xFF, 0xFF}
    static func heartbeatPayload(date: Date = Date()) -> [UInt8] {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return [UInt8(max(0, parts.year.map { ($0 - 2000) & 0xFF } ?? 0xFF)),
                UInt8(parts.month.map { max(0, $0) } ?? 0xFF), UInt8(parts.day ?? 0),
                UInt8(parts.hour ?? 0), UInt8(parts.minute ?? 0), UInt8(parts.second ?? 0),
                0xFF, 0xFF]
    }

    /// 投屏开始载荷：u16be(packetSize) + [0xF0, 0xFF] + u32be(packetSize)
    static func navStartPayload(packetSize: Int = YadeaProtocol.chunkSize) -> [UInt8] {
        var payload = [UInt8](repeating: 0xFF, count: 8)
        payload.replaceSubrange(0..<2, with: uint16BE(packetSize))
        payload[2] = 0xF0
        payload.replaceSubrange(4..<8, with: uint32BE(packetSize))
        return payload
    }

    /// 投屏结束载荷。
    static var navEndPayload: [UInt8] { [0x02, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF] }

    /// 图像分片载荷：u16le(整帧CRC) + u16be(分片长) + u32be(帧序号) + u32be(总长) + u32be(偏移) + u32be(时间戳)
    static func imageChunkPayload(image: [UInt8], offset: Int, length: Int, sequence: Int, timestamp: UInt32) -> [UInt8] {
        var payload = crc16Modbus(image)
        payload.append(contentsOf: uint16BE(length))
        payload.append(contentsOf: uint32BE(sequence))
        payload.append(contentsOf: uint32BE(image.count))
        payload.append(contentsOf: uint32BE(offset))
        payload.append(contentsOf: uint32BE(Int(timestamp)))
        return payload
    }

    // MARK: - 导航响应解析

    struct NavResponse { let cmd: UInt8; let data: [UInt8] }

    struct DisplayConfig {
        let width: Int, height: Int
        let imageFormat: UInt8, capabilities: UInt8, maxFPS: Int
        static let fallback = DisplayConfig(width: 960, height: 368, imageFormat: 0, capabilities: 0, maxFPS: 1)
    }

    /// 解析缓冲区里的全部导航响应帧；校验和异常只告警不丢弃（固件存在校验和偏差，原实现同样宽容）。
    /// 返回解析到的帧与已完整消耗的字节数（供调用方裁剪缓冲区）。
    static func parseNavResponses(_ bytes: [UInt8], log: ((String) -> Void)? = nil)
        -> (responses: [NavResponse], consumedBytes: Int) {
        var responses: [NavResponse] = []
        var index = 0
        var consumed = 0
        while index + 12 <= bytes.count {
            while index + 1 < bytes.count, !(bytes[index] == 0x59 && bytes[index + 1] == 0x44) { index += 1 }
            guard index + 12 <= bytes.count else { break }
            guard bytes[index + 2] == responseProtocolID, let declared = readUInt32BE(bytes, index + 3),
                  declared >= 8, declared <= 1048576 else { index += 1; continue }
            let end = index + declared + 7
            guard end <= bytes.count else { break }
            guard bytes[end - 2] == 0x4B, bytes[end - 1] == 0x4A else { index += 1; continue }
            guard let dataLength = readUInt32BE(bytes, index + 8), dataLength == declared - 8,
                  index + 12 + dataLength <= end - 3 else { index += 1; continue }
            let computed = navChecksum(Array(bytes[index..<end]), end: declared + 4)
            let reported = Int(bytes[end - 3])
            if computed != reported {
                log?(CWL("导航响应校验告警：计算=0x{1} 报文=0x{2}，继续解析",
                    [String(computed, radix: 16), String(reported, radix: 16)]))
            }
            let data = Array(bytes[(index + 12)..<(index + 12 + dataLength)])
            responses.append(NavResponse(cmd: bytes[index + 7], data: data))
            index = end
            consumed = end
        }
        return (responses, consumed)
    }

    /// 0x20 开始响应 → 画布参数；不足 8 字节回退默认画布（与原实现一致：960×368）。
    static func parseDisplayConfig(_ data: [UInt8]) -> DisplayConfig {
        guard data.count >= 8, let width = readUInt16BE(data, 0), let height = readUInt16BE(data, 2),
              (320..<4097).contains(width), (160..<2161).contains(height) else { return .fallback }
        return DisplayConfig(width: width, height: height, imageFormat: data[4],
                             capabilities: data.count > 6 ? data[6] : 0,
                             maxFPS: data.count > 7 ? max(1, Int(data[7])) : 1)
    }

    // MARK: - 壁纸帧（TCP 8880）

    static let wallpaperStartPayload: [UInt8] = [0x05, 0x9A, 0xF3, 0xFF, 0x00, 0x00, 0x05, 0x9A]
    static let wallpaperParamReserved: [UInt8] = [0xF6, 0xFF, 0xFF, 0xFF]
    static let wallpaperEndSuccessPayload: [UInt8] = [0xFD, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]

    /// 壁纸内层帧：cmd + u32be(len) + data
    static func wallpaperInner(cmd: UInt8, payload: [UInt8]) -> [UInt8] {
        [cmd] + uint32BE(payload.count) + payload
    }

    /// 壁纸外层帧：YD + protoId + u32be(inner+3) + inner + checksum + KJ
    /// 校验和覆盖 protoId、长度与内层三部分。
    static func wallpaperFrame(inner: [UInt8]) -> [UInt8] {
        var frame: [UInt8] = [0x59, 0x44, requestProtocolID]
        frame.append(contentsOf: uint32BE(inner.count + 3))
        frame.append(contentsOf: inner)
        let sum = (Int(requestProtocolID) + frame[3...6].reduce(0) { $0 + Int($1) }
            + inner.reduce(0) { $0 + Int($1) }) & 0xFF
        frame.append(UInt8(sum))
        frame.append(contentsOf: [0x4B, 0x4A])
        return frame
    }

    struct WallpaperInnerFrame { let cmd: UInt8; let data: [UInt8] }

    /// 解析壁纸响应内层；复刻原实现的固件校验和特例，其余不匹配即报错。
    static func parseWallpaperInner(_ bytes: [UInt8]) throws -> WallpaperInnerFrame {
        guard bytes.count >= 5 else { throw YadeaError.shortFrame }
        guard let dataLength = readUInt32BE(bytes, 1), dataLength >= 0,
              bytes.count == dataLength + 5 else { throw YadeaError.lengthMismatch }
        return WallpaperInnerFrame(cmd: bytes[0], data: Array(bytes[5...]))
    }

    /// 仪表壁纸参数：u16be 宽、u16be 高、格式字节（0 NV21-JPEG / 1 PNG / 2 JPEG / 3 杰理 RLE）。
    struct WallpaperDisplay { let width: Int; let height: Int; let type: UInt8 }

    static func parseWallpaperDisplay(_ data: [UInt8]) throws -> WallpaperDisplay {
        guard data.count >= 8, let width = readUInt16BE(data, 0), let height = readUInt16BE(data, 2),
              (1..<4097).contains(width), (1..<4097).contains(height) else { throw YadeaError.invalidDisplay }
        let rawType = data[4]
        return WallpaperDisplay(width: width, height: height, type: rawType <= 3 ? rawType : 0)
    }

    /// 壁纸心跳载荷与导航心跳一致，年份取两位。
    static func wallpaperHeartbeatPayload(date: Date = Date()) -> [UInt8] {
        let parts = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        let year = parts.year.map { $0 % 100 } ?? 0
        return [UInt8(max(0, year)), UInt8(parts.month ?? 1), UInt8(parts.day ?? 1),
                UInt8(parts.hour ?? 0), UInt8(parts.minute ?? 0), UInt8(parts.second ?? 0), 0xFF, 0xFF]
    }

    /// 壁纸数据分片载荷：CRC(2) + u16be(分片长) + u32be(0) + u32be(总长) + u32be(偏移) + u32be(时间戳)
    static func wallpaperChunkPayload(image: [UInt8], offset: Int, length: Int) -> [UInt8] {
        var payload = crc16Modbus(image)
        payload.append(contentsOf: uint16BE(length))
        payload.append(contentsOf: uint32BE(0))
        payload.append(contentsOf: uint32BE(image.count))
        payload.append(contentsOf: uint32BE(offset))
        payload.append(contentsOf: uint32BE(Int(Date().timeIntervalSince1970 * 1000)))
        return payload
    }
}

enum YadeaError: LocalizedError {
    case shortFrame, lengthMismatch, invalidDisplay
    case negativeResponse(UInt8)
    case unsupportedFormat(UInt8)
    case connectionFailed(String)
    case timeout(UInt8)

    var errorDescription: String? {
        switch self {
        case .shortFrame: CWL("壁纸帧过短")
        case .lengthMismatch: CWL("壁纸帧长度不匹配")
        case .invalidDisplay: CWL("仪表返回的壁纸参数无效")
        case .negativeResponse(let nrc): CWL("仪表否定响应 NRC=0x{1}", [String(nrc, radix: 16)])
        case .unsupportedFormat(let type): CWL("仪表要求格式 {1}，当前版本仅支持 JPEG（格式 2）",
            [type == 3 ? "杰理 RLE" : String(type)])
        case .connectionFailed(let detail): CWL("雅迪连接失败：{1}", [detail])
        case .timeout(let cmd): CWL("等待响应 0x{1} 超时", [String(cmd, radix: 16)])
        }
    }
}
