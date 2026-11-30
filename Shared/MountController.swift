import AFPBridge
import AppKit
import Foundation
import FSKit

@MainActor
public final class MountController {
    public static let shared = MountController()

    enum ConnectionState: Equatable {
        case disconnected, checking, connected, offline
    }

    private struct MountBinding: Equatable {
        let bookmarkURL: String
        let entry: SystemMounts.Entry
    }

    private var mounted: [UUID: MountBinding] = [:]
    private var resolvedHosts: [String: String] = [:]
    private var verifiedConnections: [SystemMounts.Entry: Bool] = [:]
    private var networkGeneration = 0
    private var pendingProbes = Set<SystemMounts.Entry>()
    private let probeQueue = DispatchQueue(label: "de.marcowilka.classic548.AFPHealth", qos: .utility)
    private var busyBookmarks = Set<UUID>()
    private var mountingTargets = Set<String>()
    private var ejecting = Set<SystemMounts.Entry>()
    private var manuallyDisconnected = Set<UUID>()
    public var statusMessage: String = L10n.ready
    public var onChange: (() -> Void)?

    private let extensionBundleID = AppConstants.fsExtensionBundleID

    public func mount(_ bookmark: Bookmark, password: String?) async {
        await mount(bookmark, password: password, automatic: false)
    }

    private func mount(_ bookmark: Bookmark, password: String?, automatic: Bool) async {
        guard busyBookmarks.insert(bookmark.id).inserted else { return }
        defer {
            busyBookmarks.remove(bookmark.id)
            onChange?()
        }
        if !automatic {
            manuallyDisconnected.remove(bookmark.id)
        }
        onChange?()

        DiagnosticsLog.shared.info("Mount requested: \(bookmark.displayName) → \(bookmark.afpURLString)")
        do {
            try await preflightFSKit()
            try Task.checkCancellation()

            // Prefer IPv4 for *.local — IPv6-first mDNS often yields EHOSTUNREACH on Synology.
            let connectHost = await Task.detached { HostResolver.preferredAFPHost(bookmark.host) }.value
            try Task.checkCancellation()
            resolvedHosts[bookmark.host] = connectHost
            if connectHost != bookmark.host {
                DiagnosticsLog.shared.info("Resolved \(bookmark.host) → \(connectHost) (IPv4)")
            }
            var mountBookmark = bookmark
            mountBookmark.host = connectHost
            if bookmark.guestAccess {
                mountBookmark.guestAccess = true
                mountBookmark.username = ""
            }

            let mountTarget = mountBookmark.afpURLString.lowercased()
            guard mountingTargets.insert(mountTarget).inserted else { return }
            defer { mountingTargets.remove(mountTarget) }

            let generation = networkGeneration
            let existing = mountEntry(for: bookmark)
            if let existing {
                guard !ejecting.contains(existing) else { return }
                let reachable: Bool
                if verifiedConnections[existing] == true {
                    reachable = true
                } else if verifiedConnections[existing] == false,
                          automatic || pendingProbes.contains(existing) {
                    reachable = false
                } else if let result = await probe(existing), !Task.isCancelled,
                          generation == networkGeneration {
                    applyProbeResult(result, to: existing)
                    reachable = result
                } else {
                    return
                }

                if reachable, mountEntry(for: bookmark) == existing {
                    clearLastError(bookmark)
                    if !automatic { presentInFinder(existing.url) }
                    return
                }
            }

            guard try await Task.detached(operation: { try DaemonLauncher.shared.ensureRunning() }).value else {
                throw MountError.daemonNotRunning
            }
            try Task.checkCancellation()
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
            try Task.checkCancellation()

            if let current = mountEntry(for: bookmark) {
                guard current == existing, generation == networkGeneration,
                      verifiedConnections[current] == false, ejecting.insert(current).inserted else { return }
                defer { ejecting.remove(current) }
                try await eject(current, allowForceFallback: false)
                reconcileMountedVolumes()
            }
            guard mountEntry(for: bookmark) == nil else { return }
            try Task.checkCancellation()
            removeLeftoverVolumeDirectory(for: mountBookmark)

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
                if ns.domain == NSPOSIXErrorDomain && ns.code == Int(EBUSY),
                   mountEntry(for: bookmark) == nil, !Task.isCancelled {
                    removeLeftoverVolumeDirectory(for: mountBookmark)
                    mountURL = try await mountSingleVolumeAllowingExtensionAuthRetry(resource: resource)
                } else {
                    throw error
                }
            }
            if let entry = SystemMounts.classic548Mounts().first(where: {
                $0.url.standardizedFileURL.path == mountURL.standardizedFileURL.path
            }) {
                mounted[bookmark.id] = MountBinding(bookmarkURL: bookmark.afpURLString, entry: entry)
                verifiedConnections[entry] = !Task.isCancelled && generation == networkGeneration ? true : nil
            }
            clearLastError(bookmark)
            updateConnectionSummary()
            DiagnosticsLog.shared.info("Mounted at \(mountURL.path)")
            if !automatic { presentInFinder(mountURL) }
            onChange?()
        } catch is CancellationError {
            return
        } catch {
            let message = friendlyMessage(for: error)
            DiagnosticsLog.shared.error(error, context: "mount")
            fail(message, bookmark: bookmark, persistError: !isTransientMountError(error))
        }
    }

    /// Auto-connect path: mount() already retries RBS auth races; keep menu calm on failure.
    public func mountForAutoConnect(_ bookmark: Bookmark, password: String?) async {
        guard !Task.isCancelled, !busyBookmarks.contains(bookmark.id),
              !manuallyDisconnected.contains(bookmark.id),
              [.disconnected, .offline].contains(connectionState(for: bookmark)) else { return }
        statusMessage = L10n.connecting(bookmark.displayName)
        onChange?()
        await mount(bookmark, password: password, automatic: true)
        updateConnectionSummary()
        onChange?()
    }

    func reconcileMountedVolumes(notify: Bool = true) {
        let bookmarks = BookmarkStore.shared.load()
        let entries = SystemMounts.classic548Mounts()
        let currentEntries = Set(entries)
        let previousConnections = verifiedConnections
        verifiedConnections = verifiedConnections.filter { currentEntries.contains($0.key) }

        var next: [UUID: MountBinding] = [:]
        for bookmark in bookmarks {
            let entry = mountEntry(for: bookmark, in: entries)
            if let entry {
                next[bookmark.id] = MountBinding(bookmarkURL: bookmark.afpURLString, entry: entry)
            }
        }
        guard mounted != next || verifiedConnections != previousConnections else { return }
        mounted = next
        updateConnectionSummary(bookmarks)
        if notify { onChange?() }
    }

    func invalidateConnectionChecks() {
        networkGeneration += 1
        manuallyDisconnected.removeAll()
        verifiedConnections = verifiedConnections.filter { !$0.value }
        reconcileMountedVolumes(notify: false)
        updateConnectionSummary()
        onChange?()
    }

    func verifyMountedVolumes() async {
        reconcileMountedVolumes()
        let knownEntries = Set(mounted.values.map(\.entry))
        await verify(knownEntries)
        guard !Task.isCancelled else { return }

        let entriesInSystem = SystemMounts.classic548Mounts()
        guard !Set(entriesInSystem).subtracting(knownEntries).isEmpty else { return }
        let hosts = Set(BookmarkStore.shared.load().filter { bookmark in
            mounted[bookmark.id] == nil && HostResolver.looksLikeLocalBonjour(bookmark.host)
        }.map(\.host))
        // Resolve Bonjour aliases only if there is an existing mount we have not identified.
        guard !hosts.isEmpty else { return }
        let resolved = await Task.detached {
            Dictionary(uniqueKeysWithValues: hosts.map { ($0, HostResolver.preferredAFPHost($0)) })
        }.value
        guard !Task.isCancelled else { return }
        resolvedHosts.merge(resolved) { _, new in new }
        reconcileMountedVolumes()
        await verify(Set(mounted.values.map(\.entry)).subtracting(knownEntries))
    }

    private func verify(_ entries: Set<SystemMounts.Entry>) async {
        // Ignore cancelled checks and results for a volume since replaced at the same path.
        let generation = networkGeneration
        for entry in entries.subtracting(ejecting) {
            guard !Task.isCancelled, generation == networkGeneration else { return }
            if let result = await probe(entry), !Task.isCancelled, generation == networkGeneration {
                applyProbeResult(result, to: entry)
            }
        }
    }

    private func probe(_ entry: SystemMounts.Entry) async -> Bool? {
        guard let components = entry.afpComponents else { return nil }
        let deadline = ContinuousClock.now + .seconds(5)
        while pendingProbes.contains(entry) {
            guard ContinuousClock.now < deadline else { return false }
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return nil
            }
        }
        guard !Task.isCancelled else { return nil }
        pendingProbes.insert(entry)
        let (results, result) = AsyncStream.makeStream(of: Bool.self, bufferingPolicy: .bufferingOldest(1))
        probeQueue.async {
            // Keep at most one outstanding IPC call per mount, even after the UI deadline.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
                result.yield(false)
                result.finish()
            }
            let outcome = Result {
                guard DaemonLauncher.shared.isRunning else { throw MountError.daemonNotRunning }
                try AFPClient.probeExistingVolume(components)
            }
            Task { @MainActor in
                self.pendingProbes.remove(entry)
                switch outcome {
                case .success:
                    result.yield(true)
                case .failure(let error):
                    if self.verifiedConnections[entry] != false {
                        DiagnosticsLog.shared.error(error, context: "AFP health check")
                    }
                    result.yield(false)
                }
                result.finish()
            }
        }
        for await online in results { return online }
        return nil
    }

    private func applyProbeResult(_ online: Bool, to entry: SystemMounts.Entry) {
        reconcileMountedVolumes()
        guard !ejecting.contains(entry), mounted.values.contains(where: { $0.entry == entry }),
              verifiedConnections[entry] != online else { return }
        verifiedConnections[entry] = online
        updateConnectionSummary()
        onChange?()
    }

    private func updateConnectionSummary(_ bookmarks: [Bookmark] = BookmarkStore.shared.load()) {
        let connected = Set(mounted.values.map(\.entry).filter { verifiedConnections[$0] == true })
        if connected.count == 1, let name = bookmarks.first(where: { bookmark in
            mounted[bookmark.id].map { connected.contains($0.entry) } ?? false
        })?.displayName {
            statusMessage = L10n.mounted(name)
        } else if !connected.isEmpty {
            statusMessage = L10n.mountedCount(connected.count)
        } else if mounted.values.contains(where: { verifiedConnections[$0.entry] == false }) {
            statusMessage = L10n.offline
        } else if !mounted.isEmpty {
            statusMessage = L10n.checkingConnection
        } else {
            statusMessage = L10n.ready
        }
    }

    func connectionState(for bookmark: Bookmark) -> ConnectionState {
        guard let binding = mounted[bookmark.id], binding.bookmarkURL == bookmark.afpURLString else {
            return .disconnected
        }
        switch verifiedConnections[binding.entry] {
        case true?: return .connected
        case false?: return .offline
        case nil: return .checking
        }
    }

    func isBusy(_ bookmark: Bookmark) -> Bool {
        busyBookmarks.contains(bookmark.id)
    }

    private func mountEntry(for bookmark: Bookmark, in snapshot: [SystemMounts.Entry]? = nil) -> SystemMounts.Entry? {
        let entries = snapshot ?? SystemMounts.classic548Mounts()
        if let binding = mounted[bookmark.id], binding.bookmarkURL == bookmark.afpURLString,
           entries.contains(binding.entry) {
            return binding.entry
        }
        return SystemMounts.matchingMounts(for: bookmark, in: entries, resolvedHost: resolvedHosts[bookmark.host]).first
    }

    public func reveal(_ bookmark: Bookmark) {
        reconcileMountedVolumes()
        guard !isBusy(bookmark), connectionState(for: bookmark) == .connected,
              let url = mounted[bookmark.id]?.entry.url else { return }
        presentInFinder(url)
    }

    public func unmount(_ bookmark: Bookmark) async {
        reconcileMountedVolumes()
        guard connectionState(for: bookmark) == .connected,
              let entry = mounted[bookmark.id]?.entry,
              !busyBookmarks.contains(bookmark.id), ejecting.insert(entry).inserted else { return }
        busyBookmarks.insert(bookmark.id)
        manuallyDisconnected.insert(bookmark.id)
        defer {
            busyBookmarks.remove(bookmark.id)
            ejecting.remove(entry)
            onChange?()
        }
        onChange?()
        do {
            try await eject(entry)
            manuallyDisconnected.insert(bookmark.id)
            reconcileMountedVolumes()
            statusMessage = L10n.ejected(bookmark.displayName)
            DiagnosticsLog.shared.info("Ejected \(entry.mountPath)")
        } catch {
            manuallyDisconnected.remove(bookmark.id)
            reconcileMountedVolumes()
            statusMessage = friendlyMessage(for: error)
            DiagnosticsLog.shared.error(error, context: "unmount")
        }
    }

    /// Best-effort unmount of every classic548 volume (used on Quit).
    /// Runs diskutil off the main thread with a hard timeout so quit cannot hang forever.
    public func unmountAllSync() {
        let urls = Set(
            mounted.values.map(\.entry.mountPath) + SystemMounts.classic548Mounts().map(\.mountPath)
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
            try Task.checkCancellation()
            if delay > 0 {
                DiagnosticsLog.shared.info(
                    "FSKit extension auth retry \(attempt)/\(delaysNs.count - 1) after \(delay / 1_000_000)ms"
                )
                try await Task.sleep(nanoseconds: delay)
                reassertExtensionElection()
                // Nudge FSKit's extension list so pkd/fskit_agent refresh the appex.
                _ = try? await FSClient.shared.installedExtensions
            }
            try Task.checkCancellation()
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
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { return nil }
        return URL(fileURLWithPath: "/Volumes/\(name)", isDirectory: true)
    }

    /// Best-effort `rmdir` of `/Volumes/{volume}` when it exists on disk but is not mounted.
    private func removeLeftoverVolumeDirectory(for bookmark: Bookmark) {
        guard let expected = expectedVolumeURL(for: bookmark) else { return }
        let path = expected.path
        guard !SystemMounts.isMountedPath(path) else { return }
        // rmdir refuses non-empty directories and mount points, even if they changed since the snapshot.
        if path.withCString({ Darwin.rmdir($0) }) == 0 {
            DiagnosticsLog.shared.info("Removed empty leftover volume directory \(path)")
        } else if errno != ENOENT {
            DiagnosticsLog.shared.info("Could not remove leftover \(path): \(String(cString: strerror(errno)))")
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

    private func eject(_ expected: SystemMounts.Entry, allowForceFallback: Bool = true) async throws {
        let url = expected.url
        if !SystemMounts.classic548Mounts().contains(expected) {
            DiagnosticsLog.shared.info("eject \(url.path): already not mounted")
            return
        }

        // Ask Finder to release the folder before unmount.
        NSWorkspace.shared.noteFileSystemChanged(url.path)

        let regular = ["unmount", url.path]
        let attempts = allowForceFallback ? [regular, ["unmount", "force", url.path]] : [regular]

        var lastText = ""
        for args in attempts {
            guard SystemMounts.classic548Mounts().contains(expected) else { return }
            let result = await runDiskutil(args)
            lastText = result.text
            if result.status == 0 || unmountOutputMeansAlreadyGone(result.text) {
                // Wait briefly for the mount table to drop the entry.
                for _ in 0..<20 {
                    if !SystemMounts.classic548Mounts().contains(expected) {
                        return
                    }
                    try? await Task.sleep(nanoseconds: 50_000_000)
                }
                if !SystemMounts.classic548Mounts().contains(expected) {
                    return
                }
                continue
            }
            DiagnosticsLog.shared.info("diskutil \(args.joined(separator: " ")): \(result.text)")
            try? await Task.sleep(nanoseconds: 150_000_000)
        }

        guard SystemMounts.classic548Mounts().contains(expected) else { return }
        guard allowForceFallback else {
            DiagnosticsLog.shared.error("Unmount failed for \(url.path): \(lastText)")
            throw POSIXError(.EBUSY)
        }

        // Last resort: umount(8) — often EPERM for FSKit; still try.
        let umount = await runProcess("/sbin/umount", [url.path])
        if umount.status == 0 || unmountOutputMeansAlreadyGone(umount.text) {
            return
        }

        // Only surface EBUSY when the path is still listed in getmntinfo.
        if !SystemMounts.classic548Mounts().contains(expected) {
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
    nonisolated private static func runProcessSync(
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
