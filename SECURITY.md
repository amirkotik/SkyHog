# Политика безопасности и приватности (Security Policy)

## Модель безопасности SkyHog

SkyHog имеет расширенные права автоматизации macOS (Accessibility, Screen Recording, Microphone, AppleScript/Shell), поэтому в архитектуру заложены следующие механизмы защиты:

1. **Хранение учётных данных**
   - Токены OAuth ChatGPT и ключи/токены OpenCode Go хранятся в системном **macOS Keychain** (`service: com.skyhog.agent`).
   - В случае отказа Keychain на ad-hoc сборке используются приватные файлы `~/Library/Application Support/SkyHog/session.json` и `opencode_session.json` с правами `0600`.
   - Лог-файл (`~/Library/Logs/SkyHog/skyhog.log`) не записывает access/refresh-токены, API-ключи и значения парольных полей.
2. **Локальная обработка голоса**
   - Захват аудио и распознавание речи через `WhisperKit` (CoreML / Apple Neural Engine) выполняются исключительно локально на устройстве. Аудиофайлы не сохраняются на диск и не передаются по сети.
3. **Защита от утечки паролей**
   - `AccessibilityEngine` не читает содержимое полей типа `AXSecureTextField`.
   - Во время активного macOS Secure Input (ввод системных паролей) HUD предупреждает пользователя.
4. **Контроль действий (`SafetyGate`) и Kill-Switch**
   - Критически опасные shell-команды (например, `rm -rf /`, форматирование дисков, `shutdown`, `reboot`, пайпы `curl | sh`) блокируются на уровне кода даже в автономном режиме.
   - В режимах «Умная защита» и «Строгий контроль» чувствительные действия (оплата, удаление, отправка, `sudo`) требуют явного подтверждения пользователем.
   - Выполнение агента можно мгновенно прервать нажатием `Esc` или движением физической мыши.
5. **Сетевые запросы**
   - Единственные внешние обращения: авторизация OpenAI OAuth (`auth.openai.com`), запросы агента к выбранному провайдеру (`chatgpt.com/backend-api/codex/responses` с `store: false` и/или `opencode.ai/inference/go/...`) и однократная загрузка весов CoreML-модели WhisperKit с Hugging Face (`argmaxinc/whisperkit-coreml`).

## Сообщение об уязвимостях

Если вы обнаружили проблему безопасности:
- **Не публикуйте** эксплойт или чувствительные детали в публичных Issues.
- Используйте вкладку **Security → Advisories → Report a vulnerability** в репозитории GitHub (Private Vulnerability Reporting) либо свяжитесь с владельцем репозитория напрямую.
- Пожалуйста, приложите шаги воспроизведения, версию macOS и ожидаемое поведение.
