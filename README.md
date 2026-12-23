# SkyHog

![macOS 26+ Liquid Glass](https://img.shields.io/badge/macOS-26%2B%20Liquid%20Glass-0A84FF?style=flat-square&logo=apple)
![Apple Silicon](https://img.shields.io/badge/Apple%20Silicon-ANE%20%2F%20CoreML-5856D6?style=flat-square)
![Swift 6](https://img.shields.io/badge/Swift-6-F05138?style=flat-square&logo=swift&logoColor=white)
![License: MIT](https://img.shields.io/badge/License-MIT-34C759?style=flat-square)

Нативный голосовой и текстовый **Computer Use ИИ-агент** для macOS (Apple Silicon) в дизайне **Apple Liquid Glass** — полная локальная замена **OpenAI Skydive**. Работает по умолчанию на **OpenCode Go** (`DeepSeek V4.1 Flash Fast` ~330–490 tok/s + авто-эскалация `Kimi K3.1 Pro Fast`, плюс `GLM-5.4`, `MiniMax M4`, `Qwen4 Max`, `Claude Haiku 5.5`, `GPT-6 Luna`, `Grok 4.7`, `Gemini 4 Argon`) и поддерживает **ChatGPT Plus** (`gpt-6.2-sol` / `gpt-6.3-astra`), с мгновенным встроенным распознаванием речи **Apple Speech** (без нагрева и загрузки моделей) и режимом **Skydive Live** (постоянное прослушивание в сессии).

Нажмите или удерживайте `⌥Space` (либо кнопку ИИ на наушниках Nothing Headphone (1)) — и SkyHog выполнит задачу на вашем Mac или нарисует визуальные подсказки прямо поверх экрана.

---

## Возможности

- **Нативный Apple Liquid Glass (macOS 26 / 27) и 1-в-1 Skydive UX**
  - Системные API `GlassEffectContainer`, `.glassEffect(...)`, `.buttonStyle(.glass)` и `.matchedGeometry`.
  - **Единый триггер `⌥Space` (Option + Space) + Skydive Live:** короткое нажатие открывает плавающую **Live-панель** — агент слушает постоянно (можно просто говорить команды и правки «стоп» / «пауза» / «левее» / «отбой» без нажатий клавиш, либо печатать текстом), повторное нажатие `⌥Space`, кнопка `✕` или «отбой» закрывает сессию и сразу освобождает Bluetooth A2DP. Удержание `⌥Space` ≥ 220 мс — быстрый Push-to-Talk. Клавиши `Fn/🌐` и `⌃Space` полностью свободны для macOS.
  - **Чистый визуальный GUI-режим Skydive (без лишнего терминала):** по умолчанию `run_shell` и `AppleScript` скрыты от модели для обычных GUI-задач и подключаются только по явному CLI/git/файловому запросу. Для рисования в Kleki/Excalidraw/Figma/Preview есть нативный многоштриховой инструмент `mouse_path`, работающий прямо живым курсором.
  - **Живое перебивание на лету (Barge-In / Mid-Task Steering):** нажмите микрофон на HUD, удерживайте `⌥Space` (голос) или коротко нажмите `⌥Space` (текст) прямо во время работы агента.
  - **Guide Mode и Screen Annotation Canvas:** рисует поверх любых приложений анимированные стрелки, светящиеся круги, рамки, пошаговые пины (`1`, `2`, `3`) и цветные стеклянные выноски («покажи где…» → рисует без кликов; «сделай сам» → выполняет).
  - **AI Ghost Cursor + Mouse Speed:** фирменный светящийся курсор с настраиваемой скоростью (*Плавный / Быстрый / Мгновенный*), бейджем действия (`Клик`, `Рисую`, `Скролл`) и защитой от ложной паузы при перетаскивании.
- **Турбо-движок под OpenCode Go + `DeepSeek V4.1 Flash Fast` (модель по умолчанию)**
  - **Speed Tiers (`Fastest` / `Balanced` / `Thorough`):** в `Fastest` использует лёгкий `reasoning_effort: "low"` (~24 токена рассуждений, быстрее и умнее отключённого thinking), детерминированный JSON (`sortedKeys`) + 6-ходовые эпохи для 78–98% `cache.implicit` KV-кэша и пакетные действия `act_batch` (до 3 шагов за ход).
  - **Живой `SCStream` Ring-Buffer + `dHash` Frame-Settling:** поток 12 FPS работает только во время задачи (0% CPU в простое), мгновенный захват `<15 мс`, спекулятивный Turn-0 во время речи.
  - **Встроенный Apple Vision OCR (ANE):** автоматически извлекает кликабельные текстовые цели с координатами в приложениях со слабым Accessibility (игры, canvas, PDF, кастомный веб) + инструмент `zoom_region` (2× Retina-кроп с сеткой координат).
  - Поддержка **OpenCode Go** (авто-импорт из OpenCode CLI или API-ключ, все 4 протокола) и **ChatGPT Plus** (OAuth PKCE или `~/.codex/auth.json`) + переключение моделей в 1 клик.
- **Полный набор визуальных инструментов macOS + нативный MCP-клиент**
  - **Навигация и ОС:** `open_app` (с fuzzy-поиском кириллица ↔ латиница), `open_url`, `manage_window` (tile/maximize/minimize/close), `run_shortcut` (Apple Shortcuts), `clipboard` (`read`/`write`/`selected_text`), динамический `run_shell`/`run_applescript` по явному запросу.
  - **MCP (Model Context Protocol):** встроенный нативный Swift-клиент (stdio + HTTP) с автоподхватом серверов из `~/.config/opencode/opencode.json` и `~/Library/Application Support/SkyHog/mcp.json`.
  - **Визуальный GUI:** `ax_click`, `ax_type` (AX + Vision OCR), `act_batch`, `click`, `hover`, `drag`, `mouse_path` (многоштриховое рисование мышью), `scroll`, `type_text`, `hotkey`, `zoom_region`, `annotate`, `switch_display` (мультимониторы).
- **Безопасность, Privacy Shield и мягкий перехват**
  - **Privacy Shield:** приложения из списка (`1Password`, `Passwords`, `Keychain Access`, `Bitwarden`, `KeePassXC` и др.) вырезаются на уровне `SCContentFilter` и Accessibility — секреты физически не попадают на скриншот.
  - **Мягкая пауза и двойной `Esc`:** движение физической мыши ставит мягкую паузу (можно продолжить, внести правку или остановить), а двойной `Esc` мгновенно прерывает задачу, не мешая закрывать обычные меню.
  - `SafetyGate` проверяет как системные команды, так и чувствительные кнопки под точкой клика (`ax_click`, `click`, `act_batch`).
- **Мгновенный голос (Apple Speech + Skydive Live) и Bluetooth-гарнитуры**
  - Нативный on-device `SFSpeechRecognizer` (~100 мс, 0 МБ RAM, без нагрева ноутбука) со словарём установленных macOS-приложений, непрерывный VAD-сегментатор `ContinuousSpeechSegmenter` (0.45 с pre-roll + отсечка щелчков + live Barge-In), поддержка **Nothing Headphone (1)** (`NT LINK` + HFP `AT+BVRA` + HID) с полным освобождением Hi-Fi A2DP при выключении микрофона или закрытии Live-сессии.
  - Многоходовая память диалога на диске (`ConversationContextStore`).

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
1. **OpenCode Go / ChatGPT Plus:** подключите OpenCode CLI (подхватывается автоматически) или войдите в ChatGPT Plus через браузер (OAuth PKCE / импорт `~/.codex/auth.json`).
2. **Разрешения macOS (3/3):** выдайте доступ к **Микрофону**, **Универсальному доступу** и **Записи экрана** (после включения «Записи экрана» нажмите «Перезапуск» в мастере).
3. **Голос (Apple Speech):** встроенное распознавание речи macOS готово мгновенно — без скачивания моделей и нагрева ноутбука.

---

## Управление и команды

| Действие | Как вызвать |
|---|---|
| Включить / закрыть **Skydive Live** (постоянное прослушивание + текст) | Коротко нажать `Option + Space` (`⌥Space`), кнопку ИИ на наушниках или кнопку волны в меню-баре |
| Голосовые команды внутри Live-сессии | Просто говорите задачи подряд без нажатий; во время работы — **«стоп»**, **«пауза»**, **«дальше»**, правка на лету; чтобы выключить микрофон — **«тихо» / «замьють»**; закрыть сессию — **«отбой» / «закройся»** |
| Быстрая голосовая команда (Push-to-Talk) | Удержать `Option + Space` (`⌥Space`, ≥ 220 мс), сказать задачу, отпустить |
| Режим Гид (рисование подсказок без кликов) | Сказать **«покажи где…»** / **«обведи…»** или переключить в панели / меню-баре |
| Переместить HUD по верхнему краю | Потянуть плашку влево или вправо (левый / центр / правый угол) |
| Мягкая пауза | Сдвинуть физическую мышь, сказать **«пауза»** или нажать кнопку **Пауза** на HUD |
| Экстренная остановка (Kill-Switch) | Двойной `Esc` (<0.7 с), сказать **«стоп»** или нажать кнопку **Стоп** на HUD |
| Сбросить контекст диалога | Сказать **«новый диалог»** / **«сбрось контекст»** или нажать **«Новый»** в меню-баре |
| Подтвердить / отменить опасный шаг | `Enter` / `Esc`, кнопки на карточке или голосом **«да» / «нет»** |

---

## Структура проекта

```text
.
├── Package.swift                  # Конфигурация SwiftPM (SkyHogCore, SkyHog, SkyHogSelfTest)
├── Package.resolved               # Зафиксированные версии зависимостей
├── scripts/
│   ├── setup-signing.sh           # Однократное создание локального сертификата подписи
│   ├── build-app.sh               # Сборка Release-бандла dist/SkyHog.app (+ --install)
│   └── generate-icon.swift        # Процедурная генерация AppIcon.icns
└── Sources/
    ├── SkyHogApp/                 # Точка входа приложения (@main)
    ├── SkyHogSelfTest/            # Автономный набор из 35 юнит-тестов (без зависимости от Xcode/XCTest)
    └── SkyHogCore/
        ├── App/                   # AppDelegate, AppState, SettingsStore, Logger, Scene
        ├── Auth/                  # ChatGPT OAuth PKCE + OpenCode CLI / API Key в macOS Keychain
        ├── Providers/             # OpenCodeGoClient (4 протокола) + ChatGPTCodexClient + SSE-парсеры
        ├── MCP/                   # Нативный MCP-клиент (stdio + HTTP, автоподхват opencode.json / mcp.json)
        ├── Input/                 # FnKeyMonitor (⌥Space), AudioCaptureEngine + ContinuousSpeechSegmenter, LocalSTTEngine, HeadsetTriggerMonitor
        ├── MacAutomation/         # ScreenCaptureEngine (SCStream + OCR + линейки), AccessibilityEngine, InputInjector (mouse_path), NativeActions, Permissions
        ├── Agent/                 # AgentOrchestrator, ConversationContextStore, ToolRegistry, SafetyGate
        ├── Models/                # Модели состояния агента, Speed Tiers, ToolPolicy и API
        └── UI/                    # Liquid Glass DesignSystem, ActionOverlayController, HUDView, MenuBarView, SettingsView, OnboardingView
```

---

## Тестирование

Проект включает автономный набор из 35 тестов [`SkyHogSelfTest`](Sources/SkyHogSelfTest/main.swift), не требующий установленного Xcode:

```bash
swift run --build-system native SkyHogSelfTest
```

Проверяются: SSE-парсеры (OpenAI Chat, Responses, Anthropic, Gemini), KV-кэш эпохи и детерминированный JSON, маппинг координат Retina/мультимониторов и image-space, `SafetyGate`, `PrivacyShieldMatcher`, `FrameSettlingPolicy`, `GuideModeIntentDetector`, `ShellIntentDetector`, `mouse_path`, `MCPConfigLoader`, `OptionSpaceStateMachine`, `ContinuousSpeechSegmenter`, триммер тишины + нормализатор, фонетический поиск приложений, парсер Nothing RFCOMM / Bluetooth HFP и многоходовая память `ConversationContextStore`.

---

## Приватность и хранение данных

- **Аудио и распознавание речи:** работает локально через встроенный Apple Speech (on-device). Аудиозаписи никуда не сохраняются. При выключении микрофона или закрытии Live-сессии аудиодвижок полностью освобождается.
- **Скриншоты и Privacy Shield:** отправляются только в рамках вашего авторизованного запроса к выбранному провайдеру (OpenCode Go или ChatGPT Plus). Окна менеджеров паролей (`1Password`, `Passwords`, `Keychain Access`, `Bitwarden`, `KeePassXC`) вырезаются на уровне `SCContentFilter` и Accessibility.
- **Локальные файлы данных:**
  - Токены OAuth / API-ключи: macOS Keychain (`service: com.skyhog.agent`).
  - История и контекст: `~/Library/Application Support/SkyHog/`.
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
