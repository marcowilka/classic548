import AppKit
import Network
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusController: StatusItemController?
    private let bonjour = BonjourBrowser()
    private let networkMonitor = NWPathMonitor()
    private var startupTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var periodicTask: Task<Void, Never>?
    private var canAutoConnect = false

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticsLog.shared.info("ClassicAFP launching")
        statusController = StatusItemController(bonjour: bonjour)
        statusController?.start()
        bonjour.start()

        do {
            try DaemonLauncher.shared.ensureRunning()
            DiagnosticsLog.shared.info("afpsld started")
        } catch {
            DiagnosticsLog.shared.error(error, context: "daemon")
            statusController?.setStatus(L10n.helperMissing)
        }

        // Fresh menu status — never show a previous session's login error.
        MountController.shared.resetStatusForLaunch()
        // Adopt volumes that survived a previous quit (daemon left running).
        MountController.shared.reconcileMountedVolumes()

        registerLoginItemIfNeeded()

        // FSKit/RBS often rejects the first mount right after Quit+relaunch even when
        // the module is listed enabled. Refresh, settle briefly, then auto-connect;
        // mount() also retries auth failures with backoff.
        startupTask = Task { @MainActor in
            _ = await MountController.shared.refreshExtensionStatus()
            try? await Task.sleep(for: .milliseconds(750))
            guard !Task.isCancelled else { return }
            canAutoConnect = true
            refreshConnections(reconnect: true)
        }

        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(self, selector: #selector(systemDidWake), name: NSWorkspace.didWakeNotification, object: nil)
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(self, selector: #selector(mountTableChanged), name: name, object: nil)
        }

        networkMonitor.pathUpdateHandler = { [weak self] _ in
            Task { @MainActor in self?.networkEnvironmentChanged() }
        }
        networkMonitor.start(queue: DispatchQueue(label: "de.marcowilka.classic548.NetworkMonitor"))
        periodicTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard !Task.isCancelled else { return }
                self?.refreshConnections()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        networkMonitor.cancel()
        startupTask?.cancel()
        refreshTask?.cancel()
        periodicTask?.cancel()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        bonjour.stop()
        // Clean unmount then stop helper — matches user expectation that Quit
        // removes the volume (Eject uses the same diskutil unmount path).
        MountController.shared.unmountAllSync()
        DaemonLauncher.shared.stop()
    }

    @objc private func systemDidWake() {
        Task { @MainActor in networkEnvironmentChanged() }
    }

    @objc private func mountTableChanged() {
        Task { @MainActor in
            MountController.shared.reconcileMountedVolumes()
            refreshConnections()
        }
    }

    @MainActor
    private func networkEnvironmentChanged() {
        MountController.shared.invalidateConnectionChecks()
        refreshConnections(reconnect: canAutoConnect, networkChanged: true)
    }

    @MainActor
    private func refreshConnections(reconnect: Bool = false, networkChanged: Bool = false) {
        if refreshTask != nil {
            guard reconnect || networkChanged else { return }
            refreshTask?.cancel()
        }
        refreshTask = Task { @MainActor in
            defer {
                if !Task.isCancelled { refreshTask = nil }
            }
            if networkChanged {
                try? await Task.sleep(for: .milliseconds(600))
                guard !Task.isCancelled else { return }
            }
            if reconnect {
                do {
                    _ = try await Task.detached { try DaemonLauncher.shared.ensureRunning() }.value
                } catch {
                    DiagnosticsLog.shared.error(error, context: "network/daemon")
                }
                guard !Task.isCancelled else { return }
            }

            await MountController.shared.verifyMountedVolumes()
            if reconnect, !Task.isCancelled {
                await autoConnectFavorites()
            }
        }
    }

    private func registerLoginItemIfNeeded() {
        let enabled = UserDefaults.standard.object(forKey: AppConstants.launchAtLoginKey) as? Bool ?? true
        let service = SMAppService.mainApp
        do {
            if enabled {
                try service.register()
            } else if service.status == .enabled {
                try service.unregister()
            }
        } catch {
            // Login item registration can fail before first user approval; ignore.
        }
    }

    @MainActor
    private func autoConnectFavorites() async {
        let bookmarks = BookmarkStore.shared.load().filter(\.autoConnect)
        for bookmark in bookmarks {
            guard !Task.isCancelled else { return }
            let state = MountController.shared.connectionState(for: bookmark)
            guard state == .disconnected || state == .offline else { continue }

            let password: String?
            if bookmark.guestAccess {
                password = nil
            } else {
                password = await Task.detached {
                    let servers = [bookmark.host, HostResolver.preferredAFPHost(bookmark.host)]
                    return KeychainStore.password(
                        account: bookmark.username,
                        servers: servers,
                        port: bookmark.port
                    )
                }.value
            }
            await MountController.shared.mountForAutoConnect(bookmark, password: password)
        }
    }
}
