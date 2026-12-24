# Сторонние компоненты

[App Cage](../README.md) использует сторонние компоненты на условиях их собственных лицензий. Файлы лицензий Linux и Xray относятся к соответствующим компонентам.

| Компонент | Назначение и материалы |
| --- | --- |
| [Alpine Linux 3.25.1](https://dl-cdn.alpinelinux.org/alpine/v3.25/releases/aarch64/) | Ядро Linux 7.3.9 и модули arm64 из образа virt. [GPL-2.0](../Resources/Linux-GPL-2.0.txt) · [Рецепт сборки](https://github.com/alpinelinux/aports/tree/v3.25.1/main/linux-lts) |
| [Xray-core v26.12.22](https://github.com/XTLS/Xray-core/tree/v26.12.22) | Исполняемый файл Xray для Linux arm64. [MPL-2.0](https://github.com/XTLS/Xray-core/blob/v26.12.22/LICENSE) |
| [ca-certificates](https://github.com/alpinelinux/aports/tree/v3.25.1/main/ca-certificates) | Корневые сертификаты для TLS внутри шлюза |
| [Go](https://go.dev/LICENSE), [gVisor](https://github.com/google/gvisor) и другие модули | Версии зависимостей приведены в [go.mod](../Gateway/go.mod), контрольные суммы в [go.sum](../Gateway/go.sum). Уведомления и лицензии включены в `Contents/Resources/ThirdParty.txt`. |

В [релизе v0.2.0](https://github.com/pavloniym/app-cage/releases/tag/v0.2.0) доступен архив [Router-sources.tar](https://github.com/pavloniym/app-cage/releases/download/v0.2.0/Router-sources.tar) с исходным кодом ядра, патчами, конфигурацией и рецептами Alpine, исходниками Xray и пакета сертификатов. Для обычной установки приложения этот архив не нужен.

[Сценарий сборки шлюза](../Scripts/Router.py) проверяет SHA-256 загружаемых архивов. Собственный процесс инициализации гостевого Linux находится в [Gateway/router](../Gateway/router). macOS, IPSW и сторонние пользовательские приложения в релиз не входят.
