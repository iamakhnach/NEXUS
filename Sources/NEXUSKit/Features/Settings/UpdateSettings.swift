import SwiftUI
import AppKit

/// Состояние обновления: общее для проверки при запуске и раздела «О программе».
@MainActor
final class UpdateStore: ObservableObject {
    static let shared = UpdateStore()

    enum State: Equatable {
        case idle, checking, upToDate, noReleases, available(AppRelease), installing, failed(String)
    }

    @Published private(set) var state: State = .idle
    @Published var checksOnLaunch = UserDefaults.standard.object(forKey: "updates.checkOnLaunch") as? Bool ?? true {
        didSet { UserDefaults.standard.set(checksOnLaunch, forKey: "updates.checkOnLaunch") }
    }

    let currentVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String

    func check() async {
        guard let currentVersion, state != .checking, state != .installing else { return }
        state = .checking
        do {
            var request = URLRequest(url: Updater.latestReleaseURL, cachePolicy: .reloadIgnoringLocalCacheData)
            request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 { state = .noReleases; return }
            guard code == 200 else { throw Updater.Failure.badResponse(code) }
            let release = try Updater.parse(data)
            state = Updater.isNewer(release.version, than: currentVersion) ? .available(release) : .upToDate
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    /// Не чаще раза в сутки и только из собранного приложения (не из `swift run`).
    func checkOnLaunch() async {
        let last = UserDefaults.standard.double(forKey: "updates.lastCheck")
        guard checksOnLaunch, Bundle.main.bundleURL.pathExtension == "app",
              Date().timeIntervalSince1970 - last > 86_400 else { return }
        await check()
        switch state {
        case .available(let release):
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "updates.lastCheck")
            confirmAndInstall(release)
        case .upToDate, .noReleases:
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "updates.lastCheck")
        default:
            break
        }
    }

    func confirmAndInstall(_ release: AppRelease) {
        let alert = NSAlert()
        alert.messageText = L10n.t("update.available", release.version)
        alert.informativeText = L10n.t("update.confirm.message")
        alert.addButton(withTitle: L10n.t("update.install"))
        alert.addButton(withTitle: L10n.t("update.later"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { await install(release) }
    }

    private func install(_ release: AppRelease) async {
        guard state != .installing else { return }
        let app = Bundle.main.bundleURL
        state = .installing
        do {
            guard Updater.canReplace(app) else { throw Updater.Failure.notWritable }
            let (archive, archiveResponse) = try await URLSession.shared.data(from: release.archiveURL)
            let (sums, sumsResponse) = try await URLSession.shared.data(from: release.checksumsURL)
            for response in [archiveResponse, sumsResponse] {
                let code = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard code == 200 else { throw Updater.Failure.badResponse(code) }
            }
            guard Updater.matches(archive, named: release.archiveName, checksums: String(decoding: sums, as: UTF8.self)) else {
                throw Updater.Failure.checksum
            }
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nexus-update-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent(release.archiveName)
            try archive.write(to: file)
            let replacement = try await Task.detached { try Updater.unpack(file, into: dir, version: release.version) }.value
            _ = try Updater.startSwap(current: app, replacement: replacement,
                                      pid: ProcessInfo.processInfo.processIdentifier, relaunch: true)
            NSApp.terminate(nil)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }
}

/// Блок обновления в «Настройки → О программе».
struct UpdateSettings: View {
    @EnvironmentObject private var themes: ThemeStore
    @ObservedObject private var store = UpdateStore.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Button(L10n.t("update.check")) { Task { await store.check() } }
                    .disabled(store.currentVersion == nil || store.state == .checking || store.state == .installing)
                if store.state == .checking || store.state == .installing { ProgressView().controlSize(.small) }
                if case .available(let release) = store.state {
                    Button(L10n.t("update.install")) { store.confirmAndInstall(release) }
                    Link(L10n.t("update.page"), destination: release.pageURL)
                }
                if case .failed = store.state { Link(L10n.t("update.page"), destination: Updater.releasesPageURL) }
            }
            if let status { Text(status).font(.callout).foregroundColor(themes.palette.textSecondary) }
            Toggle(L10n.t("update.checkOnLaunch"), isOn: $store.checksOnLaunch).toggleStyle(.checkbox)
        }
        .padding(.top, 8)
    }

    private var status: String? {
        switch store.state {
        case .idle: return store.currentVersion == nil ? L10n.t("update.devBuild") : nil
        case .checking: return L10n.t("update.checking")
        case .upToDate: return L10n.t("update.upToDate")
        case .noReleases: return L10n.t("update.noReleases")
        case .available(let release): return L10n.t("update.available", release.version)
        case .installing: return L10n.t("update.installing")
        case .failed(let message): return message
        }
    }
}
