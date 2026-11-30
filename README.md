# shotkey

[English](README.en.md)

Скриншоты по Cmd+Shift+4 и запись экрана без звука по Cmd+Shift+3 в macOS без системного процесса `screencapture`.

| Клавиши | Действие |
| --- | --- |
| Cmd+Shift+4 | выделенная область; Space — окно под курсором, клик снимает его; Esc или правый клик — отмена |
| + Ctrl | в другое место: в файл, если по умолчанию буфер обмена, и наоборот |
| Cmd+Shift+3 | запись видео: область, Space и клик — окно, клик без протягивания — весь экран; Esc или правый клик — отмена |
| Cmd+Shift+3 ещё раз | остановить запись; то же — клик по красной точке в строке меню |

Куда сохранять скриншот, берётся из системных настроек скриншотов (`defaults read com.apple.screencapture`):
`target-screenshot` / `target` = `clipboard` — буфер обмена, иначе файл в `location` (по умолчанию `~/Desktop`).
Звук затвора играет, если включены звуковые эффекты интерфейса.

Запись — `.mov`, H.264, 30 fps, в разрешении Retina, с курсором, без звука; микрофон не запрашивается.
Файл ложится в `~/Library/Caches/shotkey/recordings/`, а в буфер обмена — ссылка на него:
Cmd+V в Finder копирует файл, в чате прикладывает видео. Записи старше 7 дней удаляются при начале новой.
Вокруг записываемой области или окна (по его месту на старте) — красная рамка 2 pt: клики проходят сквозь неё, на видео её нет.
Пока идёт запись, в строке меню горит красная точка; если записывается строка меню, точка видна и на видео
(на macOS 27 строка меню — одно окно WindowServer, исключить из захвата её нельзя). Esc запись не останавливает.

## Зачем

Системный Cmd+Shift+4 на macOS 27.0.1 работает ненадёжно, и исправить это настройками нельзя.

**Задержка прицела.** Первый скриншот после ~35 минут без звука показывает прицел с задержкой ~2 s.
`/usr/sbin/screencapture` слинкован с AudioToolbox и при запуске обращается к `AudioComponentRegistrar`.
Тот к этому времени уже выгружен, а при холодном старте запускает `CarbonComponentScanner.x86-64` под Rosetta (~1.8 s).
Замер по логам за 3 дня: 5 из 25 скриншотов ждали 1.9–2.2 s, остальные стартовали за ~70 ms.

**Пропущенные нажатия.** Пока прицела нет, кажется, что хоткей не сработал. Его нажимают снова,
и скриншот получается со второго-третьего раза.

**Это не чинится снаружи.** `screencapture` — системный процесс, его запускает система на каждое нажатие,
а выгрузку `AudioComponentRegistrar` по простою не отключить. Поэтому shotkey заменяет сам путь
до снимка: агент уже запущен, на нажатие не стартует ни один процесс, и AudioToolbox не участвует.

**Только то, что нужно.** Скриншот всего экрана по Cmd+Shift+3 не используется: эти клавиши shotkey
отдал быстрой записи экрана, системный шорткат выключается. Остальное повторяет системное поведение: те же клавиши,
то же место сохранения из настроек `com.apple.screencapture`, звук затвора, фокус остаётся
у активного приложения.

## Как работает

1. Агент постоянно запущен и держит хоткеи через Carbon `RegisterEventHotKey`: без Accessibility и event tap.
2. Снимок делает ScreenCaptureKit (`SCScreenshotManager`) прямо в этом процессе: на нажатие не стартует ни одного процесса.
3. Для Cmd+Shift+4 — прозрачная non-activating панель на каждом экране. Панель становится key
   без активации shotkey: фокус и меню-бар остаются у активного приложения, окна снимаются как выглядят.
   Панель исключена из захвата (`sharingType = .none`) и убирается до снимка.
4. Для Cmd+Shift+3 — тот же оверлей, затем `SCStream` с `SCRecordingOutput`: файл пишет сама ScreenCaptureKit.

В логе на каждый снимок: размер, куда ушёл и сколько миллисекунд прошло от нажатия.

## Сборка и установка

Нужны Xcode Command Line Tools (Swift 6), macOS 15+.

```sh
make                       # build/shotkey.app
make install               # ~/Applications/shotkey.app + LaunchAgent com.falaleev.shotkey
make system-shortcuts-off  # выключить системные Cmd+Shift+3/4, иначе их перехватит система
```

После `make install` дай доступ: System Settings → Privacy & Security → Screen & System Audio Recording → shotkey.
Системный запрос появляется один раз; агент ждёт разрешения и перезапускается сам, когда оно появится (или после «Quit & Reopen» в настройках).

Подпись: если в связке ключей login есть сертификат `Local Code Signing`, сборка подписывается им,
и разрешение переживает пересборку. Без него подпись ad-hoc: macOS привязывает разрешение к конкретной
сборке, после каждой переустановки его надо выдать заново. Создать самоподписанный сертификат
(доверие к нему не нужно, `codesign` подписывает и так):

```sh
cat > cs.cnf <<EOF
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = Local Code Signing
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
EOF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cs.cnf
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out cs.p12 -passout pass:tmp -name "Local Code Signing"
security import cs.p12 -k ~/Library/Keychains/login.keychain-db -P tmp -T /usr/bin/codesign
rm key.pem cs.p12
```

Другой сертификат: `make install SIGN_IDENTITY="Apple Development: …"`.

## Обслуживание

```sh
make status               # состояние агента в launchd
make log                  # ~/Library/Logs/shotkey.log
make run                  # запустить сборку в терминале (агент перед этим останови)
make uninstall            # убрать агента и приложение
make system-shortcuts-on  # вернуть системные шорткаты
```
