# Участие в разработке (Contributing)

Спасибо за интерес к развитию **SkyHog**!

## Требования к окружению

- Mac на Apple Silicon (arm64).
- macOS 26+ SDK (Xcode или Command Line Tools с Swift 6).
- Проект намеренно **не требует полного Xcode**: не добавляйте зависимости от `XCTest`, `SwiftTesting`, `xcrun metal` или макросов, отсутствующих в Command Line Tools (например, вместо `@State` в SwiftUI-вью используются `@Observable` + `@Bindable`).

## Локальная сборка и проверка

Перед отправкой Pull Request убедитесь, что проходят сборка и все тесты:

```bash
# 1. Запуск набора юнит-тестов
swift run --build-system native SkyHogSelfTest

# 2. Сборка Release-бандла
./scripts/build-app.sh
```

## Правила изменений

1. **Никаких секретов и персональных данных:** не коммитьте токены, сертификаты (`.p12`, `.pem`), MAC-адреса реальных устройств, абсолютные пути с именем пользователя (`/Users/...`) и файлы из `dist/` или `.build/`.
2. **Совместимость Liquid Glass:** новые API macOS 26+ (`GlassEffectContainer`, `.glassEffect`, `.buttonStyle(.glass)`) оборачивайте в `#available(macOS 26.0, *)` с аккуратным fallback на macOS 15.
3. **Тесты:** для новой чистой логики (парсеры, матчинг, контекст, фильтры безопасности, аудиообработка) добавляйте проверки в `Sources/SkyHogSelfTest/main.swift`.
4. **Чистые PR:** описывайте мотивацию изменений и прикладывайте вывод `SkyHogSelfTest`.
