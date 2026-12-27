import Darwin
import Foundation

/// Состояние оперативной памяти. Считается так же, как в «Мониторинге системы».
struct MemoryInfo: Equatable {
    let total: UInt64
    /// Занято программами и системой. Очистка кэша эту память не освобождает.
    let used: UInt64
    /// Файловый кэш — его и сбрасывает очистка.
    let cached: UInt64
    let swapUsed: UInt64
    /// Система сообщает, что памяти не хватает.
    let isLow: Bool

    /// mach_host_self() при каждом вызове добавляет ссылку на порт, поэтому берём его один раз.
    private static let host = mach_host_self()

    static func read() -> MemoryInfo? {
        var vm = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let rc = withUnsafeMutablePointer(to: &vm) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(host, HOST_VM_INFO64, $0, &count)
            }
        }
        guard rc == KERN_SUCCESS else { return nil }

        let page = UInt64(vm_kernel_page_size)
        let purgeable = UInt64(vm.purgeable_count)
        let app = UInt64(vm.internal_page_count) - min(purgeable, UInt64(vm.internal_page_count))

        var swap = xsw_usage()
        var swapSize = MemoryLayout<xsw_usage>.size
        sysctlbyname("vm.swapusage", &swap, &swapSize, nil, 0)

        // 1 — норма, 2 — предупреждение, 4 — критический уровень.
        var pressure: Int32 = 1
        var pressureSize = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &pressureSize, nil, 0)

        return MemoryInfo(
            total: ProcessInfo.processInfo.physicalMemory,
            used: (app + UInt64(vm.wire_count) + UInt64(vm.compressor_page_count)) * page,
            cached: (UInt64(vm.external_page_count) + purgeable) * page,
            swapUsed: swap.xsu_used,
            isLow: pressure > 1
        )
    }
}

/// Программа и память, которую она занимает вместе со вспомогательными процессами.
struct AppMemory: Identifiable, Equatable {
    var id: String { path }
    let path: String
    let name: String
    let pids: [pid_t]
    let bytes: UInt64
}

enum ProcessMemory {
    /// Память по программам: путь к .app → байты. Процессы других пользователей без root не видны.
    static func byApp() -> [String: UInt64] {
        var result: [String: UInt64] = [:]
        for pid in allPids() {
            guard let bytes = footprint(pid), let app = appPath(pid) ?? ownerPath(pid) else { continue }
            result[app, default: 0] += bytes
        }
        return result
    }

    /// Внешний .app, внутри которого лежит программа: у «Chrome Helper» это Google Chrome.app.
    static func appPath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 else { return nil }
        let path = String(cString: buffer)
        guard let end = path.range(of: ".app/") else { return nil }
        return String(path[..<path.index(before: end.upperBound)])
    }

    private static func allPids() -> [pid_t] {
        // Запас на процессы, которые появятся между двумя вызовами.
        var pids = [pid_t](repeating: 0, count: Int(max(proc_listallpids(nil, 0), 0)) + 64)
        let n = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        return Array(pids.prefix(Int(max(n, 0))))
    }

    private static func footprint(_ pid: pid_t) -> UInt64? {
        var info = rusage_info_v0()
        let rc = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V0, $0)
            }
        }
        return rc == 0 ? info.ri_phys_footprint : nil
    }

    /// Программа, для которой работает процесс, лежащий вне .app: например, вкладки Safari — это процессы WebKit.
    private static func ownerPath(_ pid: pid_t) -> String? {
        guard let owner = responsiblePid?(pid), owner > 0 else { return nil }
        return appPath(owner)
    }

    /// Функция не описана в SDK (ей пользуется «Мониторинг системы»), поэтому ищем её при запуске:
    /// если Apple её уберёт, такие процессы просто не попадут в сумму.
    private static let responsiblePid: (@convention(c) (pid_t) -> pid_t)? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2)
        guard let f = dlsym(rtldDefault, "responsibility_get_pid_responsible_for_pid") else { return nil }
        return unsafeBitCast(f, to: (@convention(c) (pid_t) -> pid_t).self)
    }()
}

func formatBytes(_ bytes: UInt64) -> String {
    let mb = Double(bytes) / 1_048_576
    return mb < 1000 ? "\(Int(mb.rounded())) МБ" : String(format: "%.1f ГБ", mb / 1024)
}
