import Foundation
import IOKit
import CSMC

/// Ошибки обращения к SMC.
public enum SMCError: Error, CustomStringConvertible {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(kern_return_t)
    case notPrivileged
    case keyNotFound(String)
    case smcResult(String, UInt8)
    case badSize(String, expected: Int, got: Int)
    case unsupportedType(String, String)

    public var description: String {
        switch self {
        case .serviceNotFound: return "Служба AppleSMC не найдена"
        case .openFailed(let kr): return "Не удалось открыть AppleSMC (\(String(format: "0x%08x", kr)))"
        case .callFailed(let kr): return "Ошибка вызова AppleSMC (\(String(format: "0x%08x", kr)))"
        case .notPrivileged: return "Нужны права root"
        case .keyNotFound(let k): return "Ключ \(k) не найден"
        case .smcResult(let k, let r): return "SMC вернул код \(String(format: "0x%02x", r)) для \(k)"
        case .badSize(let k, let e, let g): return "Ключ \(k): ожидалось \(e) байт, передано \(g)"
        case .unsupportedType(let k, let t): return "Ключ \(k): тип «\(t)» не поддерживается"
        }
    }
}

/// Значение ключа SMC вместе с его типом.
public struct SMCValue {
    public let key: String
    public let type: String
    public let bytes: [UInt8]

    public var double: Double? { SMCCodec.decode(type: type, bytes: bytes) }
}

/// Четырёхсимвольные коды ключей и типов ("F0Ac", "flt ").
public enum FourCC {
    public static func code(_ s: String) -> UInt32 {
        var r: UInt32 = 0
        for b in s.utf8.prefix(4) { r = (r << 8) | UInt32(b) }
        return r
    }

    public static func string(_ v: UInt32) -> String {
        let b: [UInt8] = [24, 16, 8, 0].map { UInt8((v >> UInt32($0)) & 0xFF) }
        return String(decoding: b, as: UTF8.self)
    }
}

/// Кодирование значений SMC.
/// Целые и fixed-point хранятся big-endian, "flt " (Apple Silicon) — float32 little-endian.
public enum SMCCodec {
    public static func decode(type: String, bytes: [UInt8]) -> Double? {
        let t = type.trimmingCharacters(in: .whitespaces)
        func be(_ n: Int) -> UInt64 { bytes.prefix(n).reduce(0) { ($0 << 8) | UInt64($1) } }

        switch t {
        case "flt":
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let f = Float(bitPattern: bits)
            return f.isFinite ? Double(f) : nil
        case "ui8", "flag":
            return bytes.isEmpty ? nil : Double(bytes[0])
        case "ui16":
            return bytes.count >= 2 ? Double(be(2)) : nil
        case "ui32":
            return bytes.count >= 4 ? Double(be(4)) : nil
        case "si8":
            return bytes.isEmpty ? nil : Double(Int8(bitPattern: bytes[0]))
        case "si16":
            return bytes.count >= 2 ? Double(Int16(bitPattern: UInt16(be(2)))) : nil
        default:
            // fpXY / spXY: 16-битное число с фиксированной точкой, Y — число дробных бит (hex).
            // Например fpe2 (обороты на Intel) и sp78 (температуры на Intel).
            guard t.count == 4, t.hasPrefix("fp") || t.hasPrefix("sp"), bytes.count >= 2,
                  let frac = Int(String(t.last!), radix: 16) else { return nil }
            let raw = UInt16(be(2))
            let scale = Double(1 << frac)
            return t.hasPrefix("sp") ? Double(Int16(bitPattern: raw)) / scale : Double(raw) / scale
        }
    }

    public static func encode(_ value: Double, type: String) -> [UInt8]? {
        let t = type.trimmingCharacters(in: .whitespaces)
        func be16(_ v: UInt16) -> [UInt8] { [UInt8(v >> 8), UInt8(v & 0xFF)] }

        switch t {
        case "flt":
            let bits = Float(value).bitPattern
            return [UInt8(bits & 0xFF), UInt8((bits >> 8) & 0xFF), UInt8((bits >> 16) & 0xFF), UInt8(bits >> 24)]
        case "ui8", "flag":
            return [UInt8(clamping: Int(value.rounded()))]
        case "ui16":
            return be16(UInt16(clamping: Int(value.rounded())))
        case "ui32":
            let v = UInt32(clamping: Int(value.rounded()))
            return [UInt8(v >> 24), UInt8((v >> 16) & 0xFF), UInt8((v >> 8) & 0xFF), UInt8(v & 0xFF)]
        default:
            guard t.count == 4, t.hasPrefix("fp") || t.hasPrefix("sp"),
                  let frac = Int(String(t.last!), radix: 16) else { return nil }
            let raw = (value * Double(1 << frac)).rounded()
            if t.hasPrefix("sp") { return be16(UInt16(bitPattern: Int16(clamping: Int(raw)))) }
            return be16(UInt16(clamping: Int(raw)))
        }
    }
}

/// Низкоуровневый доступ к System Management Controller.
/// Чтение работает от обычного пользователя, запись — только от root.
public final class SMC {
    private var connection: io_connect_t = 0
    private var infoCache: [UInt32: SMCKeyInfoData] = [:]
    private let lock = NSRecursiveLock()

    /// kIOReturnNotPrivileged — макрос, который Swift не импортирует.
    private static let ioReturnNotPrivileged = kern_return_t(bitPattern: 0xE000_02C1)

    public init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.serviceNotFound }
        defer { IOObjectRelease(service) }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == kIOReturnSuccess else { throw SMCError.openFailed(kr) }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    private func call(_ input: SMCParamStruct, key: String) throws -> SMCParamStruct {
        var input = input
        var output = SMCParamStruct()
        var outSize = MemoryLayout<SMCParamStruct>.stride
        let kr = IOConnectCallStructMethod(connection, UInt32(kSMCHandleYPCEvent),
                                           &input, MemoryLayout<SMCParamStruct>.stride,
                                           &output, &outSize)
        if kr == Self.ioReturnNotPrivileged { throw SMCError.notPrivileged }
        guard kr == kIOReturnSuccess else { throw SMCError.callFailed(kr) }
        switch Int(output.result) {
        case Int(kSMCSuccess): return output
        case Int(kSMCKeyNotFound): throw SMCError.keyNotFound(key)
        default: throw SMCError.smcResult(key, output.result)
        }
    }

    public func keyInfo(_ key: String) throws -> SMCKeyInfoData {
        lock.lock(); defer { lock.unlock() }
        let code = FourCC.code(key)
        if let cached = infoCache[code] { return cached }
        var input = SMCParamStruct()
        input.key = code
        input.data8 = UInt8(kSMCGetKeyInfo)
        let info = try call(input, key: key).keyInfo
        infoCache[code] = info
        return info
    }

    public func read(_ key: String) throws -> SMCValue {
        lock.lock(); defer { lock.unlock() }
        let info = try keyInfo(key)
        var input = SMCParamStruct()
        input.key = FourCC.code(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = UInt8(kSMCReadKey)
        let out = try call(input, key: key)
        let size = Int(min(info.dataSize, 32))
        let bytes = withUnsafeBytes(of: out.bytes) { Array($0.prefix(size)) }
        return SMCValue(key: key, type: FourCC.string(info.dataType), bytes: bytes)
    }

    public func write(_ key: String, bytes: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        let info = try keyInfo(key)
        guard bytes.count == Int(info.dataSize), bytes.count <= 32 else {
            throw SMCError.badSize(key, expected: Int(info.dataSize), got: bytes.count)
        }
        var input = SMCParamStruct()
        input.key = FourCC.code(key)
        input.keyInfo.dataSize = info.dataSize
        input.data8 = UInt8(kSMCWriteKey)
        withUnsafeMutableBytes(of: &input.bytes) { $0.copyBytes(from: bytes) }
        _ = try call(input, key: key)
    }

    /// Записать число, закодировав его в тип ключа.
    public func write(_ key: String, value: Double) throws {
        let type = FourCC.string(try keyInfo(key).dataType)
        guard let bytes = SMCCodec.encode(value, type: type) else {
            throw SMCError.unsupportedType(key, type)
        }
        try write(key, bytes: bytes)
    }

    public func double(_ key: String) -> Double? { try? read(key).double }

    public func exists(_ key: String) -> Bool { (try? keyInfo(key)) != nil }

    /// Все ключи SMC (на Apple Silicon их 1000–3000). Медленно — вызывать один раз.
    public func allKeys() -> [String] {
        lock.lock(); defer { lock.unlock() }
        guard let count = double("#KEY"), count > 0 else { return [] }
        var keys: [String] = []
        keys.reserveCapacity(Int(count))
        for i in 0..<Int(count) {
            var input = SMCParamStruct()
            input.data8 = UInt8(kSMCGetKeyFromIndex)
            input.data32 = UInt32(i)
            if let out = try? call(input, key: "#\(i)") { keys.append(FourCC.string(out.key)) }
        }
        return keys
    }
}
