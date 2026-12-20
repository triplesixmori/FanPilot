import Foundation

public struct FanInfo: Identifiable, Codable, Equatable {
    public let id: Int
    public var name: String
    public var rpm: Double
    public var minRPM: Double
    public var maxRPM: Double
    public var targetRPM: Double
    public var isManual: Bool

    /// Загрузка от 0 до 1 между минимальными и максимальными оборотами.
    public var load: Double {
        guard maxRPM > minRPM else { return 0 }
        return min(max((rpm - minRPM) / (maxRPM - minRPM), 0), 1)
    }
}

public enum SensorGroup: String, Codable, CaseIterable {
    case cpu, gpu, memory, storage, battery, other

    public var title: String {
        switch self {
        case .cpu: return "Процессор"
        case .gpu: return "Графика"
        case .memory: return "Память"
        case .storage: return "Накопитель"
        case .battery: return "Батарея"
        case .other: return "Прочее"
        }
    }
}

public struct SensorReading: Identifiable, Codable, Equatable {
    public var id: String { key }
    public let key: String
    public let name: String
    public let group: SensorGroup
    public let celsius: Double
}

/// Работа с вентиляторами и датчиками температуры поверх SMC.
///
/// Ключи вентилятора N:
///   FNum — число вентиляторов
///   FNAc — текущие обороты, FNMn / FNMx — пределы, FNTg — целевые обороты
///   Apple Silicon: FNMd (0 — авто, 1 — ручной) и общий ключ Ftst (разблокировка ручного режима)
///   Intel: FS!  — битовая маска вентиляторов в ручном режиме
public final class FanController {
    public let smc: SMC
    private var temperatureKeys: [String]?

    public init(smc: SMC) { self.smc = smc }

    public convenience init() throws { self.init(smc: try SMC()) }

    // MARK: Чтение

    public func fanCount() -> Int { Int(smc.double("FNum") ?? 0) }

    public func limits(fan i: Int) -> (min: Double, max: Double) {
        let lo = smc.double("F\(i)Mn") ?? 0
        let hi = smc.double("F\(i)Mx") ?? lo
        return (lo, max(hi, lo))
    }

    public func fans() -> [FanInfo] {
        let count = fanCount()
        return (0..<count).map { i in
            let l = limits(fan: i)
            return FanInfo(
                id: i,
                name: fanName(i, count: count),
                rpm: max(smc.double("F\(i)Ac") ?? 0, 0),
                minRPM: l.min,
                maxRPM: l.max,
                targetRPM: smc.double("F\(i)Tg") ?? 0,
                isManual: isManual(fan: i)
            )
        }
    }

    public func isManual(fan i: Int) -> Bool {
        if let md = smc.double("F\(i)Md") { return md == 1 }
        if let fs = smc.double("FS! ") { return (Int(fs) >> i) & 1 == 1 }
        return false
    }

    private func fanName(_ i: Int, count: Int) -> String {
        // На Intel ключ FNID содержит имя вентилятора в байтах 4…15.
        if let v = try? smc.read("F\(i)ID"), v.bytes.count >= 16 {
            let name = String(decoding: v.bytes[4..<16], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters))
            if !name.isEmpty { return name }
        }
        switch count {
        case 1: return "Вентилятор"
        case 2: return i == 0 ? "Левый вентилятор" : "Правый вентилятор"
        default: return "Вентилятор \(i + 1)"
        }
    }

    /// Температуры. При первом вызове перебирает все ключи SMC (около секунды).
    public func temperatures() -> [SensorReading] {
        if temperatureKeys == nil { temperatureKeys = discoverTemperatureKeys() }
        return (temperatureKeys ?? []).compactMap { key in
            guard let t = smc.double(key), t > 5, t < 130 else { return nil }
            return SensorReading(key: key, name: SensorNames.name(for: key),
                                 group: SensorNames.group(for: key), celsius: t)
        }
    }

    private func discoverTemperatureKeys() -> [String] {
        smc.allKeys().filter { key in
            guard key.hasPrefix("T"), let v = try? smc.read(key), let d = v.double else { return false }
            let type = v.type.trimmingCharacters(in: .whitespaces)
            return (type == "flt" || type.hasPrefix("sp")) && d > 5 && d < 130
        }.sorted()
    }

    // MARK: Управление (только root)

    /// Перевести вентилятор в ручной режим и задать обороты (с ограничением min…max).
    public func setManual(fan i: Int, rpm: Double) throws {
        let l = limits(fan: i)
        let target = min(max(rpm, l.min), l.max)

        if smc.exists("F\(i)Md") {
            // Apple Silicon. Ftst=1 разрешает ручной режим; он вступает в силу не мгновенно,
            // поэтому запись режима повторяем несколько раз.
            if smc.exists("Ftst"), smc.double("Ftst") != 1 { try smc.write("Ftst", value: 1) }
            if smc.double("F\(i)Md") != 1 {
                try retry { try self.smc.write("F\(i)Md", value: 1) }
            }
        } else if let fs = smc.double("FS! ") {
            let mask = Int(fs) | (1 << i)
            if mask != Int(fs) { try smc.write("FS! ", value: Double(mask)) }
        }
        try smc.write("F\(i)Tg", value: target)
    }

    /// Вернуть вентилятор под управление системы.
    public func setAuto(fan i: Int) throws {
        if smc.exists("F\(i)Md") {
            try smc.write("F\(i)Md", value: 0)
        } else if let fs = smc.double("FS! ") {
            let mask = Int(fs) & ~(1 << i)
            if mask != Int(fs) { try smc.write("FS! ", value: Double(mask)) }
        }
        if smc.exists("Ftst"), (0..<fanCount()).allSatisfy({ !isManual(fan: $0) }) {
            try? smc.write("Ftst", value: 0)
        }
    }

    public func setAllAuto() {
        for i in 0..<fanCount() { try? setAuto(fan: i) }
    }

    private func retry(_ attempts: Int = 10, _ body: () throws -> Void) throws {
        var lastError: Error?
        for _ in 0..<attempts {
            do { try body(); return } catch {
                lastError = error
                Thread.sleep(forTimeInterval: 0.3)
            }
        }
        if let lastError { throw lastError }
    }
}

/// Человекочитаемые названия датчиков. Набор ключей отличается от модели к модели,
/// поэтому для Apple Silicon названия общие, по префиксу.
public enum SensorNames {
    static let known: [String: String] = [
        "TC0P": "CPU, около корпуса", "TC0D": "CPU, кристалл", "TC0E": "CPU", "TC0F": "CPU",
        "TCXC": "CPU (PECI)", "TCSA": "CPU, системный агент", "TCGC": "Встроенная графика",
        "TG0P": "GPU, около корпуса", "TG0D": "GPU, кристалл", "TG1D": "GPU 2, кристалл",
        "TM0P": "Память", "TM0S": "Слот памяти",
        "TB0T": "Батарея", "TB1T": "Батарея, ячейка 1", "TB2T": "Батарея, ячейка 2",
        "TA0P": "Воздух на входе", "TA1P": "Воздух на входе 2",
        "Ts0P": "Подставка для рук", "Ts1P": "Подставка для рук 2",
        "TH0P": "SSD", "TH0a": "SSD", "TH0b": "SSD",
        "TPCD": "Чипсет (PCH)", "TW0P": "Wi‑Fi", "TL0P": "Экран",
        "TaLP": "Воздушный поток слева", "TaRF": "Воздушный поток справа",
    ]

    public static func group(for key: String) -> SensorGroup {
        switch String(key.prefix(2)) {
        case "TC", "Tp", "Te": return .cpu
        case "TG", "Tg": return .gpu
        case "TM", "Tm": return .memory
        case "TH": return .storage
        case "TB": return .battery
        default: return .other
        }
    }

    public static func name(for key: String) -> String {
        if let n = known[key] { return n }
        let chars = Array(key)
        if chars.count == 4, key.hasPrefix("TC"), chars[3] == "C", let n = chars[2].hexDigitValue {
            return "Ядро CPU \(n + 1)"
        }
        switch String(key.prefix(2)) {
        case "Tp": return "CPU, производительные ядра"
        case "Te": return "CPU, энергоэффективные ядра"
        case "Tg": return "GPU"
        case "TC": return "CPU"
        case "TG": return "GPU"
        case "TB": return "Батарея"
        case "TH": return "SSD"
        case "TM", "Tm": return "Память"
        default: return "Датчик"
        }
    }
}
