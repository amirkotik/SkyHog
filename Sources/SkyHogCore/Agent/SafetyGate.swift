import Foundation

/// Evaluates whether an agent tool call requires explicit Human-in-the-Loop confirmation in the HUD.
enum SafetyGate {
    private static let catastrophicShellPatterns: [String] = [
        "rm -rf /", "rm -fr /", "rm -rf ~", "rm -rf $home",
        "mkfs", "dd if=", "diskutil erase",
        "shutdown", "reboot", "halt", ":(){"
    ]

    private static let criticalShellPatterns: [String] = [
        "rm -rf", "rm -fr", "sudo ", "mkfs", "dd if=", "diskutil erase",
        "shutdown", "reboot", "halt", "launchctl unload", "chmod -r 777",
        "git push --force", "git push -f", "git reset --hard",
        ":(){", "killall -9"
    ]

    private static let sensitiveShellPatterns: [String] = [
        "rm ", "mv ", "curl ", "wget ", "brew uninstall", "pip uninstall",
        "osascript", "defaults write", "security ", "ssh ", "scp "
    ]

    private static let sensitiveButtonKeywords: [String] = [
        "удалить", "оплатить", "купить", "подтвердить оплату", "перевести",
        "отправить", "опубликовать", "стереть", "очистить корзину",
        "delete", "remove permanently", "pay", "checkout", "purchase",
        "confirm order", "submit order", "publish", "send message", "empty trash", "erase"
    ]

    private static let sensitiveAppleScriptKeywords: [String] = [
        "send ", "delete ", "empty trash", "quit application \"finder\"",
        "do shell script", "keystroke"
    ]

    static func evaluate(
        call: CodexFunctionCall,
        mode: SafetyMode,
        targetElement: UIElementInfo? = nil
    ) -> ConfirmationRequest? {
        let args = call.decodedArguments()

        switch call.name {
        case "run_shell":
            let command = (args["command"] as? String) ?? ""
            let lower = command.lowercased()

            // In autonomous mode, only guard catastrophic disk/system destruction.
            if mode == .autonomous {
                if catastrophicShellPatterns.contains(where: { lower.contains($0) }) {
                    return ConfirmationRequest(
                        toolName: call.name,
                        title: "Опасная системная команда",
                        detail: command,
                        reason: "Команда может уничтожить диск или перезагрузить Mac.",
                        riskLevel: .high
                    )
                }
                return nil
            }

            if criticalShellPatterns.contains(where: { lower.contains($0) }) {
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Выполнить опасную команду?",
                    detail: command,
                    reason: "Команда может безвозвратно удалить файлы или изменить системные настройки.",
                    riskLevel: .high
                )
            }

            if mode == .strict {
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Выполнить Shell-команду?",
                    detail: command,
                    reason: "Включён строгий контроль терминальных команд.",
                    riskLevel: .medium
                )
            }

            if mode == .smart && sensitiveShellPatterns.contains(where: { lower.contains($0) }) {
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Подтвердить команду терминала?",
                    detail: command,
                    reason: "Команда изменяет файлы или системные параметры.",
                    riskLevel: .medium
                )
            }
            return nil

        case "run_applescript":
            let script = (args["script"] as? String) ?? ""
            let lower = script.lowercased()

            if mode == .strict {
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Выполнить AppleScript?",
                    detail: String(script.prefix(180)),
                    reason: "Включён строгий контроль системных скриптов.",
                    riskLevel: .medium
                )
            }

            if mode == .smart && sensitiveAppleScriptKeywords.contains(where: { lower.contains($0) }) {
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Подтвердить действие AppleScript?",
                    detail: String(script.prefix(180)),
                    reason: "Скрипт может отправить сообщение, удалить данные или выполнить системную команду.",
                    riskLevel: .medium
                )
            }
            return nil

        case "ax_click", "click":
            guard mode != .autonomous, let el = targetElement else { return nil }
            let combined = "\(el.title) \(el.valuePreview)".lowercased()
            if sensitiveButtonKeywords.contains(where: { combined.contains($0) }) {
                let displayTitle = el.title.isEmpty ? el.role : el.title
                return ConfirmationRequest(
                    toolName: call.name,
                    title: "Нажать «\(displayTitle)»?",
                    detail: el.id > 0 ? "\(el.role) #\(el.id)" : "\(el.role)",
                    reason: "Действие выглядит как удаление, оплата, публикация или отправка.",
                    riskLevel: .high
                )
            }
            return nil

        default:
            return nil
        }
    }
}
