import SwiftUI
import SMCKit

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("resetOnQuit") private var resetOnQuit = true
    @State private var showAllSensors = false

    /// Окно не выше экрана: с раскрытыми списками содержимое длиннее, и кнопки внизу было бы не достать.
    private var maxHeight: CGFloat { (NSScreen.main?.visibleFrame.height ?? 800) - 16 }

    var body: some View {
        ScrollView { content }
            .frame(width: 360)
            .frame(maxHeight: maxHeight)
            // Без fixedSize ScrollView в окне строки меню схлопывается.
            .fixedSize(horizontal: false, vertical: true)
            .onDisappear {
                model.showApps = false
                model.memoryNote = nil
            }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 14) {
            header

            if !model.smcAvailable {
                Text("Нет доступа к SMC. Датчики и вентиляторы недоступны.")
                    .foregroundStyle(.red)
            } else if !model.loaded {
                ProgressView("Ищу датчики…").frame(maxWidth: .infinity)
            } else if model.fans.isEmpty {
                Text("Вентиляторы не найдены (у MacBook Air их нет).")
                    .foregroundStyle(.secondary)
            }

            ForEach(model.fans) { fan in
                FanRow(fan: fan)
                Divider()
            }

            sensorsSection
            Divider()
            if let memory = model.memory {
                memorySection(memory)
                Divider()
            }
            footer
        }
        .padding(16)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("FanPilot").font(.title2.bold())
            Spacer()
            if let t = model.cpuTemperature {
                Text("CPU \(Int(t.rounded()))°")
                    .font(.title2.monospacedDigit())
                    .foregroundStyle(temperatureColor(t))
            }
        }
    }

    private var sensorsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Температуры").font(.headline)
            ForEach(model.groupSummary) { item in
                HStack {
                    Text(item.group.title)
                    Spacer()
                    Text("\(Int(item.celsius.rounded()))°")
                        .monospacedDigit()
                        .foregroundStyle(temperatureColor(item.celsius))
                }
            }
            DisclosureGroup("Все датчики (\(model.sensors.count))", isExpanded: $showAllSensors) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(model.sensors) { s in
                            HStack {
                                Text(s.name).lineLimit(1)
                                Text(s.key).font(.caption.monospaced()).foregroundStyle(.secondary)
                                Spacer()
                                Text(String(format: "%.1f°", s.celsius)).monospacedDigit()
                            }
                        }
                    }
                }
                .frame(maxHeight: 220)
            }
        }
    }

    private func memorySection(_ m: MemoryInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("Оперативная память").font(.headline)
                Spacer()
                Text("\(formatBytes(m.used)) из \(m.total >> 30) ГБ")
                    .monospacedDigit()
                    .foregroundStyle(m.isLow ? Color.orange : Color.primary)
            }
            ProgressView(value: min(Double(m.used) / Double(m.total), 1))
            Text("кэш \(formatBytes(m.cached)) · подкачка \(formatBytes(m.swapUsed))\(m.isLow ? " · памяти не хватает" : "")")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("Очистить ОЗУ") { model.cleanMemory() }
                    .disabled(!model.helperRunning || model.cleaningMemory)
                if model.cleaningMemory {
                    ProgressView().controlSize(.small)
                }
                if let note = model.memoryNote {
                    Text(note.text)
                        .font(.caption)
                        .foregroundStyle(note.isError ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            DisclosureGroup("Что занимает память", isExpanded: $model.showApps) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Очистка сбрасывает только кэш. Память программ освободится, если их закрыть.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    ForEach(model.topApps) { app in
                        HStack(spacing: 6) {
                            Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                                .resizable()
                                .frame(width: 16, height: 16)
                            Text(app.name).lineLimit(1)
                            Spacer()
                            Text(formatBytes(app.bytes)).monospacedDigit()
                            Button("Закрыть") { model.quitApp(app) }.controlSize(.small)
                        }
                    }
                }
                .padding(.vertical, 4)
            }
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(model.helperRunning ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(model.helperRunning ? "Служба управления работает" : "Только просмотр: служба не установлена")
                    .font(.callout)
            }
            if !model.helperRunning {
                Text("Для управления оборотами выполните в Терминале:\nsudo ./scripts/install-helper.sh")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if let err = model.lastError {
                Text(err).font(.caption).foregroundStyle(.red)
            }

            if model.helperRunning {
                Stepper(value: Binding(get: { model.config.safetyCelsius },
                                       set: { model.setSafety($0) }),
                        in: 70...100, step: 5) {
                    Text("Аварийный максимум с \(Int(model.config.safetyCelsius))°")
                }
            }
            Toggle("Запускать при входе в систему",
                   isOn: Binding(get: { model.launchAtLogin }, set: { model.toggleLaunchAtLogin($0) }))
            Toggle("Вернуть авто при выходе", isOn: $resetOnQuit)

            HStack {
                Button("Всё в авто") { model.resetAll() }
                    .disabled(!model.helperRunning)
                Spacer()
                Button("Выход") { model.quit(resetFans: resetOnQuit) }
                    .keyboardShortcut("q")
            }
        }
    }
}

func temperatureColor(_ t: Double) -> Color {
    switch t {
    case ..<60: return .primary
    case ..<80: return .orange
    default: return .red
    }
}

// MARK: - Вентилятор

struct FanRow: View {
    let fan: FanInfo
    @EnvironmentObject var model: AppModel
    @State private var rpm: Double = 0

    private var mode: FanMode { model.config.mode(for: fan.id) }

    private var range: ClosedRange<Double> {
        fan.maxRPM > fan.minRPM ? fan.minRPM...fan.maxRPM : fan.minRPM...(fan.minRPM + 1)
    }

    /// 0 — авто, 1 — фиксированные обороты, 2 — по датчику.
    private var kind: Binding<Int> {
        Binding(
            get: {
                switch mode {
                case .auto: return 0
                case .fixed: return 1
                case .sensor: return 2
                }
            },
            set: { newValue in
                switch newValue {
                case 1:
                    rpm = min(max(fan.rpm, fan.minRPM), fan.maxRPM)
                    model.setMode(.fixed(rpm: rpm), fan: fan.id)
                case 2:
                    model.setMode(.sensor(key: model.defaultSensorKey, low: 50, high: 85), fan: fan.id)
                default:
                    model.setMode(.auto, fan: fan.id)
                }
            }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text(fan.name).font(.headline)
                Spacer()
                Text("\(Int(fan.rpm.rounded())) об/мин").monospacedDigit()
            }
            ProgressView(value: fan.load)
            Text("мин \(Int(fan.minRPM)) · макс \(Int(fan.maxRPM))\(fan.isManual ? " · ручной режим" : "")")
                .font(.caption)
                .foregroundStyle(.secondary)

            Picker("Режим", selection: kind) {
                Text("Авто").tag(0)
                Text("Обороты").tag(1)
                Text("По датчику").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(!model.helperRunning)

            switch mode {
            case .auto:
                EmptyView()
            case .fixed:
                HStack {
                    Slider(value: $rpm, in: range, step: 50, onEditingChanged: { editing in
                        if !editing { model.setMode(.fixed(rpm: rpm), fan: fan.id) }
                    })
                    Text("\(Int(rpm))").monospacedDigit().frame(width: 48, alignment: .trailing)
                }
            case .sensor(let key, let low, let high):
                sensorControls(key: key, low: low, high: high)
            }
        }
        .onAppear(perform: syncRPM)
        .onChange(of: mode) { _ in syncRPM() }
    }

    private func syncRPM() {
        if case .fixed(let r) = mode { rpm = r } else { rpm = min(max(fan.rpm, fan.minRPM), fan.maxRPM) }
    }

    @ViewBuilder
    private func sensorControls(key: String, low: Double, high: Double) -> some View {
        Picker("Датчик", selection: Binding(
            get: { key },
            set: { model.setMode(.sensor(key: $0, low: low, high: high), fan: fan.id) }
        )) {
            ForEach(model.sensors) { s in
                Text("\(s.name) · \(s.key) · \(Int(s.celsius))°").tag(s.key)
            }
            if !model.sensors.contains(where: { $0.key == key }) {
                Text("\(key) (нет данных)").tag(key)
            }
        }
        Stepper(value: Binding(
            get: { low },
            set: { model.setMode(.sensor(key: key, low: min($0, high - 5), high: high), fan: fan.id) }
        ), in: 20...95, step: 5) {
            Text("Минимум до \(Int(low))°")
        }
        Stepper(value: Binding(
            get: { high },
            set: { model.setMode(.sensor(key: key, low: low, high: max($0, low + 5)), fan: fan.id) }
        ), in: 25...100, step: 5) {
            Text("Максимум с \(Int(high))°")
        }
    }
}
