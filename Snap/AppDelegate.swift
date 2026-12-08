import AppKit
import os
import ServiceManagement
import Sparkle

@main
@MainActor
enum SnapMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = AppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, SPUUpdaterDelegate {
    private static let loginItemsLogger = Logger(subsystem: "cl.fplaz.snap", category: "LoginItems")

    private var account: AccountController?
    private var uploads: UploadCoordinator?
    private var history: ScreenshotHistoryController?
    private var historyWindow: ScreenshotHistoryWindow?
    private var uploadPanel: UploadProgressPanel?
    private var statusBar: StatusBarController?
    private var capture: CaptureCoordinator?
    private var tutorial: TutorialWindow?
    private var updater: SPUStandardUpdaterController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        let account = AccountController()
        let drive = DriveClient(token: { [weak account] accountID in
            guard let account else { throw CloudError.signedOut }
            return try await account.accessToken(account: accountID)
        })
        let uploads = UploadCoordinator(drive: drive, accountID: { [weak account] in account?.id }, store: try? UploadStore())
        let history = ScreenshotHistoryController(drive: drive, accountID: { [weak account] in account?.id })
        let historyWindow = ScreenshotHistoryWindow(account: account, uploads: uploads, history: history)
        let uploadPanel = UploadProgressPanel(uploads: uploads, reviewUpload: { [weak historyWindow] in historyWindow?.show() })
        self.uploadPanel = uploadPanel
        uploads.onStarted = { [weak uploadPanel, weak historyWindow] in
            historyWindow?.hide()
            uploadPanel?.show()
        }
        account.onChanged = { [weak account, weak uploads, weak history, weak historyWindow, weak uploadPanel] in
            uploadPanel?.close()
            uploads?.accountChanged(); history?.accountChanged()
            if account?.id != nil, historyWindow?.isVisible == true { history?.refresh() }
        }
        uploads.onUploaded = { [weak history, weak historyWindow] in
            if historyWindow?.isVisible == true { history?.refresh() }
            else { history?.markNeedsRefresh() }
        }
        self.account = account; self.uploads = uploads; self.history = history; self.historyWindow = historyWindow
        let annotationSettings = AnnotationSettings()
        let settingsWindow = SettingsWindow(settings: annotationSettings)
        let coordinator = CaptureCoordinator(uploads: uploads, settings: annotationSettings)
        let tutorial = TutorialWindow()
        self.tutorial = tutorial
        coordinator.onCaptureStarted = { [weak uploadPanel, weak tutorial, weak settingsWindow] in
            tutorial?.hide()
            settingsWindow?.hide()
            uploadPanel?.captureStarted()
        }
        coordinator.onCaptureEnded = { [weak uploadPanel] in uploadPanel?.captureEnded() }
        capture = coordinator
        let updater = SPUStandardUpdaterController(startingUpdater: false, updaterDelegate: self, userDriverDelegate: nil)
        self.updater = updater
        // Unconfigured developer builds keep local capture available without contacting a feed.
        if let feed = Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") as? String,
           let url = URL(string: feed), url.scheme == "https", url.host != nil,
           let key = Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") as? String,
           Data(base64Encoded: key)?.count == 32 {
            updater.startUpdater()
        }
        statusBar = StatusBarController(capture: coordinator, account: account, uploads: uploads,
                                        historyWindow: historyWindow, tutorial: tutorial, settings: settingsWindow, updater: updater)
        NSAppleEventManager.shared().setEventHandler(account, andSelector: #selector(AccountController.handleGetURL(_:reply:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
        account.restore()
        configureLaunchAtLogin()
        tutorial.showOnFirstLaunch()
    }

    private func configureLaunchAtLogin() {
        let defaults = UserDefaults.standard
        let configuredKey = "hasConfiguredLaunchAtLogin"
        guard !defaults.bool(forKey: configuredKey) else { return }

        // Register the installed copy, so macOS records a stable location for the app.
        let appPath = Bundle.main.bundleURL.resolvingSymlinksInPath().pathComponents
        let applications = FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask])
        guard applications.contains(where: { appPath.starts(with: $0.resolvingSymlinksInPath().pathComponents) }) else {
            return
        }

        let service = SMAppService.mainApp
        switch service.status {
        case .notRegistered, .notFound:
            do {
                try service.register()
            } catch {
                let status = service.status
                guard status == .enabled || status == .requiresApproval else {
                    Self.loginItemsLogger.error("Could not register Snap to open at login: \(error.localizedDescription)")
                    return
                }
            }
        case .enabled, .requiresApproval:
            break
        @unknown default:
            return
        }

        // Leave any later changes to the login item in System Settings intact.
        defaults.set(true, forKey: configuredKey)
    }

    func applicationWillTerminate(_ notification: Notification) {
        capture?.cancel()
        uploads?.stop()
    }

    func updater(_ updater: SPUUpdater, shouldPostponeRelaunchForUpdate item: SUAppcastItem,
                 untilInvokingBlock installHandler: @escaping () -> Void) -> Bool {
        guard capture?.isActive == true || uploads?.isWorking == true else { return false }
        // Finish the user's capture or upload before Sparkle quits and replaces Snap.
        Task { @MainActor [weak self] in
            while let self, self.capture?.isActive == true || self.uploads?.isWorking == true {
                try? await Task.sleep(for: .milliseconds(250))
            }
            installHandler()
        }
        return true
    }
}
