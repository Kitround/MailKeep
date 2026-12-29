import Sparkle

/// In-app updates, through Sparkle: feed and public key are in Info.plist, the feed itself
/// is an asset of the latest GitHub release.
@MainActor
final class UpdateService: NSObject, SPUUpdaterDelegate {
    private lazy var controller = SPUStandardUpdaterController(
        startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil
    )
    private weak var appState: AppState?

    var updater: SPUUpdater { controller.updater }

    func start(appState: AppState) {
        // Called from the window's onAppear, so once per window.
        guard self.appState == nil else { return }
        self.appState = appState
        controller.startUpdater()
    }

    func checkForUpdates() { controller.checkForUpdates(nil) }

    /// Relaunching mid-backup cuts the run short, and the messages written since the last
    /// UID flush would be downloaded, and stored, a second time.
    func updater(
        _ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
        untilInvokingBlock installHandler: @escaping () -> Void
    ) -> Bool {
        guard let appState, appState.isRunningBackup else { return false }
        Task {
            while appState.isRunningBackup { try? await Task.sleep(for: .seconds(1)) }
            installHandler()
        }
        return true
    }
}
