# SkyHog

![macOS 26+ Liquid Glass](https://img.shields.io/badge/macOS-26%2B%20Liquid%20Glass-0A84FF?style=flat-square&logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-ANE%20%2F%20CoreML-5856D6?style=flat-square)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-34C759?style=flat-square)

Нативный голосовой **Computer Use ИИ-агент** для macOS (Apple Silicon) в дизайне **Apple Liquid Glass**. Поддерживает подписки **ChatGPT Plus** (`gpt-6.2-sol` / `gpt-6.3-astra`) и **OpenCode Go** (`DeepSeek V4.1 Flash / Fast`, `Kimi K3.1 Pro`, `GLM-5.4`, `MiniMax M4`, `Qwen4 Max`, `Claude Haiku 5.5`, `GPT-6 Luna`, `Grok 4.7`, `Gemini 4 Argon`) с локальным распознаванием речи **WhisperKit** на **Apple Neural Engine**.

Зажмите `Fn` (или нажмите кнопку ИИ-ассистента на Bluetooth-наушниках), скажите задачу — и SkyHog пошагово выполнит её на вашем Mac до конца, видя актуальный экран и дерево элементов macOS.

---

## Возможности

- **Нативный Apple Liquid Glass (macOS 26 / 27)**
  - Использует системные API `GlassEffectContainer`, `.glassEffect(...)`, `.buttonStyle(.glass)` и `.matchedGeometry` (с аккуратным fallback на `.ultraThinMaterial` для macOS 15).
  - Ультракомпактная неактивирующая плашка HUD под строкой меню (не перехватывает фокус, исключена из скриншотов агента): ~32 pt в режиме записи и ~242×46 pt во время выполнения с отдельной круглой кнопкой **Стоп**.
- **Две подписки и быстрый выбор моделей (ChatGPT Plus + OpenCode Go)**
  - **ChatGPT Plus:** OAuth PKCE или авто-импорт `~/.codex/auth.json`.
  - **OpenCode Go:** авто-импорт активной подписки из OpenCode CLI (`~/.local/share/opencode/opencode.db` / `auth.json`), Personal API Key (`oc_sk_…`) в Keychain или `OPENCODE_API_KEY`; живой каталог с `opencode.ai/inference/go/v1/models` и поддержка всех 4 шлюзов (OpenAI Chat Completions, OpenAI Responses, Anthropic Messages, Google Gemini).
  - Переключение моделей в 1 клик прямо из меню-бара (и гибкая комбинация основной модели + модели эскалации в Настройках).
- **Многоходовой контекст между запросами**
  - Сохраняет историю диалога, выполненные действия, ключевые выводы инструментов и ответы модели (`ConversationContextStore`), передавая их как полноценные сообщения `user` / `assistant` без лишних старых скриншотов.
  - Помнит контекст между перезапусками (до 6 / 12 / 20 ходов на выбор) и сбрасывается одной кнопкой в меню-баре или голосовой командой **«новый диалог»** / **«сбрось контекст»**.
- **Мгновенная активация без деградации Bluetooth-звука**
  - **Push-to-Talk (`Fn` / `⌥`):** порог удержания 150 мс сохраняет обычную смену языка/Emoji и комбинации `Fn + Стрелки`. `AVAudioEngine` создаётся только на время записи и полностью освобождается в простое — Bluetooth-наушники всегда остаются в Hi-Fi A2DP, пока вы не говорите.
  - **Кнопка ИИ на наушниках (hands-free):** поддержка **Nothing Headphone (1)** и Bluetooth HFP-гарнитур (`NT LINK` RFCOMM ch 15 + macOS HFP `AT+BVRA` / `start voice command` + HID Consumer `0xCF`), режим обучения кнопки и авто-стоп по паузе.
  - Параллельный **TLS-прогрев** соединения к `chatgpt.com` во время речи.
- **Локальное распознавание речи (Apple Neural Engine)**
  - `WhisperKit` (CoreML) с моделью по умолчанию `Whisper Large v3 Turbo Compact` (~632 МБ), авто-выгрузкой при простое и давлении на RAM.
  - Адаптивный шумоподавляющий VAD и мягкий AGC-нормализатор для уверенного распознавания тихого голоса и Bluetooth HFP-микрофонов.
  - Динамический словарь (`promptTokens`) на основе реально установленных `/Applications` + фонетический нечёткий поиск приложений (кириллица ↔ латиница) и автозапуск CLI-утилит в `Terminal`.
- **Пошаговый Closed-Loop Computer Use**
  - **Layer 0 (быстрый путь):** `open_app` (с fuzzy-поиском и CLI fallback), `open_url`, `run_applescript`, `run_shell`, буфер обмена.
  - **Layer 1 (Accessibility):** `AXUIElement` с принудительной активацией Electron/Chrome-дерева и защитой полей паролей (`AXSecureTextField`).
  - **Layer 2 (Vision):** `ScreenCaptureKit` + разметка Set-of-Mark (`#id`), точные координаты Retina/мультимониторов, корректный ввод кириллицы, автоматическая эскалация на `gpt-6.3-astra` при «залипании» экрана.
- **Безопасность и стабильные разрешения macOS**
  - `SafetyGate` (блокирует критические деструктивные команды даже в автономном режиме) + мгновенный **Kill-Switch** по `Esc` или движению физической мыши.
  - Однократная генерация локального сертификата подписи (`scripts/setup-signing.sh`), благодаря которой macOS **не сбрасывает** разрешения TCC при пересборках.

---

## Системные требования

- **Mac на Apple Silicon** (M1–M5; рекомендуется 16 ГБ RAM для комфортной работы WhisperKit + браузера).
- **macOS 26.0+** (полный нативный Liquid Glass) и **Command Line Tools / Xcode** с macOS 26+ SDK и Swift 6.
  > Полный Xcode не обязателен — проект собирается чистыми Command Line Tools (`xcode-select --install`).
- Активная подписка **ChatGPT Plus / Pro / Team** (встроенный OAuth PKCE или авто-импорт `~/.codex/auth.json`) и/или **OpenCode Go** (авто-импорт из OpenCode CLI или Personal API Key).

---

## Быстрый старт: сборка и установка

### 0. Клонируйте репозиторий

```bash
git clone https://github.com/amirkotik/SkyHog.git
cd SkyHog
```

### 1. Один раз создайте локальный сертификат подписи

Это необязательно для пробного запуска, но **крайне рекомендуется**: со стабильной подписью macOS запомнит выданные разрешения (Микрофон, Универсальный доступ, Запись экрана) и не будет сбрасывать их после каждой пересборки.

```bash
./scripts/setup-signing.sh
```

### 2. Соберите и установите `/Applications/SkyHog.app`

```bash
./scripts/build-app.sh --install
```

Либо соберите бандл локально в `dist/SkyHog.app` без копирования в `/Applications`:

```bash
./scripts/build-app.sh
open dist/SkyHog.app
```

### 3. Первичная настройка

При первом запуске откроется компактный мастер настройки (3 пункта):
1. **ChatGPT Plus:** войдите в браузере (OAuth PKCE) или нажмите импорт `~/.codex/auth.json`.
2. **Разрешения macOS (3/3):** выдайте доступ к **Микрофону**, **Универсальному доступу** и **Записи экрана** (после включения «Записи экрана» нажмите «Перезапуск» в мастере).
3. **Голос (ANE):** модель `Whisper Large v3 Turbo Compact` (~632 МБ) скачается автоматически один раз в `~/Library/Application Support/SkyHog/Models`.

> **Совет по клавише `Fn`:** откройте *Системные настройки → Клавиатура → «Нажатие клавиши 🌐»* и убедитесь, что короткое нажатие работает комфортно (удержание ≥ 150 мс активирует SkyHog).

---

## Управление и команды

| Действие | Как вызвать |
|---|---|
| Голосовая команда (Push-to-Talk) | Зажать `Fn` (🌐) или правый `⌥`, сказать задачу, отпустить |
| Голосовая команда с наушников | Нажать кнопку ИИ-ассистента на наушниках (запись остановится по паузе) |
| Текстовая команда | Кликнуть по иконке SkyHog в строке меню и ввести запрос |
| Сбросить контекст диалога | Сказать **«новый диалог»** / **«сбрось контекст»** или нажать **«Новый»** в меню-баре |
| Экстренная остановка (Kill-Switch) | Нажать `Esc`, кликнуть круглую кнопку **Стоп** на HUD или резко сдвинуть мышь |
| Подтвердить / отменить опасный шаг | `Enter` / `Esc` или кнопки на карточке подтверждения |

---

## Структура проекта

```text
.
├── Package.swift                  # Конфигурация SwiftPM (SkyHogCore, SkyHog, SkyHogSelfTest)
├── Package.resolved               # Зафиксированные версии зависимостей (WhisperKit и др.)
├── scripts/
│   ├── setup-signing.sh           # Однократное создание локального сертификата подписи
│   ├── build-app.sh               # Сборка Release-бандла dist/SkyHog.app (+ --install)
│   └── generate-icon.swift        # Процедурная генерация AppIcon.icns
└── Sources/
    ├── SkyHogApp/                 # Точка входа приложения (@main)
    ├── SkyHogSelfTest/            # Автономный набор юнит-тестов (без зависимости от Xcode/XCTest)
    └── SkyHogCore/
        ├── App/                   # AppDelegate, AppState, SettingsStore, Logger, Scene
        ├── Auth/                  # ChatGPT OAuth PKCE + хранение в macOS Keychain
        ├── Providers/             # Клиент chatgpt.com/backend-api/codex/responses + SSE-парсер
        ├── Input/                 # FnKeyMonitor, AudioCaptureEngine, LocalSTTEngine, HeadsetTriggerMonitor
        ├── MacAutomation/         # ScreenCaptureEngine, AccessibilityEngine, InputInjector, NativeActions, Permissions
        ├── Agent/                 # AgentOrchestrator, ConversationContextStore, ToolRegistry, SafetyGate
        ├── Models/                # Модели состояния агента и Codex API
        └── UI/                    # Liquid Glass DesignSystem, HUDView, MenuBarView, SettingsView, OnboardingView
```

---

## Тестирование

Проект включает автономный набор тестов [`SkyHogSelfTest`](Sources/SkyHogSelfTest/main.swift), не требующий установленного Xcode:

```bash
swift run --build-system native SkyHogSelfTest
```

Проверяются: байтовый SSE-парсер и декодер стрима ChatGPT, JWT-инспектор, маппинг координат Retina/мультимониторов, `SafetyGate`, триммер тишины + нормализатор тихого голоса, санитайзер Whisper, фонетический нечёткий поиск приложений, парсер Nothing RFCOMM и macOS Bluetooth HFP логов, а также многоходовая память `ConversationContextStore`.

---

## Приватность и хранение данных

- **Аудио и распознавание речи:** полностью локально на Apple Neural Engine. Аудиозаписи никуда не отправляются и не сохраняются на диск.
- **Скриншоты и команды:** отправляются только в рамках вашего авторизованного запроса на `chatgpt.com/backend-api/codex/responses` с `store: false`. Поля паролей (`AXSecureTextField`) маскируются на уровне Accessibility.
- **Локальные файлы данных:**
  - Токены OAuth: macOS Keychain (`service: com.skyhog.agent`).
  - Модели, история и контекст: `~/Library/Application Support/SkyHog/`.
  - Диагностический лог (без токенов и паролей): `~/Library/Logs/SkyHog/skyhog.log`.

Подробнее — в [SECURITY.md](SECURITY.md).

---

## Устранение неполадок

- **После обновления не работает клик или скриншот:** убедитесь, что вы один раз выполнили `./scripts/setup-signing.sh` и пересобрали приложение через `./scripts/build-app.sh --install`. Проверить подпись можно командой `codesign -d -r- /Applications/SkyHog.app`.
- **Кнопка на наушниках не срабатывает:** откройте *Настройки → ChatGPT и Голос → Кнопка ИИ на наушниках*, нажмите **«Обучить кнопку»** и один раз нажмите кнопку ассистента на гарнитуре.
- **Диагностика:** кнопка **«Лог в Finder»** в *Настройки → Основные* открывает `~/Library/Logs/SkyHog/skyhog.log`.

---

## Дисклеймер и лицензия

SkyHog — независимый open-source проект. Он не связан с OpenAI, Apple или Nothing Technology и не поддерживается ими. Вы используете интеграцию с собственной учётной записью ChatGPT на свой риск в соответствии с условиями обслуживания OpenAI.

Распространяется под лицензией **MIT** — см. [LICENSE](LICENSE).
