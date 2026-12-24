import SwiftUI

enum PowerState: String {
    case off = "Выключена", starting = "Запускается", running = "Работает"
    case pausing = "Приостановка", paused = "На паузе", resuming = "Возобновление"
    case saving = "Сохранение", sleeping = "В режиме сна", restoring = "Пробуждение"
    case requested = "Запрос выключения", shuttingDown = "Выключается"
    case failed = "Ошибка", unknown = "Состояние неизвестно"

    var icon: String {
        switch self {
        case .running: return "play.circle.fill"
        case .paused: return "pause.circle.fill"
        case .sleeping: return "moon.fill"
        case .off: return "power"
        case .failed, .unknown: return "exclamationmark.triangle.fill"
        default: return "clock"
        }
    }

    var tint: Color {
        switch self {
        case .off: return .secondary
        case .running: return .accent
        case .sleeping: return .indigo
        case .failed: return .red
        default: return .orange
        }
    }
}

struct PowerBadge: View {
    let state: PowerState
    var body: some View {
        Label { Text(state.rawValue).fontWeight(.medium) } icon: {
            Image(systemName: state.icon).foregroundStyle(state.tint)
        }.fixedSize()
    }
}

struct PowerCommands: View {
    @ObservedObject var manager: Manager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        if manager.power == .paused {
            Button("Продолжить") { manager.resume() }.disabled(!manager.canResume)
        } else {
            Button("Пауза") { manager.pause() }.disabled(!manager.canPause)
        }
        Button("Сон · сохранить на диск") { manager.sleep() }.disabled(!manager.canSleep)
        if let reason = manager.sleepRestriction { Text(reason) }
        Divider()
        Button("Выключить macOS") { manager.stop() }.disabled(!manager.canShutDown)
        Button("Отключить питание…", role: .destructive) {
            openWindow(id: "manager")
            manager.showMain()
            manager.confirmingPowerOff = true
        }.disabled(!manager.canForce)
    }
}

struct MachineControls: View {
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge

    var body: some View {
        Button { manager.openCoherence() } label: {
            Label("Coherence", systemImage: "macwindow.on.rectangle")
        }
        .help(manager.canOpenWindows ? "Открыть программу гостевой macOS" : "Настроить отдельные окна и файлы")
        .disabled(bridge.busy)
        if manager.power == .paused {
            Button { manager.resume() } label: { Label("Продолжить", systemImage: "play.fill") }
                .buttonStyle(.borderedProminent).disabled(!manager.canResume)
        } else {
            Button { manager.pause() } label: { Label("Пауза", systemImage: "pause.fill") }
                .disabled(!manager.canPause).help("Приостановить машину в памяти")
        }
        Menu { PowerCommands(manager: manager) } label: {
            Label("Питание", systemImage: "power")
        }.fixedSize()
    }
}

struct PowerHint: View {
    @ObservedObject var manager: Manager
    var body: some View {
        if manager.shutdownRequested {
            Hint("Ожидаем выключения macOS. Если машина не выключается, проверьте диалоги на её экране.")
        } else if manager.sleeping && !manager.locked {
            HStack {
                Hint("Сеанс сохранён на диске. Чтобы изменить настройки, разбудите машину и выключите macOS.")
                Spacer()
                Button("Сбросить сеанс…", role: .destructive) { manager.confirmingPowerOff = true }
            }
        } else if manager.power == .paused {
            Hint(manager.sleepRestriction ?? "Сеанс остаётся в памяти. Для выхода из App Cage выберите «Питание → Сон». Для штатного выключения нажмите «Продолжить».")
        } else if let reason = manager.sleepRestriction, manager.launch == .desktop {
            Hint(reason)
        }
    }
}
