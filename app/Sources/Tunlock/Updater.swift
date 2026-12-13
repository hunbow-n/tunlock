import Combine
import Sparkle
import SwiftUI

/// "Check for Updates…": Sparkle replaces Tunlock.app with a release signed by
/// the release key. Only the menu bar app starts it, never `Tunlock --mcp`.
/// Sparkle updates the app only; the background service follows through
/// Settings, see `StatusModel.needsUpdate`.
final class Updater: NSObject, ObservableObject, SPUStandardUserDriverDelegate {
    static let shared = Updater()
    /// A build without docs/tunlock-release.pem has no key, and Sparkle refuses to work without one.
    static let available = !((Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String) ?? "").isEmpty
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: Self.available, updaterDelegate: nil, userDriverDelegate: self)

    /// A found update whose window is still open: the menu shows a line for it.
    @Published private(set) var foundVersion: String?
    /// False while Sparkle is busy with a check or an update.
    @Published private(set) var canCheck = false

    func start() {
        controller.updater.publisher(for: \.canCheckForUpdates).assign(to: &$canCheck)
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }

    var checksAutomatically: Bool {
        get { controller.updater.automaticallyChecksForUpdates }
        set { objectWillChange.send(); controller.updater.automaticallyChecksForUpdates = newValue }
    }

    var installsAutomatically: Bool {
        get { controller.updater.automaticallyDownloadsUpdates }
        set { objectWillChange.send(); controller.updater.automaticallyDownloadsUpdates = newValue }
    }

    // A menu bar app has no Dock icon: Sparkle may show a scheduled update
    // behind other windows, so the menu and a notification say it is there.
    var supportsGentleScheduledUpdateReminders: Bool { true }

    func standardUserDriverWillHandleShowingUpdate(_ handleShowingUpdate: Bool, forUpdate update: SUAppcastItem,
                                                   state: SPUUserUpdateState) {
        foundVersion = update.displayVersionString
        guard !state.userInitiated else { return }
        Notifier.post(L("Tunlock \(update.displayVersionString) is available",
                        "Доступен Tunlock \(update.displayVersionString)"),
                      L("The update window is open; it may be behind other windows.",
                        "Окно обновления открыто, возможно, за другими окнами."))
    }

    func standardUserDriverWillFinishUpdateSession() { foundVersion = nil }
}

/// Settings → General: the version, a manual check and Sparkle's own preferences.
struct UpdatesSection: View {
    @ObservedObject private var updater = Updater.shared

    var body: some View {
        Section {
            HStack {
                Text(L("Version", "Версия") + " "
                     + ((Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? ""))
                Spacer()
                Button(L("Check for Updates…", "Проверить обновления…"), action: updater.checkForUpdates)
                    .disabled(!updater.canCheck)
            }
            Toggle(L("Check for updates automatically", "Проверять обновления автоматически"),
                   isOn: $updater.checksAutomatically)
            Toggle(L("Download and install updates automatically", "Загружать и устанавливать обновления автоматически"),
                   isOn: $updater.installsAutomatically)
                .disabled(!updater.checksAutomatically)
        } header: {
            Text(L("Updates", "Обновления"))
        } footer: {
            FooterText(L("Updates come from Tunlock's GitHub releases and must carry the release signature. Tunlock checks once a day; an update downloaded automatically installs when the app quits. The background service updates separately: after an app update, Settings opens if it needs Save and apply.",
                         "Обновления приходят из релизов Tunlock на GitHub и должны быть подписаны ключом релизов. Tunlock проверяет их раз в день; автоматически загруженное обновление ставится, когда приложение закрывается. Фоновая служба обновляется отдельно: после обновления приложения откроются настройки, если нужно нажать «Сохранить и применить»."))
        }
    }
}
