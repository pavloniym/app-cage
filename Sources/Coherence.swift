import SwiftUI

struct CoherencePanel: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge

    var body: some View {
        Panel("Coherence · отдельные окна и файлы", "macwindow.on.rectangle") {
            Hint("Запускайте программы гостевой macOS в окнах на этом Mac. Каждое окно показывает часть общего экрана машины. Для меню и диалогов может понадобиться весь экран.")
            Divider()
            if !profile.installed(.desktop) {
                Hint("Сначала установите macOS на вкладке «Обзор».")
                Button("Перейти к установке macOS") { manager.page = .overview }
            } else if manager.sleeping {
                Hint("Разбудите машину и войдите в macOS. Чтобы установить компонент, сначала штатно выключите машину.")
            } else if manager.shutdownRequested {
                Hint("После выключения можно будет запустить установщик или изменить настройки.")
            } else if manager.power == .paused {
                Hint("На паузе гостевые окна и файлы недоступны. Нажмите «Продолжить».")
            } else if manager.running {
                session
            } else {
                setup
            }
        }
    }

    @ViewBuilder private var session: some View {
        if manager.launch != .desktop {
            Label("Загружена с установочным диском", systemImage: "opticaldisc")
            Hint("На экране машины откройте Finder → Install → Install.command. Дождитесь Done, выключите macOS и нажмите «Запустить». В этом режиме нет связи с компонентом.")
            Button("Показать экран") { manager.viewing = .desktop }
        } else if manager.canOpenWindows {
            Label("Гостевой компонент подключён", systemImage: "checkmark.circle.fill").foregroundStyle(Color.accent)
            HStack {
                Button("Открыть программу…") { manager.openCoherence() }.buttonStyle(.borderedProminent)
                Button("Файлы гостевой macOS") { manager.page = .files }
            }.disabled(bridge.busy)
        } else {
            if profile.integration {
                Label("Ожидание гостевого компонента", systemImage: "clock")
                Hint("Войдите в учётную запись macOS, для которой установлен компонент. Если после входа подключения нет, выключите машину и выберите «Переустановить компонент».")
            } else {
                Label("Coherence выключен", systemImage: "power")
                Hint("Машина запущена без канала связи с гостевой macOS. Сохраните работу и выключите её. Затем здесь появится кнопка «Настроить Coherence». Пауза и сон сохраняют текущую конфигурацию.")
            }
            HStack {
                if profile.integration { Button("Показать экран") { manager.viewing = .desktop } }
                Button("Выключить macOS для настройки") { manager.stop() }.disabled(!manager.canShutDown)
            }
        }
    }

    private var setup: some View {
        Group {
            if profile.integration {
                Label("Канал связи включён", systemImage: "checkmark.circle")
                Hint("Если компонент уже установлен, нажмите «Запустить» и войдите в гостевую macOS. После подключения нажмите «Coherence» и выберите программу.")
            }
            Text("1. Запустите установщик ниже. Машина загрузится без сети и общих папок.\n2. Внутри macOS откройте Finder → Install → Install.command. Дождитесь Done.\n3. Выключите гостевую macOS. Нажмите «Запустить», войдите в систему и нажмите «Coherence».")
                .font(.callout).lineSpacing(5).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button(profile.integration ? "Переустановить компонент" : "Настроить Coherence") {
                    profile.integration = true
                    manager.start(.coherence)
                }.buttonStyle(.borderedProminent)
                Hint("Установка для текущего пользователя гостевой macOS. Язык и часовой пояс сохранятся.")
            }
            Toggle("Канал связи с гостевым компонентом", isOn: $profile.integration).toggleStyle(.switch)
                .help("Включите вручную, если компонент уже установлен. Отключение разрывает доступ к окнам и файлам.")
        }.disabled(manager.settingsLocked)
    }
}
