# RustDesk + Tailscale: установщик для своих ПК

Один набор скриптов и два готовых EXE:

| Вариант | Для чего |
|---|---|
| **Server** | Поднимает свой RustDesk-сервер (`hbbs` + `hbbr`) на этом ПК, ставит Tailscale и RustDesk. В конце печатает адрес сервера и публичный ключ. |
| **Client** | Настраивает обычный ПК: Tailscale, RustDesk, служба, постоянный пароль, доступ по IP и подключение к вашему серверу. |

Всё работает без публичных серверов RustDesk: клиенты ходят на ваш `hbbs/hbbr`
через Tailscale или локальную сеть.

**Установщик полностью офлайн по компонентам:** Tailscale, RustDesk,
RustDesk Server и NSSM уже лежат внутри EXE. Во время установки ничего
не скачивается — интернет нужен только для входа в Tailscale и связи между ПК.

## Быстрый старт

```powershell
# 1. Скачать сторонние установщики в vendor\ — ТОЛЬКО ДЛЯ СБОРКИ
#    (в git не попадают; в готовый EXE они уже входят)
powershell -ExecutionPolicy Bypass -File .\tools\Get-Vendor.ps1

# 2. Создать локальный конфиг
Copy-Item .\config.example.ps1 .\config.ps1
notepad .\config.ps1

# 3. Собрать серверный EXE и запустить его на ПК-сервере
powershell -ExecutionPolicy Bypass -File .\build\Build-OneExe.ps1 `
    -Profile Server -ConfigPath .\config.ps1 -ExePassword 'пароль-установщика'

# 4. Из result-<ПК>.txt взять адрес сервера и ключ, вписать в config.ps1
#    (RendezvousServer и RustDeskKey)

# 5. Собрать клиентский EXE
powershell -ExecutionPolicy Bypass -File .\build\Build-OneExe.ps1 `
    -Profile Client -ConfigPath .\config.ps1 -ExePassword 'пароль-установщика'
```

Готовые файлы появятся в корне проекта:

- `RustDesk Server от BaGG.exe`
- `RustDesk Client от BaGG.exe`

## Запуск без EXE (папкой)

1. Заполнить `config.ps1` (или передать параметры вручную).
2. На сервере: `install\Install-Server.bat` от администратора.
3. На клиентах: `install\Install-Client.bat` от администратора.

Батники сами запрашивают UAC. Логи и `result.txt` создаются рядом со скриптами.
`tailscale-setup.msi` / `rustdesk-setup.exe` и остальные компоненты должны лежать
рядом со скриптом или в `vendor\` — установщик ничего не скачивает.

## Первый запуск: нет аккаунта Tailscale

Если ключ не задан в `config.ps1`, серверный установщик спросит:

```
У вас уже есть аккаунт Tailscale? (y/n)
```

При ответе `n` он:

1. Откроет локальную инструкцию `help\tailscale-help.html` со скриншотами
   и пронумерованными шагами.
2. Откроет в браузере страницу входа Tailscale.
3. После нажатия Enter откроет страницу ключей `Settings → Keys`.
4. Попросит вставить ключ `tskey-auth-...` и проверит формат.

Скриншоты и подписи к ним лежат в `install\help` и попадают внутрь EXE.
Инструкция работает без интернета: картинки локальные.

В режиме Client установщик тоже может открыть эту инструкцию, но ключ
обычно выдаёт владелец tailnet.

## Режим Server

Что делает:

1. Ставит Tailscale (файл уже внутри) и авторизует по `TailscaleAuthKey`
   либо проводит по созданию аккаунта и ключа со скриншотами.
2. Раскладывает `hbbs.exe` / `hbbr.exe` в `C:\ProgramData\RustDeskServer`.
3. Ставит их службами через [NSSM](https://nssm.cc/): автозапуск, перезапуск при падении, логи в той же папке.
4. Открывает брандмауэр: TCP 21115, 21116, 21118, 21119; UDP 21116; TCP 21117.
5. Ждёт генерацию `id_ed25519.pub`, печатает публичный ключ.
6. Настраивает локальный RustDesk на этот сервер.
7. Пишет `result.txt` / `result-<ПК>.txt`: Tailscale IP, адрес сервера, ключ.

Адрес сервера — Tailscale IP этого ПК (если Tailscale включён), иначе LAN IP.
Ключ нужно перенести в `config.ps1` клиента (`RustDeskKey`) и пересобрать клиентский EXE.

## Режим Client

Что делает:

1. Ставит Tailscale и авторизует по ключу.
2. Ставит RustDesk (из локального `rustdesk-setup.exe`).
3. Ставит службу RustDesk.
4. Просит постоянный пароль (в EXE он не хранится).
5. Включает доступ по IP (`direct-server = 'Y'`) и порт 21118.
6. Прописывает `rendezvous_server`, `custom-rendezvous-server`, `relay-server` и `key`.
7. Отключает сон, пишет отчёт.

Проверка с другого ПК:

```powershell
tailscale ping <имя-в-tailnet>          # первый раз может быть relay
tailscale ping <имя-в-tailnet>          # второй раз обычно direct, 4-10 мс
Test-NetConnection <Tailscale-IP> -Port 21118
```

Подключение: RustDesk → ID `100.x.x.x` или 9-значный ID; RDP → `mstsc /v:<имя>`.

## config.ps1

Файл возвращает хэш-таблицу:

| Поле | Обязательно | Описание |
|---|---|---|
| `TailscaleAuthKey` | да | `tskey-auth-...`; можно не указывать — установщик спросит |
| `Hostname` | нет | имя в tailnet, по умолчанию имя ПК |
| `RendezvousServer` | для Client | Tailscale IP / LAN IP / DNS сервера |
| `RustDeskKey` | для Client | публичный ключ из `result.txt` сервера |

`config.ps1` в `.gitignore`: секреты не попадают в репозиторий.
Значения из него при сборке вшиваются в конкретный EXE.

## Пароль на запуск EXE

- `-ExePassword` превращается в SHA-256; в EXE хранится только хэш.
- 3 попытки, затем выход.
- Действует для установки и `--uninstall`.
- `--extract-only` работает без пароля (диагностика).
- Это защита от случайного запуска, а не шифрование: ресурсы EXE можно распаковать архиватором.

## Структура

```
install/
  Install-RemoteStack.ps1     общий скрипт, режимы Client/Server
  Install-Client.bat
  Install-Server.bat
  Uninstall-RemoteStack.ps1
  Uninstall-RemoteStack.bat
  help/
    tailscale-help.html       инструкция: аккаунт и auth key
    01-signup.png … 05-copy.png
build/
  Build-OneExe.ps1            сборка EXE (кладёт help внутрь)
  Launcher.cs                 распаковка + пароль
  Sign-Exe.ps1                самоподписанный сертификат
  app.ico
  BaGG-CodeSigning.cer
tools/
  Get-Vendor.ps1              загрузка сторонних установщиков (для сборки)
vendor/                       (gitignore) rustdesk/tailscale/server/nssm
config.example.ps1
```

## Сборка и подпись

```powershell
.\build\Build-OneExe.ps1 -Profile Client -ConfigPath .\config.ps1 -ExePassword '...'
.\build\Build-OneExe.ps1 -Profile Server -ConfigPath .\config.ps1 -ExePassword '...'
```

EXE подписывается самоподписанным сертификатом `CN=BaGG`
(создаётся один раз в `build\Sign-Exe.ps1`). SmartScreen это не убирает,
пока на целевом ПК не выполнен `Trust-Certificate.bat` от администратора.

## Удаление

```powershell
& '.\RustDesk Client от BaGG.exe' --uninstall
```

или `install\Uninstall-RemoteStack.bat`. Удаляет RustDesk, `hbbs/hbbr`,
папку сервера, правила брандмауэра и Tailscale. Спрашивает `yes`.

## Безопасность

- **Tailscale auth key** даёт право подключать ПК к вашему tailnet.
  После развёртывания отзовите его: `Settings → Keys → Revoke`.
  Не коммитьте `config.ps1` и собранные EXE.
- **Пароль RustDesk** задаётся вручную и в файлы проекта не пишется.
- **Ключ сервера** (`id_ed25519.pub`) — публичный, его можно передавать.
  Приватный `id_ed25519` лежит только на сервере в `C:\ProgramData\RustDeskServer`.
- **Сертификат подписи**: в репозитории только публичная часть (`.cer`),
  приватный ключ остаётся в хранилище Windows.

## Если что-то не работает

| Симптом | Что проверить |
|---|---|
| Порт 21118 не слушается | RustDesk → Настройки → Безопасность → «Разрешить доступ по IP», перезапустить RustDesk |
| Клиент не видит сервер | `Test-NetConnection <адрес> -Port 21116`; ключ совпадает с `id_ed25519.pub` |
| `hbbs` не стартует | `C:\ProgramData\RustDeskServer\hbbs.err.log` |
| Нет ключа сервера | `Get-Content C:\ProgramData\RustDeskServer\id_ed25519.pub` |
| Tailscale не авторизуется | срок/тип auth key, `tailscale status` |
| Нет аккаунта Tailscale | установщик откроет `help\tailscale-help.html`; вручную: `https://login.tailscale.com/start` |
| Не открылась инструкция | откройте `help\tailscale-help.html` из папки установщика или `%LOCALAPPDATA%\RemoteStack\help` |
| RDP не включается | RDP-сервер есть только в Pro/Enterprise/Education |

## Сторонние компоненты

В git их нет. Для сборки `tools\Get-Vendor.ps1` скачивает их один раз
в `vendor\`, после чего они попадают внутрь EXE. При установке ничего
не скачивается:

- [RustDesk](https://github.com/rustdesk/rustdesk) — AGPL-3.0
- [RustDesk Server](https://github.com/rustdesk/rustdesk-server) — AGPL-3.0
- [Tailscale](https://tailscale.com/) — собственные условия
- [NSSM](https://nssm.cc/) — public domain

Соблюдайте их лицензии при распространении сборок.

## Лицензия

MIT, см. `LICENSE`.
