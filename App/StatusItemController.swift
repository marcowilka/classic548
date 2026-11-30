import AppKit

@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    private struct FavoriteItems {
        let status: NSMenuItem
        let connect: NSMenuItem
        let reveal: NSMenuItem
        let eject: NSMenuItem
    }

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private var isMenuOpen = false
    private var summaryItem: NSMenuItem?
    private var favoriteItems: [UUID: FavoriteItems] = [:]
    private let bonjour: BonjourBrowser
    private var preferencesWindow: PreferencesWindowController?
    private var diagnosticsWindow: DiagnosticsWindowController?

    init(bonjour: BonjourBrowser) {
        self.bonjour = bonjour
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()
        menu.delegate = self
        statusItem.menu = menu
        if let button = statusItem.button {
            button.image = NSImage(systemSymbolName: "externaldrive.connected.to.line.below", accessibilityDescription: "ClassicAFP")
            button.image?.isTemplate = true
        }
        MountController.shared.onChange = { [weak self] in
            self?.rebuildMenu()
        }
        bonjour.onUpdate = { [weak self] _ in
            Task { @MainActor in self?.rebuildMenu() }
        }
        NotificationCenter.default.addObserver(
            forName: .init("ClassicAFPBookmarksChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                MountController.shared.reconcileMountedVolumes(notify: false)
                self?.rebuildMenu()
            }
        }
    }

    func start() {
        rebuildMenu()
    }

    func setStatus(_ text: String) {
        MountController.shared.statusMessage = text
        rebuildMenu()
    }

    func rebuildMenu() {
        let bookmarks = BookmarkStore.shared.load()
        if isMenuOpen {
            updateConnectionItems(for: bookmarks)
            return
        }
        menu.removeAllItems()
        favoriteItems.removeAll()
        let status = NSMenuItem(title: MountController.shared.statusMessage, action: nil, keyEquivalent: "")
        summaryItem = status
        status.isEnabled = false
        menu.addItem(status)
        menu.addItem(.separator())

        if bookmarks.isEmpty {
            let empty = NSMenuItem(title: L10n.noFavorites, action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
        } else {
            for bookmark in bookmarks {
                let idString = bookmark.id.uuidString

                let favorite = NSMenuItem(title: bookmark.displayName, action: nil, keyEquivalent: "")
                let submenu = NSMenu()
                submenu.autoenablesItems = false
                let status = NSMenuItem(title: "", action: nil, keyEquivalent: "")
                status.isEnabled = false
                submenu.addItem(status)

                let connect = NSMenuItem(
                    title: L10n.connect,
                    action: #selector(connectBookmark(_:)),
                    keyEquivalent: ""
                )
                connect.target = self
                connect.representedObject = idString
                submenu.addItem(connect)

                let reveal = NSMenuItem(
                    title: L10n.openInFinder,
                    action: #selector(revealBookmark(_:)),
                    keyEquivalent: ""
                )
                reveal.target = self
                reveal.representedObject = idString
                submenu.addItem(reveal)

                let eject = NSMenuItem(
                    title: L10n.eject,
                    action: #selector(disconnectBookmark(_:)),
                    keyEquivalent: ""
                )
                eject.target = self
                eject.representedObject = idString
                submenu.addItem(eject)
                favoriteItems[bookmark.id] = FavoriteItems(status: status, connect: connect, reveal: reveal, eject: eject)

                favorite.submenu = submenu
                menu.addItem(favorite)
            }
        }

        menu.addItem(.separator())

        if !bonjour.services.isEmpty {
            let discovered = NSMenuItem(title: L10n.discoveredServers, action: nil, keyEquivalent: "")
            discovered.isEnabled = false
            menu.addItem(discovered)
            for service in bonjour.services {
                let item = NSMenuItem(title: "\(service.name) (\(service.host))", action: #selector(addDiscovered(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = "\(service.host)|\(service.port)|\(service.name)"
                menu.addItem(item)
            }
            menu.addItem(.separator())
        }

        // LSUIElement agent: status-menu key equivalents never fire (no app focus).
        let prefs = NSMenuItem(title: L10n.favoritesSettings, action: #selector(showPreferences), keyEquivalent: "")
        prefs.target = self
        menu.addItem(prefs)

        let diag = NSMenuItem(title: L10n.diagnostics, action: #selector(showDiagnostics), keyEquivalent: "")
        diag.target = self
        menu.addItem(diag)

        let ext = NSMenuItem(title: L10n.openFSExtensions, action: #selector(openExtensions), keyEquivalent: "")
        ext.target = self
        menu.addItem(ext)

        menu.addItem(.separator())
        let quit = NSMenuItem(title: L10n.quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.addItem(quit)

        updateConnectionItems(for: bookmarks)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        MountController.shared.reconcileMountedVolumes(notify: false)
        rebuildMenu()
    }

    func menuWillOpen(_ menu: NSMenu) {
        isMenuOpen = true
    }

    func menuDidClose(_ menu: NSMenu) {
        isMenuOpen = false
    }

    private func updateConnectionItems(for bookmarks: [Bookmark]) {
        let controller = MountController.shared
        summaryItem?.title = controller.statusMessage
        for bookmark in bookmarks {
            guard let items = favoriteItems[bookmark.id] else { continue }
            let state = controller.connectionState(for: bookmark)
            let busy = controller.isBusy(bookmark)
            items.status.isHidden = state != .offline && state != .checking
            items.status.title = state == .offline ? L10n.offline : L10n.checkingConnection
            items.connect.isEnabled = !busy && (state == .disconnected || state == .offline)
            items.reveal.isHidden = state != .connected
            items.reveal.isEnabled = !busy
            items.eject.isHidden = state != .connected
            items.eject.isEnabled = !busy
        }
    }

    private func bookmark(for sender: NSMenuItem) -> Bookmark? {
        guard let idString = sender.representedObject as? String,
              let id = UUID(uuidString: idString) else { return nil }
        return BookmarkStore.shared.load().first(where: { $0.id == id })
    }

    @objc private func connectBookmark(_ sender: NSMenuItem) {
        guard let bookmark = bookmark(for: sender) else { return }

        Task {
            let controller = MountController.shared
            controller.reconcileMountedVolumes()
            let state = controller.connectionState(for: bookmark)
            guard !controller.isBusy(bookmark), state == .disconnected || state == .offline else { return }
            if bookmark.guestAccess {
                await controller.mount(bookmark, password: nil)
            } else {
                let password = await Task.detached {
                    let servers = [bookmark.host, HostResolver.preferredAFPHost(bookmark.host)]
                    return KeychainStore.password(account: bookmark.username, servers: servers, port: bookmark.port)
                }.value
                if password == nil, !bookmark.username.isEmpty {
                    promptPassword(for: bookmark)
                } else {
                    await controller.mount(bookmark, password: password)
                }
            }
        }
    }

    @objc private func disconnectBookmark(_ sender: NSMenuItem) {
        guard let bookmark = bookmark(for: sender) else { return }
        Task { await MountController.shared.unmount(bookmark) }
    }

    @objc private func revealBookmark(_ sender: NSMenuItem) {
        guard let bookmark = bookmark(for: sender) else { return }
        MountController.shared.reveal(bookmark)
    }

    @objc private func addDiscovered(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String else { return }
        let parts = raw.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 3 else { return }
        let host = parts[0]
        let port = Int(parts[1]) ?? 548
        let name = parts[2]
        let bookmark = Bookmark(displayName: name, host: host, port: port, volume: "", username: "")
        presentPreferences(prefill: bookmark)
    }

    @objc private func showPreferences() {
        presentPreferences(prefill: nil)
    }

    private func presentPreferences(prefill: Bookmark?) {
        if preferencesWindow == nil {
            preferencesWindow = PreferencesWindowController()
        }
        preferencesWindow?.showWindow(prefill: prefill)
    }

    @objc private func openExtensions() {
        MountController.shared.openExtensionSettings()
    }

    @objc private func showDiagnostics() {
        if diagnosticsWindow == nil {
            diagnosticsWindow = DiagnosticsWindowController()
        }
        if let diagnosticsWindow {
            AppWindowPresentation.present(diagnosticsWindow)
        }
        Task {
            _ = await MountController.shared.refreshExtensionStatus()
        }
    }

    private func promptPassword(for bookmark: Bookmark) {
        let alert = NSAlert()
        alert.messageText = L10n.passwordTitle(bookmark.displayName)
        alert.informativeText = L10n.passwordBody(bookmark.username)
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.connect)
        alert.addButton(withTitle: L10n.cancel)
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        let password = field.stringValue
        let servers = [bookmark.host, HostResolver.preferredAFPHost(bookmark.host)]
        try? KeychainStore.savePassword(
            password,
            account: bookmark.username,
            servers: servers,
            port: bookmark.port
        )
        Task {
            await MountController.shared.mount(bookmark, password: password)
            rebuildMenu()
        }
    }
}
