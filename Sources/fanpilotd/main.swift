// fanpilotd — служба управления вентиляторами (запускается launchd от root).
// Она же по запросу приложения сбрасывает файловый кэш: утилите purge нужен root.
//
//   fanpilotd          режим службы
//   fanpilotd list     показать вентиляторы и датчики (root не нужен)
//   fanpilotd keys     все ключи SMC с типами и значениями (для отладки)
//
// Безопасность:
//   * обороты всегда ограничены пределами SMC (FNMn…FNMx);
//   * при перегреве CPU/GPU (по умолчанию 95 °C) ручные вентиляторы уходят на максимум;
//   * если датчик для режима «по датчику» пропал — вентилятор на максимум;
//   * при остановке службы все вентиляторы возвращаются в авто.

import Foundation
import SMCKit

func log(_ s: String) {
    let ts = ISO8601DateFormatter().string(from: Date())
    FileHandle.standardError.write("\(ts) \(s)\n".data(using: .utf8)!)
}

// MARK: - Команды для отладки

func printList(_ c: FanController) {
    print("Вентиляторы:")
    for f in c.fans() {
        let name = f.name.padding(toLength: 22, withPad: " ", startingAt: 0)
        let nums = String(format: "%5.0f об/мин  (мин %4.0f, макс %4.0f, цель %4.0f)",
                          f.rpm, f.minRPM, f.maxRPM, f.targetRPM)
        print("  \(f.id)  \(name) \(nums)  \(f.isManual ? "ручной" : "авто")")
    }
    print("\nДатчики:")
    for s in c.temperatures() {
        print("  \(s.key)  \(String(format: "%5.1f", s.celsius)) °C  \(s.name)")
    }
}

func printKeys(_ smc: SMC) {
    for key in smc.allKeys() {
        guard let v = try? smc.read(key) else { continue }
        let hex = v.bytes.map { String(format: "%02x", $0) }.joined(separator: " ")
        let num = v.double.map { String(format: "%.2f", $0) } ?? ""
        print("\(key)  [\(v.type)]  \(hex)  \(num)")
    }
}

// MARK: - Служба

final class Daemon {
    let controller: FanController
    let queue = DispatchQueue(label: "fanpilotd")
    let purgeQueue = DispatchQueue(label: "fanpilotd.purge")
    var config = FanConfig()
    var overheated = false
    var purging = false
    var timer: DispatchSourceTimer?
    var signalSources: [DispatchSourceSignal] = []

    init(controller: FanController) {
        self.controller = controller
        loadConfig()
    }

    func start() {
        let fans = controller.fans()
        log("запуск: вентиляторов \(fans.count), правил \(config.rules.count)")

        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now(), repeating: .seconds(2))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        timer = t

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: queue)
            src.setEventHandler { [weak self] in self?.shutdown(signal: sig) }
            src.resume()
            signalSources.append(src)
        }
        // Приложение может закрыться, не дождавшись ответа: запись в такой сокет не должна убивать службу.
        signal(SIGPIPE, SIG_IGN)

        do { try startSocket() } catch {
            log("не удалось открыть сокет: \(error)")
            controller.setAllAuto()
            exit(1)
        }
    }

    func shutdown(signal sig: Int32) {
        log("остановка (сигнал \(sig)): возвращаю вентиляторы в авто")
        controller.setAllAuto()
        unlink(Helper.socketPath)
        exit(0)
    }

    // MARK: Цикл управления

    func tick() {
        let temps = controller.temperatures()
        let hottest = temps.filter { $0.group == .cpu || $0.group == .gpu }.map(\.celsius).max() ?? 0

        if !overheated && hottest >= config.safetyCelsius {
            overheated = true
            log(String(format: "перегрев %.1f °C: ручные вентиляторы на максимум", hottest))
        } else if overheated && hottest < config.safetyCelsius - 10 {
            overheated = false
            log(String(format: "температура снизилась до %.1f °C", hottest))
        }

        for fan in 0..<controller.fanCount() {
            let mode = config.mode(for: fan)
            do {
                switch mode {
                case .auto:
                    if controller.isManual(fan: fan) { try controller.setAuto(fan: fan) }
                case _ where overheated:
                    try controller.setManual(fan: fan, rpm: .greatestFiniteMagnitude)
                case .fixed(let rpm):
                    try controller.setManual(fan: fan, rpm: rpm)
                case .sensor(let key, let low, let high):
                    let l = controller.limits(fan: fan)
                    guard let t = temps.first(where: { $0.key == key })?.celsius else {
                        try controller.setManual(fan: fan, rpm: l.max)
                        continue
                    }
                    let k = high > low ? min(max((t - low) / (high - low), 0), 1) : 1
                    try controller.setManual(fan: fan, rpm: l.min + (l.max - l.min) * k)
                }
            } catch {
                log("вентилятор \(fan): \(error)")
            }
        }
    }

    // MARK: Конфигурация

    func loadConfig() {
        guard let data = FileManager.default.contents(atPath: Helper.configPath) else { return }
        do { config = try JSONDecoder().decode(FanConfig.self, from: data) } catch {
            log("конфигурация повреждена, использую авто: \(error)")
        }
    }

    func saveConfig() {
        let url = URL(fileURLWithPath: Helper.configPath)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            try enc.encode(config).write(to: url, options: .atomic)
        } catch {
            log("не удалось сохранить конфигурацию: \(error)")
        }
    }

    func validate(_ c: FanConfig) -> String? {
        let count = controller.fanCount()
        for r in c.rules {
            guard r.fan >= 0 && r.fan < count else { return "Нет вентилятора \(r.fan)" }
            switch r.mode {
            case .fixed(let rpm) where !rpm.isFinite: return "Неверные обороты"
            case .sensor(let key, let low, let high):
                guard key.count == 4, low.isFinite, high.isFinite, low >= 0, high <= 120, high > low else {
                    return "Неверные параметры датчика"
                }
            default: break
            }
        }
        guard (60...105).contains(c.safetyCelsius) else { return "Порог перегрева должен быть 60–105 °C" }
        return nil
    }

    func process(_ req: HelperRequest) -> HelperResponse {
        switch req.cmd {
        case "ping", "get":
            return HelperResponse(ok: true, config: config)
        case "apply":
            guard let c = req.config else { return HelperResponse(ok: false, error: "Нет конфигурации") }
            if let err = validate(c) { return HelperResponse(ok: false, error: err, config: config) }
            config = c
            saveConfig()
            tick()
            return HelperResponse(ok: true, config: config)
        case "reset":
            config = FanConfig()
            saveConfig()
            controller.setAllAuto()
            return HelperResponse(ok: true, config: config)
        default:
            return HelperResponse(ok: false, error: "Неизвестная команда \(req.cmd)")
        }
    }

    // MARK: Очистка памяти

    func purgeMemory() -> HelperResponse {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/purge")
        let done = DispatchSemaphore(value: 0)
        task.terminationHandler = { _ in done.signal() }
        do { try task.run() } catch {
            return HelperResponse(ok: false, error: "Не удалось запустить purge: \(error.localizedDescription)")
        }
        guard done.wait(timeout: .now() + .seconds(Helper.purgeTimeout)) == .success else {
            kill(task.processIdentifier, SIGKILL)
            return HelperResponse(ok: false, error: "Очистка не завершилась за \(Helper.purgeTimeout) с")
        }
        guard task.terminationStatus == 0 else {
            return HelperResponse(ok: false, error: "purge завершилась с кодом \(task.terminationStatus)")
        }
        return HelperResponse(ok: true)
    }

    // MARK: Сокет

    func startSocket() throws {
        unlink(Helper.socketPath)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.create(errno) }

        var addr = try UnixSocket.address(Helper.socketPath)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0 else { throw SocketError.bind(errno) }
        // Писать в сокет могут только root и группа admin.
        chown(Helper.socketPath, 0, Helper.socketGroup)
        chmod(Helper.socketPath, 0o660)
        guard listen(fd, 8) == 0 else { throw SocketError.bind(errno) }

        Thread.detachNewThread { [self] in
            while true {
                let client = accept(fd, nil, nil)
                if client < 0 { continue }
                handle(client)
            }
        }
    }

    func handle(_ client: Int32) {
        UnixSocket.setTimeout(client, seconds: 3)
        guard let line = try? UnixSocket.readLine(client),
              let req = try? JSONDecoder().decode(HelperRequest.self, from: line) else {
            reply(client, HelperResponse(ok: false, error: "Неверный запрос"))
            return
        }
        guard req.cmd == "purge" else {
            reply(client, queue.sync { process(req) })
            return
        }
        // Очистка длится секунды. Здесь она задержала бы остальные запросы, а в queue —
        // управление вентиляторами и защиту от перегрева, поэтому у неё своя очередь.
        let busy = queue.sync { () -> Bool in
            defer { purging = true }
            return purging
        }
        guard !busy else {
            reply(client, HelperResponse(ok: false, error: "Очистка уже идёт"))
            return
        }
        purgeQueue.async { [self] in
            let response = purgeMemory()
            log(response.ok ? "память: файловый кэш очищен" : "память: \(response.error ?? "ошибка")")
            queue.sync { purging = false }
            reply(client, response)
        }
    }

    func reply(_ client: Int32, _ response: HelperResponse) {
        defer { close(client) }
        if let data = try? JSONEncoder().encode(response) {
            try? UnixSocket.writeLine(client, data)
        }
    }
}

// MARK: - Точка входа

let args = CommandLine.arguments.dropFirst()

let smc: SMC
do { smc = try SMC() } catch {
    FileHandle.standardError.write("fanpilotd: \(error)\n".data(using: .utf8)!)
    exit(1)
}
let controller = FanController(smc: smc)

switch args.first ?? "" {
case "list":
    printList(controller)
    exit(0)
case "keys":
    printKeys(smc)
    exit(0)
case "":
    break
default:
    print("Использование: fanpilotd [list | keys]")
    exit(2)
}

guard getuid() == 0 else {
    FileHandle.standardError.write("fanpilotd: службу нужно запускать от root (через launchd или sudo)\n".data(using: .utf8)!)
    exit(1)
}

let daemon = Daemon(controller: controller)
daemon.start()
dispatchMain()
