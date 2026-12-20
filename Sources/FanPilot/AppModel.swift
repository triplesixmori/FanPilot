import AppKit
import Foundation
import ServiceManagement
import SMCKit

struct GroupTemperature: Identifiable {
    var id: SensorGroup { group }
    let group: SensorGroup
    let celsius: Double
}

@MainActor
final class AppModel: ObservableObject {
    @Published var fans: [FanInfo] = []
    @Published var sensors: [SensorReading] = []
    @Published var config = FanConfig()
    @Published var helperRunning = false
    @Published var lastError: String?
    @Published var loaded = false
    @Published var launchAtLogin = SMAppService.mainApp.status == .enabled

    let smcAvailable: Bool
    private let controller: FanController?
    private let readQueue = DispatchQueue(label: "fanpilot.read")
    private let helperQueue = DispatchQueue(label: "fanpilot.helper")
    private var timer: Timer?

    init() {
        controller = try? FanController()
        smcAvailable = controller != nil
        refresh()
        fetchHelperConfig()
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    // MARK: Данные для интерфейса

    var cpuTemperature: Double? {
        sensors.filter { $0.group == .cpu }.map(\.celsius).max()
    }

    /// Текст в строке меню: «52° 1850».
    var menuTitle: String {
        var parts: [String] = []
        if let t = cpuTemperature { parts.append("\(Int(t.rounded()))°") }
        if let f = fans.first { parts.append("\(Int(f.rpm.rounded()))") }
        return parts.isEmpty ? "FanPilot" : parts.joined(separator: " ")
    }

    /// Максимум по каждой группе датчиков — для краткой сводки.
    var groupSummary: [GroupTemperature] {
        SensorGroup.allCases.compactMap { g in
            let values = sensors.filter { $0.group == g }.map(\.celsius)
            return values.max().map { GroupTemperature(group: g, celsius: $0) }
        }
    }

    /// Датчик по умолчанию для режима «по датчику»: самый горячий датчик CPU.
    var defaultSensorKey: String {
        sensors.filter { $0.group == .cpu }.max { $0.celsius < $1.celsius }?.key
            ?? sensors.first?.key ?? "TC0P"
    }

    // MARK: Опрос

    func refresh() {
        guard let controller else { return }
        readQueue.async { [weak self] in
            let fans = controller.fans()
            let sensors = controller.temperatures()
            Task { @MainActor in
                self?.fans = fans
                self?.sensors = sensors
                self?.loaded = true
            }
        }
    }

    // MARK: Служба

    func fetchHelperConfig() {
        send(HelperRequest(cmd: "get"))
    }

    func setMode(_ mode: FanMode, fan: Int) {
        config.set(mode, for: fan)
        send(HelperRequest(cmd: "apply", config: config))
    }

    func setSafety(_ celsius: Double) {
        config.safetyCelsius = celsius
        send(HelperRequest(cmd: "apply", config: config))
    }

    func resetAll() {
        send(HelperRequest(cmd: "reset"))
    }

    private func send(_ request: HelperRequest, then: (() -> Void)? = nil) {
        helperQueue.async { [weak self] in
            let result = Result { try UnixSocket.request(request) }
            Task { @MainActor in
                guard let self else { return }
                switch result {
                case .success(let r):
                    self.helperRunning = true
                    self.lastError = r.ok ? nil : r.error
                    if let c = r.config { self.config = c }
                case .failure:
                    self.helperRunning = false
                    // Без службы нечего применять: показываем реальное состояние.
                    if request.cmd != "get" {
                        self.lastError = "Служба fanpilotd не запущена — изменения не применены"
                    }
                }
                self.refresh()
                then?()
            }
        }
    }

    // MARK: Прочее

    func toggleLaunchAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            lastError = "Автозапуск: \(error.localizedDescription)"
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func quit(resetFans: Bool) {
        guard resetFans, helperRunning else { NSApp.terminate(nil); return }
        send(HelperRequest(cmd: "reset")) { NSApp.terminate(nil) }
    }
}
