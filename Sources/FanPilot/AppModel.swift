import AppKit
import Foundation
import ServiceManagement
import SMCKit

struct GroupTemperature: Identifiable {
    var id: SensorGroup { group }
    let group: SensorGroup
    let celsius: Double
}

/// Итог последнего действия с памятью.
struct MemoryNote: Equatable {
    let text: String
    let isError: Bool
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
    @Published var memory = MemoryInfo.read()
    @Published var cleaningMemory = false
    @Published var memoryNote: MemoryNote?
    @Published var topApps: [AppMemory] = []
    /// Список программ раскрыт. Пока он скрыт, процессы не опрашиваем.
    @Published var showApps = false {
        didSet { if showApps { refreshApps() } }
    }

    let smcAvailable: Bool
    private let controller: FanController?
    private let readQueue = DispatchQueue(label: "fanpilot.read")
    private let helperQueue = DispatchQueue(label: "fanpilot.helper")
    private let purgeQueue = DispatchQueue(label: "fanpilot.purge")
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
        memory = MemoryInfo.read()
        if showApps { refreshApps() }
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

    // MARK: Память

    /// Сбросить файловый кэш. Своя очередь: пока идёт очистка, вентиляторы должны слушаться.
    func cleanMemory() {
        guard !cleaningMemory else { return }
        cleaningMemory = true
        memoryNote = nil
        let before = MemoryInfo.read()?.cached ?? 0
        purgeQueue.async { [weak self] in
            var failure: String?
            var connected = true
            do {
                let r = try UnixSocket.request(HelperRequest(cmd: "purge"), timeout: Helper.purgeTimeout + 10)
                if !r.ok { failure = r.error ?? "Не удалось очистить память" }
            } catch {
                failure = "\(error)"
                if case SocketError.connect = error { connected = false }
            }
            // Служба прошлой версии не знает команды purge.
            if failure?.hasPrefix("Неизвестная команда") == true {
                failure = "Служба старой версии не умеет очищать память. Переустановите FanPilot."
            }
            let after = MemoryInfo.read()
            Task { @MainActor [failure, connected] in
                guard let self else { return }
                self.cleaningMemory = false
                self.memory = after
                if !connected { self.helperRunning = false }
                if let failure {
                    self.memoryNote = MemoryNote(text: failure, isError: true)
                } else {
                    let now = after?.cached ?? before
                    let freed = before > now ? before - now : 0
                    self.memoryNote = MemoryNote(
                        text: freed < 50 << 20 ? "Кэш почти не изменился" : "Освобождено \(formatBytes(freed)) кэша",
                        isError: false)
                }
            }
        }
    }

    /// Программы из Dock, которые занимают больше всего памяти.
    private func refreshApps() {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != "com.apple.finder" }
            .map { (pid: $0.processIdentifier, name: $0.localizedName ?? "") }
        readQueue.async { [weak self] in
            let bytes = ProcessMemory.byApp()
            // Две копии одной программы — одна строка: память у них посчитана вместе.
            let apps = Dictionary(grouping: running) { ProcessMemory.appPath($0.pid) ?? "" }
                .compactMap { path, copies -> AppMemory? in
                    guard let total = bytes[path] else { return nil }
                    return AppMemory(path: path, name: copies[0].name, pids: copies.map(\.pid), bytes: total)
                }
                .sorted { $0.bytes > $1.bytes }
                .prefix(6)
            Task { @MainActor in self?.topApps = Array(apps) }
        }
    }

    /// Обычное завершение, как по ⌘Q: программа сама предложит сохранить документы.
    func quitApp(_ app: AppMemory) {
        let sent = app.pids.compactMap { NSRunningApplication(processIdentifier: $0) }.map { $0.terminate() }
        memoryNote = sent.contains(false) ? MemoryNote(text: "Не удалось закрыть \(app.name)", isError: true) : nil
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
