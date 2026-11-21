import AFPBridge
import AppKit
import Foundation
import FSKit

@MainActor
public final class MountController {
    public static let shared = MountController()

    public private(set) var mounted: [UUID: URL] = [:]
    public var statusMessage: String = L10n.ready
    public var onChange: (() -> Void)?

    private let extensionBundleID = AppConstants.fsExtensionBundleID

    public func mount(_ bookmark: Bookmark, password: String?) async {
        DiagnosticsLog.shared.info("Mount requested: \(bookmark.displayName) → \(bookmark.afpURLString)")
        do {
            try await preflightFSKit()

            // Prefer IPv4 for *.local — IPv6-first mDNS often yields EHOSTUNREACH on Synology.
            let connectHost = HostResolver.preferredAFPHost(bookmark.host)
            if connectHost != bookmark.host {
                DiagnosticsLog.shared.info("Resolved \(bookmark.host) → \(connectHost) (IPv4)")
            }
            var mountBookmark = bookmark
            mountBookmark.host = connectHost
            if bookmark.guestAccess {
                mountBookmark.guestAccess = true
                mountBookmark.username = ""
            }

            // Adopt / clear BEFORE touching the daemon — restarting afpsld under a
            // live /Volumes mount is what produced EINVAL + EBUSY loops.
            if let existing = SystemMounts.existingMount(for: mountBookmark)
                ?? SystemMounts.existingMount(for: bookmark)
            {
                if SystemMounts.isLiveMount(existing.mountPath) {
                    mounted[bookmark.id] = existing.url
                    clearLastError(bookmark)
                    statusMessage = L10n.mounted(bookmark.displayName)
                    DiagnosticsLog.shared.info(
                        "Adopted existing mount at \(existing.mountPath) (\(existing.from))"
                    )
                    presentInFinder(existing.url)
                    onChange?()
                    return
                }
                DiagnosticsLog.shared.info(
                    "Dead mount at \(existing.mountPath) — force-unmounting before remount"
                )
                try? await eject(url: existing.url, force: true)
            }

            // Empty leftover /Volumes/{name} (not in getmntinfo) forces macOS to use
            // "/Volumes/{name} 1" and later EBUSY remounts against the wrong path.
            removeLeftoverVolumeDirectory(for: mountBookmark)

            guard try DaemonLauncher.shared.ensureRunning() else {
                throw MountError.daemonNotRunning
            }
            DiagnosticsLog.shared.info("afpsld is running")

            if bookmark.guestAccess {
                DiagnosticsLog.shared.info("Guest mount (No User Authent) for \(bookmark.displayName)")
            } else {
                guard let password, !password.isEmpty else {
                    throw MountError.missingPassword
                }

                // Appex reads this under the shared keychain-access-group. Must succeed.
                let keychainServers = [bookmark.host, connectHost]
                try KeychainStore.savePassword(
                    password,
                    account: bookmark.username,
                    servers: keychainServers,
                    port: bookmark.port
                )
                let verifyStatus = KeychainStore.passwordStatus(
                    account: bookmark.username,
                    server: connectHost,
                    port: bookmark.port
                )
                let readable = KeychainStore.password(
                    account: bookmark.username,
                    servers: keychainServers,
                    port: bookmark.port
                )
                DiagnosticsLog.shared.info(
                    "Keychain saved for \(bookmark.username)@\(keychainServers.joined(separator: "|")) group=\(KeychainStore.accessGroup) \(KeychainStore.describeStatus(verifyStatus)) readable=\(readable != nil)"
                )
                guard readable != nil else {
                    throw KeychainStore.KeychainError.unhandled(
                        verifyStatus == errSecSuccess ? errSecItemNotFound : verifyStatus
                    )
                }
            }

            try await preflightNetwork(host: connectHost, port: bookmark.port)

            guard let finalURL = URL(string: mountBookmark.afpURLString) else {
                fail("Invalid AFP URL", bookmark: bookmark)
                return
            }

            let resource = FSGenericURLResource(url: finalURL)
            DiagnosticsLog.shared.info("Calling FSClient.mountSingleVolume for \(extensionBundleID)")
            let mountURL: URL
            do {
                mountURL = try await mountSingleVolumeAllowingExtensionAuthRetry(resource: resource)
            } catch {
                let ns = error as NSError
                if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EBUSY) {
                    await recoverFromEBUSY(mountBookmark: mountBookmark, bookmark: bookmark)
                    mountURL = try await mountSingleVolumeAllowingExtensionAuthRetry(resource: resource)
                } else {
                    throw error
                }
            }
            mounted[bookmark.id] = mountURL
            clearLastError(bookmark)
            statusMessage = L10n.mounted(bookmark.displayName)
            DiagnosticsLog.shared.info("Mounted at \(mountURL.path)")
            presentInFinder(mountURL)
            onChange?()
        } catch {
            let message = friendlyMessage(for: error)
            DiagnosticsLog.shared.error(error, context: "mount")
            fail(message, bookmark: bookmark, persistError: !isTransientMountError(error))
        }
    }

    /// Auto-connect path: mount() already retries RBS auth races; keep menu calm on failure.
    public func mountForAutoConnect(_ bookmark: Bookmark, password: String?) async {
        if isMounted(bookmark) { return }
        statusMessage = L10n.connecting(bookmark.displayName)
        onChange?()
        await mount(bookmark, password: password)
        if !isMounted(bookmark) {
            // Details stay in Diagnostics / latest.log — menu stays calm.
            statusMessage = L10n.ready
            onChange?()
        }
    }

    /// Sync in-memory mount table with live classic548 mounts (survives app relaunch).
    public func reconcileMountedVolumes() {
        let bookmarks = BookmarkStore.shared.load()
        var next: [UUID: URL] = [:]
        for bookmark in bookmarks {
            if let existing = SystemMounts.existingMount(for: bookmark) {
                next[bookmark.id] = existing.url
            } else if let url = mounted[bookmark.id], SystemMounts.isLiveMount(url.path) {
                next[bookmark.id] = url
            }
        }
        // Keep unknown live mounts mapped if we still have the id.
        for (id, url) in mounted where next[id] == nil {
            if SystemMounts.isLiveMount(url.path) {
                next[id] = url
            }
        }
        mounted = next
        if next.isEmpty {
            if statusMessage.hasPrefix("AFP ") || statusMessage.localizedCaseInsensitiveContains("failed") {
                statusMessage = L10n.ready
            }
        } else if next.count == 1,
                  let name = bookmarks.first(where: { next[$0.id] != nil })?.displayName
        {
            statusMessage = L10n.mounted(name)
        } else {
            statusMessage = L10n.mountedCount(next.count)
        }
        onChange?()
    }

    public var hasLiveMounts: Bool {
        !SystemMounts.classic548Mounts().isEmpty
            || mounted.values.contains { SystemMounts.isLiveMount($0.path) }
    }

    public func reveal(_ bookmark: Bookmark) {
        guard let url = mounted[bookmark.id] ?? SystemMounts.existingMount(for: bookmark)?.url else {
            statusMessage = L10n.notMounted
            onChange?()
            return
        }
        presentInFinder(url)
    }

    public func unmount(_ bookmark: Bookmark) async {
        guard let url = mounted[bookmark.id] ?? SystemMounts.existingMount(for: bookmark)?.url else {
            mounted.removeValue(forKey: bookmark.id)
            statusMessage = L10n.notMounted
            onChange?()
            return
        }
        do {
            // FSKit volumes are not diskutil "disks" — `eject` fails with
            // "Failed to find disk". Use unmount, then force if busy.
            try await eject(url: url, force: false)
            mounted.removeValue(forKey: bookmark.id)
            statusMessage = L10n.ejected(bookmark.displayName)
            DiagnosticsLog.shared.info("Ejected \(url.path)")
            onChange?()
        } catch {
            DiagnosticsLog.shared.error(error, context: "unmount")
            // If the path is already gone from getmntinfo, treat as success.
            if !SystemMounts.isLiveMount(url.path) {
                mounted.removeValue(forKey: bookmark.id)
                statusMessage = L10n.ejected(bookmark.displayName)
                onChange?()
                return
            }
            statusMessage = friendlyMessage(for: error)
            onChange?()
        }
    }

    /// Best-effort unmount of every classic548 volume (used on Quit).
    /// Runs diskutil off the main thread with a hard timeout so quit cannot hang forever.
    public func unmountAllSync() {
        let urls = Set(
            mounted.values.map(\.path) + SystemMounts.classic548Mounts().map(\.mountPath)
        ).map { URL(fileURLWithPath: $0) }
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            for url in urls {
                let output = Self.runProcessSync(
                    "/usr/sbin/diskutil",
                    ["unmount", "force", url.path],
                    timeout: 8
                )
                DiagnosticsLog.shared.info(
                    "Quit unmount \(url.path): \(output.status == 0 ? "ok" : output.text)"
                )
            }
            group.leave()
        }
        _ = group.wait(timeout: .now() + 20)
        mounted.removeAll()
        statusMessage = L10n.ready
    }

    public func resetStatusForLaunch() {
        statusMessage = L10n.ready
        onChange?()
    }

    public func isMounted(_ bookmark: Bookmark) -> Bool {
        if let url = mounted[bookmark.id], SystemMounts.isLiveMount(url.path) {
            return true
        }
        return SystemMounts.existingMount(for: bookmark) != nil
    }

    private func mountSingleVolume(resource: FSGenericURLResource) async throws -> URL {
        try await withCheckedThrowingContinuation { continuation in
            FSClient.shared.mountSingleVolume(
                resource: resource,
                bundleID: extensionBundleID,
                options: []
            ) { path, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let path {
                    continuation.resume(returning: path)
                } else {
                    continuation.resume(throwing: POSIXError(.EIO))
                }
            }
        }
    }

    /// After Quit, FSKit/RBS often rejects the first mount(s) with "Client not authorized"
    /// even though the module lists as enabled. A second app launch then works — absorb
    /// that race here with backoff instead of forcing the user to relaunch.
    private func mountSingleVolumeAllowingExtensionAuthRetry(
        resource: FSGenericURLResource
    ) async throws -> URL {
        // delays before attempt index: immediate, then 1s / 2s / 4s / 8s / 12s
        let delaysNs: [UInt64] = [
            0,
            1_000_000_000,
            2_000_000_000,
            4_000_000_000,
            8_000_000_000,
            12_000_000_000,
        ]
        var lastError: Error?
        for (attempt, delay) in delaysNs.enumerated() {
            if delay > 0 {
                DiagnosticsLog.shared.info(
                    "FSKit extension auth retry \(attempt)/\(delaysNs.count - 1) after \(delay / 1_000_000)ms"
                )
                try? await Task.sleep(nanoseconds: delay)
                reassertExtensionElection()
                // Nudge FSKit's extension list so pkd/fskit_agent refresh the appex.
                _ = try? await FSClient.shared.installedExtensions
            }
            do {
                return try await mountSingleVolume(resource: resource)
            } catch {
                if isExtensionAuthorizationError(error) {
                    lastError = error
                    DiagnosticsLog.shared.info(
                        "FSKit extension auth not ready (attempt \(attempt + 1)/\(delaysNs.count))"
                    )
                    continue
                }
                throw error
            }
        }
        throw lastError ?? POSIXError(.EIO)
    }

    /// Best-effort: re-elect the Apps appex so RBS picks up this process after Quit.
    private func reassertExtensionElection() {
        let appex = Bundle.main.bundleURL
            .appendingPathComponent("Contents/Extensions/AFPFS.appex", isDirectory: true)
        let pk = URL(fileURLWithPath: "/usr/bin/pluginkit")
        guard FileManager.default.isExecutableFile(atPath: pk.path) else { return }
        for args in [
            ["-a", appex.path],
            ["-e", "use", "-i", extensionBundleID],
        ] {
            let proc = Process()
            proc.executableURL = pk
            proc.arguments = args
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                proc.waitUntilExit()
            } catch {
                DiagnosticsLog.shared.info("pluginkit \(args.joined(separator: " ")) failed: \(error)")
            }
        }
    }

    private func presentInFinder(_ url: URL) {
        FinderAccess.revealVolume(at: url)
    }

    private func expectedVolumeURL(for bookmark: Bookmark) -> URL? {
        let name = bookmark.volume.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return URL(fileURLWithPath: "/Volumes/\(name)")
    }

    /// Force-unmount every identity-matched live mount (incl. `/Volumes/Name 1`), then
    /// clear an empty leftover `/Volumes/Name` directory that is not in getmntinfo.
    private func recoverFromEBUSY(mountBookmark: Bookmark, bookmark: Bookmark) async {
        var seen = Set<String>()
        var staleURLs: [URL] = []
        for candidate in SystemMounts.matchingMounts(for: mountBookmark)
            + SystemMounts.matchingMounts(for: bookmark)
        {
            let path = URL(fileURLWithPath: candidate.mountPath).standardizedFileURL.path
            guard seen.insert(path).inserted else { continue }
            staleURLs.append(candidate.url)
        }

        if staleURLs.isEmpty {
            DiagnosticsLog.shared.info(
                "EBUSY — no live classic548 mount matched identity; clearing leftover volume dir then retry"
            )
        } else {
            for url in staleURLs {
                DiagnosticsLog.shared.info("EBUSY — force-unmounting matched \(url.path) then retry")
                try? await eject(url: url, force: true)
            }
        }

        removeLeftoverVolumeDirectory(for: mountBookmark)
    }

    /// Best-effort `rmdir` of `/Volumes/{volume}` when it exists on disk but is not mounted.
    private func removeLeftoverVolumeDirectory(for bookmark: Bookmark) {
        guard let expected = expectedVolumeURL(for: bookmark) else { return }
        let path = expected.path
        guard FileManager.default.fileExists(atPath: path) else { return }
        guard !SystemMounts.isMountedPath(path) else { return }

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue else {
            return
        }

        // Refuse non-empty leftovers — only clear the empty ghost that blocks the name.
        if let contents = try? FileManager.default.contentsOfDirectory(atPath: path), !contents.isEmpty {
            DiagnosticsLog.shared.info(
                "Leftover \(path) is not empty (\(contents.count) entries) — leaving in place"
            )
            return
        }

        do {
            try FileManager.default.removeItem(at: expected)
            DiagnosticsLog.shared.info("Removed empty leftover volume directory \(path)")
        } catch {
            DiagnosticsLog.shared.info(
                "Could not remove leftover \(path): \(error.localizedDescription)"
            )
        }
    }

    private func unmountOutputMeansAlreadyGone(_ text: String) -> Bool {
        let lower = text.lowercased()
        return lower.contains("not currently mounted")
            || lower.contains("failed to find")
            || lower.contains("does not appear to be")
            || lower.contains("not mounted")
            || lower.contains("no such file")
    }

    public func openExtensionSettings() {
        _ = FSClient.shared.openFileSystemExtensionsSettings()
    }

    public func refreshExtensionStatus() async -> String {
        do {
            let modules = try await FSClient.shared.installedExtensions
            let match = modules.first { $0.bundleIdentifier == extensionBundleID }
            if let match {
                let state = match.isEnabled ? "enabled" : "disabled"
                let summary = "FSKit module \(match.bundleIdentifier) is \(state)"
                DiagnosticsLog.shared.info(summary)
                return summary
            }
            let summary = "FSKit module \(extensionBundleID) not listed — enable File System Extensions or check fskit.fsmodule entitlement"
            DiagnosticsLog.shared.error(summary)
            return summary
        } catch {
            DiagnosticsLog.shared.error(error, context: "installedExtensions")
            return friendlyMessage(for: error)
        }
    }

    private func preflightFSKit() async throws {
        let modules = try await FSClient.shared.installedExtensions
        DiagnosticsLog.shared.info("Installed FSKit modules: \(modules.map { "\($0.bundleIdentifier)(enabled=\($0.isEnabled))" }.joined(separator: ", "))")
        guard let match = modules.first(where: { $0.bundleIdentifier == extensionBundleID }) else {
            openExtensionSettings()
            throw MountError.extensionMissing
        }
        guard match.isEnabled else {
            let stale = modules
                .filter {
                    $0.bundleIdentifier != extensionBundleID
                        && ($0.bundleIdentifier.contains("classic548")
                            || $0.bundleIdentifier.contains("ClassicAFP"))
                }
                .map { "\($0.bundleIdentifier)(enabled=\($0.isEnabled))" }
            if !stale.isEmpty {
                DiagnosticsLog.shared.info("Stale AFP FSKit modules still listed: \(stale.joined(separator: ", "))")
            }
            DiagnosticsLog.shared.info("Opening File System Extensions — enable \(extensionBundleID)")
            openExtensionSettings()
            throw MountError.extensionDisabled
        }
    }

    private func preflightNetwork(host: String, port: Int) async throws {
        let socketPath = AFPIPC.socketPath
        let socketOK = FileManager.default.fileExists(atPath: socketPath)
        let proxyOK = AFPSLTCPProxy.shared.isRunning
        DiagnosticsLog.shared.info(
            "afpsld socket \(socketPath) exists=\(socketOK) tcpProxy=\(proxyOK) port=\(AFPIPC.tcpProxyPort) uid=\(getuid())"
        )
        guard socketOK else {
            throw MountError.daemonNotRunning
        }
        if !proxyOK {
            try AFPSLTCPProxy.shared.ensureRunning(unixSocketPath: socketPath)
        }
        DiagnosticsLog.shared.info("AFP TCP check \(host):\(port)")
        try await Task.detached(priority: .userInitiated) {
            var hints = addrinfo(
                ai_flags: 0,
                ai_family: AF_UNSPEC,
                ai_socktype: SOCK_STREAM,
                ai_protocol: IPPROTO_TCP,
                ai_addrlen: 0,
                ai_canonname: nil,
                ai_addr: nil,
                ai_next: nil
            )
            var result: UnsafeMutablePointer<addrinfo>?
            let portStr = String(port)
            let gai = portStr.withCString { portC in
                host.withCString { hostC in
                    getaddrinfo(hostC, portC, &hints, &result)
                }
            }
            defer { if let result { freeaddrinfo(result) } }
            guard gai == 0, let first = result, let addr = first.pointee.ai_addr else {
                throw AFPError.posix(EHOSTUNREACH)
            }
            let fd = socket(first.pointee.ai_family, SOCK_STREAM, IPPROTO_TCP)
            guard fd >= 0 else { throw AFPError.posix(errno) }
            defer { close(fd) }
            var tv = timeval(tv_sec: 3, tv_usec: 0)
            _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            let rc = connect(fd, addr, first.pointee.ai_addrlen)
            if rc != 0 {
                throw AFPError.posix(errno == 0 ? EHOSTUNREACH : errno)
            }
        }.value
        DiagnosticsLog.shared.info("AFP TCP OK — appex will authenticate via keychain")
    }

    private func fail(_ message: String, bookmark: Bookmark, persistError: Bool = true) {
        statusMessage = message
        if persistError {
            var updated = bookmark
            updated.lastError = message
            BookmarkStore.shared.upsert(updated)
        }
        onChange?()
    }

    private func clearLastError(_ bookmark: Bookmark) {
        guard bookmark.lastError != nil else { return }
        var updated = bookmark
        updated.lastError = nil
        BookmarkStore.shared.upsert(updated)
    }

    private func isTransientMountError(_ error: Error) -> Bool {
        if isExtensionAuthorizationError(error) { return true }
        if let afp = error as? AFPError, afp.isRetryable { return true }
        let ns = error as NSError
        if ns.domain == NSPOSIXErrorDomain {
            return [EHOSTUNREACH, ENETUNREACH, ETIMEDOUT, ECONNREFUSED, EBUSY, EAGAIN]
                .contains(Int32(ns.code))
        }
        if ns.domain == "AFPBridge.AFPError", let errno = ns.userInfo["AFPErrno"] as? Int {
            return [Int(EHOSTUNREACH), Int(ENETUNREACH), Int(ETIMEDOUT), Int(ECONNREFUSED)].contains(errno)
        }
        return false
    }

    private func isExtensionAuthorizationError(_ error: Error) -> Bool {
        let ns = error as NSError
        let combined = "\(ns.domain) \(ns.localizedDescription) \(ns.userInfo)"
        if combined.localizedCaseInsensitiveContains("Client not authorized")
            || ns.domain == "RBSServiceErrorDomain"
            || (ns.domain == "com.apple.extensionKit.errorDomain"
                && combined.localizedCaseInsensitiveContains("RBSServiceErrorDomain"))
            || combined.localizedCaseInsensitiveContains("same bundle ID already exists with a different path")
        {
            return true
        }
        if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
            let u = "\(underlying.domain) \(underlying.localizedDescription) \(underlying.userInfo)"
            if u.localizedCaseInsensitiveContains("Client not authorized")
                || underlying.domain == "RBSServiceErrorDomain"
                || u.localizedCaseInsensitiveContains("same bundle ID already exists with a different path")
            {
                return true
            }
        }
        return false
    }

    private func friendlyMessage(for error: Error) -> String {
        let ns = error as NSError
        if let mountError = error as? MountError {
            return mountError.errorDescription ?? ns.localizedDescription
        }
        if let keychainError = error as? KeychainStore.KeychainError {
            return keychainError.errorDescription ?? "Keychain save failed"
        }
        if let afp = error as? AFPError {
            if afp.isCredentialsFailure {
                return "AFP credentials unavailable from keychain — remount after saving the password (see /tmp/classic548-extension.log)"
            }
            if afp.isLoginFailure {
                if afp.rawErrno == EHOSTUNREACH || afp.rawErrno == ENETUNREACH {
                    return "AFP server unreachable during login — retry in a moment"
                }
                return "AFP login failed — check username/password (see Diagnostics)"
            }
            if case .passwordTooLong = afp {
                return afp.errorDescription ?? "Password too long"
            }
            if case .attachFailed = afp {
                return "AFP volume attach failed after login (see /tmp/classic548-extension.log)"
            }
            if case .resumeFailed = afp {
                return "AFP resume failed — no live session (see /tmp/classic548-extension.log)"
            }
            return afp.errorDescription ?? ns.localizedDescription
        }
        if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EPERM) {
            return "FSKit mount not permitted — missing com.apple.developer.fskit.mount or extension disabled (see Diagnostics)"
        }
        if ns.domain == "AFPBridge.AFPError" {
            let op = ns.userInfo["AFPOperation"] as? String
            if op == "credentials" || ns.code == 1008 {
                return "AFP credentials unavailable from keychain — remount after saving the password (see /tmp/classic548-extension.log)"
            }
            if op == "login" || ns.code == 1005 {
                return "AFP login failed — check username/password (see /tmp/classic548-extension.log)"
            }
            if op == "attach" {
                return "AFP volume attach failed after login (see /tmp/classic548-extension.log)"
            }
            if let detail = ns.userInfo[NSLocalizedDescriptionKey] as? String, !detail.isEmpty {
                return detail
            }
        }
        if ns.localizedDescription.localizedCaseInsensitiveContains("not permitted") {
            return "FSKit mount not permitted — enable File System Extensions / grant fskit.mount (see Diagnostics)"
        }
        if isExtensionAuthorizationError(error) {
            return "FSKit extension not authorized / path conflict — quit every ClassicAFP (Apps + Xcode), then: pluginkit -r -i \(AppConstants.fsExtensionBundleID); use one build only; re-enable File System Extensions"
        }
        return "\(ns.localizedDescription) [\(ns.domain) \(ns.code)]"
    }

    private func eject(url: URL, force: Bool) async throws {
        // Already gone from the mount table — nothing to do (common after Finder eject
        // or when EBUSY recovery pointed at a leftover /Volumes/{name} directory).
        if !SystemMounts.isLiveMount(url.path) && !SystemMounts.isMountedPath(url.path) {
            DiagnosticsLog.shared.info("eject \(url.path): already not mounted")
            return
        }

        // Ask Finder to release the folder before unmount.
        NSWorkspace.shared.noteFileSystemChanged(url.path)

        let attempts: [[String]] = {
            if force {
                return [
                    ["unmount", "force", url.path],
                    ["unmount", "force", url.path]
                ]
            }
            return [
                ["unmount", url.path],
                ["unmount", "force", url.path]
            ]
        }()

        var lastText = ""
        for args in attempts {
            let result = await runDiskutil(args)
            lastText = result.text
            if result.status == 0 || unmountOutputMeansAlreadyGone(result.text) {
                // Wait briefly for the mount table to drop the entry.
                for _ in 0..<20 {
                    if !SystemMounts.isLiveMount(url.path) && !SystemMounts.isMountedPath(url.path) {
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if !SystemMounts.isLiveMount(url.path) && !SystemMounts.isMountedPath(url.path) {
                    return
                }
                if unmountOutputMeansAlreadyGone(result.text) {
                    return
                }
                continue
            }
            DiagnosticsLog.shared.info("diskutil \(args.joined(separator: " ")): \(result.text)")
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        // Last resort: umount(8) — often EPERM for FSKit; still try.
        let umount = await runProcess(
            "/sbin/umount",
            force ? ["-f", url.path] : [url.path]
        )
        if umount.status == 0 || unmountOutputMeansAlreadyGone(umount.text) {
            return
        }

        // Only surface EBUSY when the path is still listed in getmntinfo.
        if !SystemMounts.isLiveMount(url.path) && !SystemMounts.isMountedPath(url.path) {
            DiagnosticsLog.shared.info(
                "eject \(url.path): tools failed but path not in mount table — treating as success"
            )
            return
        }

        DiagnosticsLog.shared.error("umount failed: \(umount.text.isEmpty ? lastText : umount.text)")
        throw POSIXError(.EBUSY)
    }

    private func runDiskutil(_ arguments: [String]) async -> (status: Int32, text: String) {
        await runProcess("/usr/sbin/diskutil", arguments)
    }

    private func runProcess(
        _ launchPath: String,
        _ arguments: [String],
        timeout: TimeInterval = 15
    ) async -> (status: Int32, text: String) {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(
                    returning: Self.runProcessSync(launchPath, arguments, timeout: timeout)
                )
            }
        }
    }

    /// Pipe-safe process runner: drain stdout/stderr concurrently while waiting, with timeout.
    private static func runProcessSync(
        _ launchPath: String,
        _ arguments: [String],
        timeout: TimeInterval
    ) -> (status: Int32, text: String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: launchPath)
        task.arguments = arguments
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe

        // Read concurrently so a full pipe buffer cannot deadlock waitUntilExit.
        let outputLock = NSLock()
        var output = Data()
        let readGroup = DispatchGroup()
        readGroup.enter()
        DispatchQueue.global(qos: .utility).async {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            outputLock.lock()
            output = data
            outputLock.unlock()
            readGroup.leave()
        }

        do {
            try task.run()
        } catch {
            return (1, error.localizedDescription)
        }

        let deadline = Date().addingTimeInterval(timeout)
        while task.isRunning, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.05)
        }
        var timedOut = false
        if task.isRunning {
            timedOut = true
            task.terminate()
        }
        task.waitUntilExit()
        _ = readGroup.wait(timeout: .now() + 2)

        outputLock.lock()
        let data = output
        outputLock.unlock()
        let text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if timedOut {
            return (Int32(ETIMEDOUT), text.isEmpty ? "process timed out" : text)
        }
        return (task.terminationStatus, text)
    }

    public enum MountError: Error, LocalizedError {
        case extensionMissing
        case extensionDisabled
        case daemonNotRunning
        case missingPassword

        public var errorDescription: String? {
            switch self {
            case .extensionMissing:
                return "AFP FSKit extension not installed/visible — open File System Extensions and check fskit.fsmodule entitlement"
            case .extensionDisabled:
                return "Enable \(AppConstants.fsExtensionBundleID) under File System Extensions (disable any old io.classic548… copy)"
            case .daemonNotRunning:
                return "AFP helper daemon (afpsld) failed to start"
            case .missingPassword:
                return "No password — save one in Preferences or enter it when connecting"
            }
        }
    }
}
