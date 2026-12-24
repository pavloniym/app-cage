import SwiftUI

struct CoherencePanel: View {
    @Binding var profile: Profile
    @ObservedObject var manager: Manager
    @ObservedObject var bridge: Bridge

    var body: some View {
        Panel("Coherence · отдельные окна и файлы", "macwindow.on.rectangle") {
            Hint("Программы выполняются внутри контейнера. В окне Mac видна область гостевого экрана. Для некоторых меню и диалогов нужен весь экран.")
            if profile.integration || !profile.selectedApps.isEmpty {
                Divider()
                HStack {
                    Text("Выбранные программы").font(.headline)
                    Spacer()
                    Button(profile.selectedApps.isEmpty ? "Выбрать программы…" : "Изменить выбор…") {
                        manager.openCoherence(editing: true)
                    }.buttonStyle(.borderedProminent).disabled(!manager.canOpenWindows || bridge.busy)
                }
                if profile.selectedApps.isEmpty {
                    Hint(manager.canOpenWindows ? "Пока ничего не выбрано. Отметьте нужные программы для этого контейнера." :
                        "Для выбора программ войдите в гостевую macOS с установленным компонентом.")
                }
                ForEach(profile.selectedApps) { app in
                    HStack {
                        Image(systemName: "macwindow").foregroundStyle(.secondary)
                        Text(app.name).lineLimit(1).help(app.path)
                        Spacer()
                        Button("Открыть") { manager.launchCoherence(app) }
                            .disabled(!manager.canOpenWindows || bridge.busy)
                        Button {
                            manager.selectCoherenceApps(profile.selectedApps.filter { $0.id != app.id }, for: profile.id)
                        } label: { Image(systemName: "minus.circle") }
                            .help("Убрать из Coherence. Программа останется в гостевой macOS.")
                            .disabled(manager.activity != nil)
                    }
                }
            }
            Divider()
            if !manager.installed {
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
            Button("Файлы гостевой macOS") { manager.page = .files }.disabled(bridge.busy)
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
                Hint("Если компонент установлен, нажмите «Запустить», войдите в гостевую macOS и выберите нужные программы для Coherence.")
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
