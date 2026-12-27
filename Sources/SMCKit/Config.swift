import Foundation

/// Режим вентилятора.
public enum FanMode: Codable, Equatable {
    /// Управляет система (как без программы).
    case auto
    /// Постоянные обороты.
    case fixed(rpm: Double)
    /// Обороты по температуре датчика: до `low` — минимум, от `high` — максимум, между — линейно.
    case sensor(key: String, low: Double, high: Double)
}

public struct FanRule: Codable, Equatable {
    public var fan: Int
    public var mode: FanMode

    public init(fan: Int, mode: FanMode) {
        self.fan = fan
        self.mode = mode
    }
}

public struct FanConfig: Codable, Equatable {
    public var rules: [FanRule] = []
    /// Если любой датчик CPU/GPU достигнет этой температуры, все вентиляторы
    /// в ручном режиме уходят на максимум, пока не остынут на 10 °C.
    public var safetyCelsius: Double = 95

    public init() {}

    public func mode(for fan: Int) -> FanMode {
        rules.first { $0.fan == fan }?.mode ?? .auto
    }

    public mutating func set(_ mode: FanMode, for fan: Int) {
        rules.removeAll { $0.fan == fan }
        if mode != .auto { rules.append(FanRule(fan: fan, mode: mode)) }
        rules.sort { $0.fan < $1.fan }
    }
}

/// Протокол между приложением и службой: одна строка JSON в каждую сторону.
public struct HelperRequest: Codable {
    /// ping | get | apply | reset | purge
    public var cmd: String
    public var config: FanConfig?

    public init(cmd: String, config: FanConfig? = nil) {
        self.cmd = cmd
        self.config = config
    }
}

public struct HelperResponse: Codable {
    public var ok: Bool
    public var error: String?
    public var config: FanConfig?

    public init(ok: Bool, error: String? = nil, config: FanConfig? = nil) {
        self.ok = ok
        self.error = error
        self.config = config
    }
}

public enum Helper {
    public static let label = "com.fanpilot.daemon"
    public static let socketPath = "/var/run/fanpilotd.sock"
    public static let configPath = "/Library/Application Support/FanPilot/config.json"
    /// Группа admin: только администраторы Mac могут управлять вентиляторами.
    public static let socketGroup: gid_t = 80
    /// Сколько секунд служба ждёт завершения очистки памяти.
    public static let purgeTimeout = 60
}
