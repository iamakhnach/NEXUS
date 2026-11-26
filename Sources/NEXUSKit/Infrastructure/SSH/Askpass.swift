import Foundation

/// Передача пароля/passphrase в `ssh` без записи на диск и без переменных окружения.
///
/// `ssh` запускает программу из SSH_ASKPASS (сам бинарник NEXUS) с текстом запроса
/// в аргументе. Бинарник читает секрет прямо из Keychain и печатает его в stdout.
/// Вызывается первой строкой в main.swift, до запуска интерфейса.
public enum Askpass {
    public static let serverEnv = "NEXUS_ASKPASS_SERVER"
    public static let serviceEnv = "NEXUS_KEYCHAIN_SERVICE"

    /// Исполняемый файл, который ssh запустит как askpass (сам NEXUS).
    public static var defaultExecutablePath: String? { Bundle.main.executablePath }

    /// Какой секрет запрашивает ssh: passphrase ключа или пароль учётной записи.
    public static func account(forPrompt prompt: String, serverID: UUID) -> String {
        prompt.lowercased().contains("passphrase") ? SecretAccount.passphrase(serverID) : SecretAccount.password(serverID)
    }

    /// Если процесс запущен ssh'ем как askpass — отвечает и завершается.
    public static func handleIfRequested() {
        let env = ProcessInfo.processInfo.environment
        guard let raw = env[serverEnv] else { return }
        guard let id = UUID(uuidString: raw) else { exit(1) }
        let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
        let account = account(forPrompt: prompt, serverID: id)
        let store = KeychainSecretStore(service: env[serviceEnv] ?? KeychainSecretStore.defaultService)
        do {
            guard let secret = try store.get(account: account) else {
                FileHandle.standardError.write(Data("NEXUS askpass: секрет не найден в Keychain\n".utf8))
                exit(1)
            }
            print(secret)
            exit(0)
        } catch {
            // Причина (без секретов) попадает в stderr ssh и затем в сообщение об ошибке.
            FileHandle.standardError.write(Data("NEXUS askpass: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
