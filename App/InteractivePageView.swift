import CryptoKit
import Darwin
import HerdrKit
import os
import SwiftUI
import UIKit
import WebKit

private let interactivePageLog = Logger(subsystem: "herdrup", category: "interactive-page")

/// Async byte loader for an interactive page's entry file and sibling assets.
struct InteractivePageAssetLoader: Sendable {
    let readAsset: @Sendable (_ resolvedPath: String, _ maxBytes: Int) async throws -> Data

    /// Production loader backed by `HerdrClient` via `fs.read_range` (falling back to
    /// `HerdrClient.chatFile` on hosts without `fs_read_range`).
    /// `InteractivePageSchemeHandler` enforces `InteractivePagePolicy` path/type/root rules
    /// before calling this loader.
    static func remote(client: HerdrClient, agent: AgentInfo) -> InteractivePageAssetLoader {
        rangeSource(HerdrClientChatFileSource(client: client, agent: agent))
    }

    /// Loader backed by any `ChatFileRangeSource`, reading bounded chunks via `fs.read_range`
    /// with version checks when advertised, or falling back to `readLegacy` on older hosts.
    static func rangeSource(_ source: any ChatFileRangeSource) -> InteractivePageAssetLoader {
        InteractivePageAssetLoader { resolvedPath, maxBytes in
            do {
                if await source.supportsRangeRead {
                    let stat = try await source.stat(path: resolvedPath)
                    guard stat.size <= UInt64(maxBytes) else {
                        throw InteractivePageError.assetTooLarge(limit: maxBytes)
                    }
                    let expectedBytes = Int(stat.size)
                    var assembled = Data()
                    assembled.reserveCapacity(min(expectedBytes, maxBytes))
                    var offset: UInt64 = 0
                    let chunkSize = ChatFileLimits.defaultChunkBytes

                    while true {
                        try Task.checkCancellation()
                        let remaining = maxBytes - assembled.count
                        if remaining < 0 {
                            throw InteractivePageError.assetTooLarge(limit: maxBytes)
                        }
                        let requestLen = min(chunkSize, max(1, remaining + 1))
                        let chunk = try await source.readRange(
                            path: resolvedPath,
                            offset: offset,
                            length: requestLen,
                            version: stat.version
                        )
                        guard chunk.version == stat.version else {
                            throw InteractivePageError.loadFailed("File changed while loading.")
                        }
                        guard let slice = chunk.data else {
                            throw InteractivePageError.loadFailed("Invalid file chunk encoding.")
                        }
                        if assembled.count + slice.count > maxBytes {
                            throw InteractivePageError.assetTooLarge(limit: maxBytes)
                        }
                        assembled.append(slice)
                        offset += UInt64(slice.count)
                        if chunk.eof || slice.isEmpty || offset >= stat.size {
                            break
                        }
                    }
                    return assembled
                }

                let data = try await source.readLegacy(path: resolvedPath)
                guard data.count <= maxBytes else {
                    throw InteractivePageError.assetTooLarge(limit: maxBytes)
                }
                return data
            } catch let error as InteractivePageError {
                throw error
            } catch let error as ChatFileLoadError {
                switch error {
                case .notFound:
                    throw InteractivePageError.notFound
                case .tooLarge(let limit, _):
                    throw InteractivePageError.assetTooLarge(limit: limit)
                default:
                    throw InteractivePageError.loadFailed(error.errorDescription ?? "Could not read asset.")
                }
            } catch let error as ChatFileError {
                switch error {
                case .notFound:
                    throw InteractivePageError.notFound
                case .symlinkNotAllowed:
                    throw InteractivePageError.symlinkNotAllowed
                case .notRegularFile:
                    throw InteractivePageError.notRegularFile
                case .tooLarge(let limit):
                    throw InteractivePageError.assetTooLarge(limit: limit)
                default:
                    throw InteractivePageError.loadFailed(error.description)
                }
            }
        }
    }

    /// For a page nobody looks at.
    static let closed = InteractivePageAssetLoader { _, _ in throw InteractivePageError.notFound }

    /// Single-file in-memory loader used for preloaded fixtures (e.g. `SidePanelFixture`).
    static func inMemory(entryPath: String, data: Data) -> InteractivePageAssetLoader {
        InteractivePageAssetLoader { resolvedPath, maxBytes in
            guard resolvedPath == entryPath else {
                throw InteractivePageError.notFound
            }
            guard data.count <= maxBytes else {
                throw InteractivePageError.assetTooLarge(limit: maxBytes)
            }
            return data
        }
    }

    /// Local directory loader that walks every path component from `rootURL` with
    /// `O_NOFOLLOW | O_DIRECTORY` and opens the target regular file with `O_NOFOLLOW`,
    /// refusing symlinks, non-regular files, and oversized files at the kernel boundary.
    static func localDirectory(_ rootURL: URL) -> InteractivePageAssetLoader {
        let rootPath = rootURL.standardizedFileURL.path
        return InteractivePageAssetLoader { resolvedPath, maxBytes in
            try readRegularFileSafely(rootPath: rootPath, resolvedPath: resolvedPath, maxBytes: maxBytes)
        }
    }

    #if DEBUG
    /// Unprotected local loader used ONLY by security tests when proving that a traversal
    /// or symlink attack succeeds with path protection switched off (SPEC-step3-4 §9.6).
    static func unsafeLocalDirectoryForTesting(_ rootURL: URL) -> InteractivePageAssetLoader {
        let rootPath = rootURL.standardizedFileURL.path
        return InteractivePageAssetLoader { resolvedPath, _ in
            let targetURL: URL
            if resolvedPath.hasPrefix("/") {
                targetURL = URL(fileURLWithPath: resolvedPath)
            } else {
                targetURL = URL(fileURLWithPath: rootPath).appendingPathComponent(resolvedPath)
            }
            return try Data(contentsOf: targetURL)
        }
    }
    #endif

    private static func readRegularFileSafely(
        rootPath: String,
        resolvedPath: String,
        maxBytes: Int
    ) throws -> Data {
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        guard resolvedPath.hasPrefix(prefix) else {
            throw InteractivePageError.pathTraversal
        }
        let relative = String(resolvedPath.dropFirst(prefix.count))
        let components = relative.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty else {
            throw InteractivePageError.invalidPath
        }

        var dirFD = open(rootPath, O_RDONLY | O_DIRECTORY)
        guard dirFD >= 0 else {
            throw InteractivePageError.invalidRootDirectory
        }
        defer {
            if dirFD >= 0 { close(dirFD) }
        }

        for component in components.dropLast() {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw InteractivePageError.pathTraversal
            }
            let nextFD = openat(dirFD, component, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
            if nextFD < 0 {
                let err = errno
                if err == ELOOP || err == ENOTDIR { throw InteractivePageError.symlinkNotAllowed }
                if err == ENOENT { throw InteractivePageError.notFound }
                throw InteractivePageError.loadFailed("Cannot open directory component.")
            }
            close(dirFD)
            dirFD = nextFD
        }

        guard let fileName = components.last, !fileName.isEmpty, fileName != ".", fileName != ".." else {
            throw InteractivePageError.invalidPath
        }
        let fileFD = openat(dirFD, fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        if fileFD < 0 {
            let err = errno
            if err == ELOOP { throw InteractivePageError.symlinkNotAllowed }
            if err == ENOENT { throw InteractivePageError.notFound }
            throw InteractivePageError.loadFailed("Cannot open asset file.")
        }
        defer { close(fileFD) }

        var st = stat()
        guard fstat(fileFD, &st) == 0 else {
            throw InteractivePageError.loadFailed("Cannot stat asset file.")
        }
        guard (st.st_mode & S_IFMT) == S_IFREG else {
            throw InteractivePageError.notRegularFile
        }
        if st.st_size > Int64(maxBytes) {
            throw InteractivePageError.assetTooLarge(limit: maxBytes)
        }

        var result = Data()
        let chunkSize = 64 * 1024
        var buffer = [UInt8](repeating: 0, count: chunkSize)
        while true {
            let count = read(fileFD, &buffer, chunkSize)
            if count == 0 { break }
            if count < 0 {
                if errno == EINTR { continue }
                throw InteractivePageError.loadFailed("Read error.")
            }
            if result.count + count > maxBytes {
                throw InteractivePageError.assetTooLarge(limit: maxBytes)
            }
            result.append(buffer, count: count)
        }
        return result
    }
}

/// Lifecycle state of an interactive agent page inside `InteractivePageView`.
enum InteractivePageState: Equatable {
    case loading
    case ready
    case unresponsive
    case crashed
    case failedClosed(String)
    case loadError(String)
}

/// Configurable sandbox switches. Production ALWAYS uses `.production` (all protections on).
/// In DEBUG builds, tests toggle individual switches to prove the sink is reachable with protection
/// off and that each defence layer blocks independently (SPEC-step3-4 §8.2 & §8.11).
/// In Release builds all security layers are unconditionally enabled.
struct InteractivePageSandboxConfig: Equatable, Sendable {
    #if DEBUG
    var enableContentRuleList: Bool = true
    var enableSecurityHeaders: Bool = true
    var enableHardeningScript: Bool = true
    var enableNavigationVeto: Bool = true
    var enablePopupBlocking: Bool = true
    var enableAssetPathPolicy: Bool = true
    var useNonPersistentDataStore: Bool = true
    #else
    let enableContentRuleList: Bool = true
    let enableSecurityHeaders: Bool = true
    let enableHardeningScript: Bool = true
    let enableNavigationVeto: Bool = true
    let enablePopupBlocking: Bool = true
    let enableAssetPathPolicy: Bool = true
    let useNonPersistentDataStore: Bool = true
    #endif
    var heartbeatInterval: Duration = .seconds(5)
    var heartbeatTimeout: Duration = .seconds(4)

    static let production = InteractivePageSandboxConfig()

    #if DEBUG
    static let unprotectedForTesting = InteractivePageSandboxConfig(
        enableContentRuleList: false,
        enableSecurityHeaders: false,
        enableHardeningScript: false,
        enableNavigationVeto: false,
        enablePopupBlocking: false,
        enableAssetPathPolicy: false,
        useNonPersistentDataStore: false,
        heartbeatInterval: .seconds(60),
        heartbeatTimeout: .seconds(60)
    )
    #endif
}

/// Serves `herdrup-page://<token>/<relpath>` strictly from the page's pinned root directory.
@MainActor
final class InteractivePageSchemeHandler: NSObject, WKURLSchemeHandler {
    let token: String
    let rootDirectory: String
    let agentWorkingDirectory: String?
    let entryURL: URL?
    var loader: InteractivePageAssetLoader
    /// The page file and every file it asked for as they were served, by path, to see whether they
    /// have changed since. No digest: it could not be read. One the page loads `again` it keeps
    /// current itself.
    private var served: [String: (digest: SHA256.Digest?, maxBytes: Int, again: Bool)] = [:]
    let enableSecurityHeaders: Bool
    let enableAssetPathPolicy: Bool

    static let maxConcurrentTasks = 8

    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var totalBytesLoaded: Int = 0
    private var reservedBytes: Int = 0
    private var taskReservedBytes: [ObjectIdentifier: Int] = [:]
    private(set) var servedPaths: [String] = []
    private(set) var refusedPaths: [String] = []
    private(set) var lastRefusalError: Error?

    init(
        token: String,
        rootDirectory: String,
        loader: InteractivePageAssetLoader,
        agentWorkingDirectory: String? = nil,
        entryURL: URL? = nil,
        enableSecurityHeaders: Bool = true,
        enableAssetPathPolicy: Bool = true
    ) {
        self.token = token
        self.rootDirectory = rootDirectory
        self.agentWorkingDirectory = agentWorkingDirectory
        self.entryURL = entryURL
        self.loader = loader
        self.enableSecurityHeaders = enableSecurityHeaders
        self.enableAssetPathPolicy = enableAssetPathPolicy
    }

    func cancelAll() {
        for task in activeTasks.values {
            task.cancel()
        }
        activeTasks.removeAll()
        taskReservedBytes.removeAll()
        reservedBytes = 0
    }

    private func releaseReservation(for taskID: ObjectIdentifier) {
        if let amount = taskReservedBytes.removeValue(forKey: taskID) {
            reservedBytes = max(0, reservedBytes - amount)
        }
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            finishWithErrorStatus(urlSchemeTask, url: URL(string: "herdrup-page://invalid/")!, statusCode: 400)
            return
        }

        let asset: InteractivePageAssetRequest
        #if DEBUG
        let bypassAssetPolicy = !enableAssetPathPolicy
        #else
        let bypassAssetPolicy = false
        #endif
        if !bypassAssetPolicy {
            do {
                asset = try InteractivePagePolicy.resolveAsset(
                    url: url,
                    expectedToken: token,
                    rootDirectory: rootDirectory,
                    agentWorkingDirectory: agentWorkingDirectory
                )
            } catch {
                lastRefusalError = error
                refusedPaths.append(url.absoluteString)
                interactivePageLog.warning("InteractivePage refused asset: \(String(describing: error), privacy: .public)")
                if isEntryDocumentRequest(url) {
                    urlSchemeTask.didFailWithError(error)
                } else {
                    finishWithErrorStatus(urlSchemeTask, url: url, statusCode: 403)
                }
                return
            }
        } else {
            // Test-only bypass (DEBUG builds only) to prove traversal/dotfile/symlink attacks succeed without the handler policy.
            let rawRel = String((url.path.removingPercentEncoding ?? url.path).dropFirst())
            let resolved = rootDirectory.isEmpty ? rawRel : rootDirectory + "/" + rawRel
            let mime = rawRel.hasSuffix(".html") ? "text/html" : "text/plain"
            asset = InteractivePageAssetRequest(
                relativePath: rawRel,
                resolvedPath: resolved,
                mimeType: mime,
                maxBytes: InteractivePagePolicy.maxBinaryBytes,
                isTextLike: true
            )
        }

        guard activeTasks.count < Self.maxConcurrentTasks else {
            refusedPaths.append(asset.relativePath)
            finishWithErrorStatus(urlSchemeTask, url: url, statusCode: 429)
            return
        }

        let remainingBudget = InteractivePagePolicy.maxTotalPageBytes - totalBytesLoaded - reservedBytes
        guard remainingBudget > 0 else {
            refusedPaths.append(asset.relativePath)
            finishWithErrorStatus(urlSchemeTask, url: url, statusCode: 413)
            return
        }

        let taskID = ObjectIdentifier(urlSchemeTask)
        let reservation = min(asset.maxBytes, remainingBudget)
        reservedBytes += reservation
        taskReservedBytes[taskID] = reservation

        let loader = self.loader
        let token = self.token
        let enableSecurityHeaders = self.enableSecurityHeaders

        let task = Task { @MainActor [weak self] in
            defer {
                self?.activeTasks.removeValue(forKey: taskID)
                self?.releaseReservation(for: taskID)
            }
            do {
                let data = try await loader.readAsset(asset.resolvedPath, reservation)
                guard let self, self.activeTasks[taskID] != nil, !Task.isCancelled else { return }

                self.releaseReservation(for: taskID)
                guard data.count <= reservation else {
                    self.refusedPaths.append(asset.relativePath)
                    self.finishWithErrorStatus(urlSchemeTask, url: url, statusCode: 413)
                    return
                }
                guard self.totalBytesLoaded + data.count <= InteractivePagePolicy.maxTotalPageBytes else {
                    self.refusedPaths.append(asset.relativePath)
                    self.finishWithErrorStatus(urlSchemeTask, url: url, statusCode: 413)
                    return
                }
                self.totalBytesLoaded += data.count
                self.servedPaths.append(asset.relativePath)
                self.remember(asset, url: url, digest: SHA256.hash(data: data))

                let headers: [String: String]
                if enableSecurityHeaders,
                   let secured = WebViewPolicy.interactivePageHeaders(
                       token: token,
                       mimeType: asset.mimeType,
                       contentLength: data.count
                   )
                {
                    headers = secured
                } else {
                    headers = [
                        "Content-Type": asset.mimeType,
                        "Content-Length": String(data.count),
                    ]
                }

                guard let response = HTTPURLResponse(
                    url: url,
                    statusCode: 200,
                    httpVersion: "HTTP/1.1",
                    headerFields: headers
                ) else {
                    urlSchemeTask.didFailWithError(InteractivePageError.loadFailed("Invalid response."))
                    return
                }
                urlSchemeTask.didReceive(response)
                urlSchemeTask.didReceive(data)
                urlSchemeTask.didFinish()
            } catch {
                guard let self, self.activeTasks[taskID] != nil, !Task.isCancelled else { return }
                self.lastRefusalError = error
                self.refusedPaths.append(asset.relativePath)
                self.remember(asset, url: url, digest: nil)
                if self.isEntryDocumentRequest(url) {
                    urlSchemeTask.didFailWithError(error)
                } else {
                    let status = Self.statusCode(for: error)
                    self.finishWithErrorStatus(urlSchemeTask, url: url, statusCode: status)
                }
            }
        }
        activeTasks[taskID] = task
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: WKURLSchemeTask) {
        let taskID = ObjectIdentifier(urlSchemeTask)
        activeTasks.removeValue(forKey: taskID)?.cancel()
        releaseReservation(for: taskID)
    }

    private func remember(_ asset: InteractivePageAssetRequest, url: URL, digest: SHA256.Digest?) {
        let again = served[asset.resolvedPath] != nil && !isEntryDocumentRequest(url)
        served[asset.resolvedPath] = (digest, asset.maxBytes, again)
    }

    /// True when a file the page asked for once reads differently now, or can be read only now. One
    /// that can't be read now says nothing about a change.
    func servedFilesChanged() async -> Bool {
        for (path, file) in served where !file.again {
            guard let data = try? await loader.readAsset(path, file.maxBytes) else { continue }
            if SHA256.hash(data: data) != file.digest { return true }
        }
        return false
    }

    private func isEntryDocumentRequest(_ url: URL) -> Bool {
        guard let entryURL else { return false }
        var a = URLComponents(url: url, resolvingAgainstBaseURL: false)
        a?.fragment = nil
        var b = URLComponents(url: entryURL, resolvingAgainstBaseURL: false)
        b?.fragment = nil
        return a?.string == b?.string
    }

    private func finishWithErrorStatus(_ task: WKURLSchemeTask, url: URL, statusCode: Int) {
        let headers: [String: String] = [
            "Content-Type": "text/plain; charset=utf-8",
            "Content-Length": "0",
            "X-Content-Type-Options": "nosniff",
            "Cache-Control": "no-store",
        ]
        if let response = HTTPURLResponse(
            url: url,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: headers
        ) {
            task.didReceive(response)
            task.didReceive(Data())
            task.didFinish()
        } else {
            task.didFailWithError(InteractivePageError.loadFailed("HTTP \(statusCode)"))
        }
    }

    private static func statusCode(for error: Error) -> Int {
        if let pageError = error as? InteractivePageError {
            switch pageError {
            case .notFound: return 404
            case .assetTooLarge, .pageBudgetExceeded: return 413
            case .symlinkNotAllowed, .hiddenFileNotAllowed, .secretFileNotAllowed,
                 .pathTraversal, .tokenMismatch, .invalidScheme, .unsupportedAssetType:
                return 403
            default:
                return 500
            }
        }
        if let fileError = error as? ChatFileError {
            switch fileError {
            case .notFound: return 404
            case .tooLarge: return 413
            case .permissionDenied, .symlinkNotAllowed, .hiddenFileNotAllowed,
                 .secretFileNotAllowed, .pathTraversalNotAllowed, .blockedSystemPath,
                 .unsupportedFileType:
                return 403
            default:
                return 500
            }
        }
        return 500
    }
}

/// Holds a page's web view and, while the page does not answer, a still picture in its place.
///
/// What a page shows is a remote element to accessibility: it is read from the web process, and when
/// that hangs the reader gives up only after a minute. `accessibilityElementsHidden` on the web
/// view did not stop UI tests from waiting for it. So the web view is hidden, but stays in the
/// window: WebKit suspends a page without one, and it could not finish and answer again.
final class InteractivePageHolder: UIView {
    let web: WKWebView
    private var picture: UIView?

    var isFrozen = false {
        didSet {
            guard isFrozen != oldValue else { return }
            picture?.removeFromSuperview()
            picture = isFrozen ? web.snapshotView(afterScreenUpdates: false) : nil
            if let picture {
                picture.frame = web.frame
                picture.isUserInteractionEnabled = false
                addSubview(picture)
            }
            web.isHidden = isFrozen
            // The picture keeps its size when the holder gets another one.
            clipsToBounds = isFrozen
            accessibilityElements = isFrozen ? [] : nil
        }
    }

    init(_ web: WKWebView) {
        self.web = web
        // A kept page comes back at the size it had: another one in between would move its content.
        super.init(frame: web.frame)
        web.frame = bounds
        web.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(web)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// Isolated `WKWebView` host for interactive agent pages (Step 3, herdrup#1552).
///
/// Security boundaries:
/// - `allowsContentJavaScript = true` inside `WKWebsiteDataStore.nonPersistent()`
/// - Zero `WKScriptMessageHandler`s in the page world
/// - Fail-closed per-token `WKContentRuleList` allowing only `^herdrup-page://<token>/`
/// - `WKURLSchemeHandler` pinned to the page's root directory with CSP + `Permissions-Policy`
///   + `X-DNS-Prefetch-Control: off` + `webrtc 'block'`
/// - Pre-load hardening script removing `RTCPeerConnection` / `webkitRTCPeerConnection`
/// - `WKNavigationDelegate` + `WKUIDelegate` denying external nav, subframes, popups,
///   camera/microphone, and motion/orientation
/// - Crash (`webViewWebContentProcessDidTerminate`) and runaway-JS heartbeat detection
struct InteractivePageWebView: UIViewRepresentable {
    let token: String
    let rootDirectory: String
    let entryURL: URL
    let loader: InteractivePageAssetLoader
    var agentWorkingDirectory: String? = nil
    var sandboxConfig: InteractivePageSandboxConfig = .production
    /// Set where the page may outlive this view (`InteractivePageKeeper`).
    var keepKey: InteractivePageKeeper.Key? = nil
    /// Inline mode inside a chat reply: avoids safe-area scroll insets and lets the outer chat scroll
    /// smoothly over the page when the page fits within its height cap.
    var isInline: Bool = false
    var allowsScrolling: Bool = true
    var onStateChange: ((InteractivePageState) -> Void)? = nil
    var onContentHeightChange: ((InlinePageFit) -> Void)? = nil
    /// The kept page's file is another one now.
    var onOutdated: (() -> Void)? = nil
    var onWebViewCreated: ((WKWebView, Coordinator) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        if let keepKey, let kept = InteractivePageKeeper.shared.take(keepKey) {
            kept.onStateChange = onStateChange
            kept.onContentHeightChange = onContentHeightChange
            kept.schemeHandler.loader = loader
            return kept
        }
        let coordinator = Coordinator(
            token: token,
            rootDirectory: rootDirectory,
            entryURL: entryURL,
            loader: loader,
            agentWorkingDirectory: agentWorkingDirectory,
            sandboxConfig: sandboxConfig,
            onStateChange: onStateChange,
            onContentHeightChange: onContentHeightChange
        )
        coordinator.keepKey = keepKey
        return coordinator
    }

    func makeUIView(context: Context) -> InteractivePageHolder {
        let coordinator = context.coordinator
        if let kept = coordinator.keptWebView {
            coordinator.keptWebView = nil
            onWebViewCreated?(kept, coordinator)
            coordinator.resume(kept, onOutdated: onOutdated)
            return InteractivePageHolder(kept)
        }
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.websiteDataStore = sandboxConfig.useNonPersistentDataStore ? .nonPersistent() : .default()
        config.setURLSchemeHandler(coordinator.schemeHandler, forURLScheme: InteractivePagePolicy.scheme)

        if sandboxConfig.enableHardeningScript {
            let script = WKUserScript(
                source: WebViewPolicy.interactivePageHardeningScript,
                injectionTime: .atDocumentStart,
                forMainFrameOnly: false
            )
            config.userContentController.addUserScript(script)
        }

        let web = PanelWebView(frame: .zero, configuration: config)
        web.navigationDelegate = coordinator
        web.uiDelegate = coordinator
        web.allowsLinkPreview = false
        if isInline {
            web.scrollView.contentInsetAdjustmentBehavior = .never
            web.scrollView.isScrollEnabled = allowsScrolling
            web.scrollView.bounces = false
            web.scrollView.alwaysBounceVertical = false
            web.isOpaque = false
            web.backgroundColor = .clear
        } else {
            web.scrollView.contentInsetAdjustmentBehavior = .always
        }
        #if DEBUG
        SnapshotStress.track(web)
        #endif

        coordinator.webView = web
        onWebViewCreated?(web, coordinator)

        if sandboxConfig.enableContentRuleList {
            guard let store = WKContentRuleListStore.default(),
                  let ruleJSON = WebViewPolicy.interactivePageRuleListJSON(token: token)
            else {
                coordinator.failClosed("This page couldn't be displayed safely, so it wasn't shown.")
                return InteractivePageHolder(web)
            }
            let identifier = coordinator.ruleListIdentifier
            store.compileContentRuleList(
                forIdentifier: identifier,
                encodedContentRuleList: ruleJSON
            ) { [weak web, weak coordinator] list, error in
                Task { @MainActor in
                    guard let web, let coordinator, !coordinator.isTornDown else { return }
                    guard let list else {
                        if let error {
                            interactivePageLog.warning("WKContentRuleList compile failed: \(String(describing: error), privacy: .public)")
                        }
                        coordinator.failClosed("This page couldn't be displayed safely, so it wasn't shown.")
                        return
                    }
                    web.configuration.userContentController.add(list)
                    coordinator.beginLoad(in: web)
                }
            }
        } else {
            coordinator.beginLoad(in: web)
        }

        return InteractivePageHolder(web)
    }

    func updateUIView(_ holder: InteractivePageHolder, context: Context) {
        let web = holder.web
        context.coordinator.onStateChange = onStateChange
        context.coordinator.onContentHeightChange = onContentHeightChange
        (web as? PanelWebView)?.onEscape = context.environment.panelEscape
        if isInline, web.scrollView.isScrollEnabled != allowsScrolling {
            web.scrollView.isScrollEnabled = allowsScrolling
        }
    }

    static func dismantleUIView(_ holder: InteractivePageHolder, coordinator: Coordinator) {
        let web = holder.web
        (web as? PanelWebView)?.onEscape = nil
        if !InteractivePageKeeper.shared.keep(web, coordinator) {
            coordinator.teardown(webView: web)
        }
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        let token: String
        let entryURL: URL
        let sandboxConfig: InteractivePageSandboxConfig
        let schemeHandler: InteractivePageSchemeHandler
        let ruleListIdentifier: String
        var onStateChange: ((InteractivePageState) -> Void)?
        var onContentHeightChange: ((InlinePageFit) -> Void)?

        var keepKey: InteractivePageKeeper.Key?
        /// The page to show again, between `InteractivePageKeeper.take` and `makeUIView`.
        var keptWebView: WKWebView?
        private var isLoaded = false
        var canBeKept: Bool { isLoaded && !isUnresponsive && !isTornDown }

        weak var webView: WKWebView?
        private var didStartInitialLoad = false
        private(set) var isTornDown = false
        private(set) var blockedPopupCount = 0
        private(set) var blockedNavigationURLs: [URL] = []
        private var heartbeatTask: Task<Void, Never>?
        private var heightFollowUpTask: Task<Void, Never>?
        private var heightFit = InlinePageFit()
        private static let heightFollowUpDelay: Duration = .milliseconds(250)
        /// Doubles while the page's height keeps changing, up to the heartbeat's interval.
        private var nextHeightFollowUpDelay = heightFollowUpDelay

        init(
            token: String,
            rootDirectory: String,
            entryURL: URL,
            loader: InteractivePageAssetLoader,
            agentWorkingDirectory: String? = nil,
            sandboxConfig: InteractivePageSandboxConfig,
            onStateChange: ((InteractivePageState) -> Void)?,
            onContentHeightChange: ((InlinePageFit) -> Void)?
        ) {
            self.token = token
            self.entryURL = entryURL
            self.sandboxConfig = sandboxConfig
            self.schemeHandler = InteractivePageSchemeHandler(
                token: token,
                rootDirectory: rootDirectory,
                loader: loader,
                agentWorkingDirectory: agentWorkingDirectory,
                entryURL: entryURL,
                enableSecurityHeaders: sandboxConfig.enableSecurityHeaders,
                enableAssetPathPolicy: sandboxConfig.enableAssetPathPolicy
            )
            self.ruleListIdentifier = "herdr.interactive-page.\(token)"
            self.onStateChange = onStateChange
            self.onContentHeightChange = onContentHeightChange
        }

        func beginLoad(in web: WKWebView) {
            guard !isTornDown else { return }
            onStateChange?(.loading)
            web.load(URLRequest(url: entryURL))
        }

        func failClosed(_ message: String) {
            guard !isTornDown else { return }
            onStateChange?(.failedClosed(message))
        }

        /// The view goes, the page stays as it is and starts no read until `resume`. One already
        /// started ends as usual: the page would wait for its answer for ever.
        func suspend() {
            heartbeatTask?.cancel()
            heartbeatTask = nil
            heightFollowUpTask?.cancel()
            heightFollowUpTask = nil
            schemeHandler.loader = .closed
            onStateChange = nil
            onContentHeightChange = nil
        }

        func resume(_ web: WKWebView, onOutdated: (() -> Void)?) {
            startHeartbeat(on: web)
            Task { @MainActor [weak self] in
                self?.onStateChange?(.ready)
                guard let handler = self?.schemeHandler, await handler.servedFilesChanged(),
                      let self, !self.isTornDown
                else { return }
                onOutdated?()
            }
        }

        func teardown(webView: WKWebView) {
            isTornDown = true
            heartbeatTask?.cancel()
            heartbeatTask = nil
            heightFollowUpTask?.cancel()
            heightFollowUpTask = nil
            schemeHandler.cancelAll()
            webView.stopLoading()
            webView.navigationDelegate = nil
            webView.uiDelegate = nil
            setUnresponsive(false, on: webView)
            webView.removeFromSuperview()
            let identifier = ruleListIdentifier
            if sandboxConfig.enableContentRuleList, let store = WKContentRuleListStore.default() {
                store.removeContentRuleList(forIdentifier: identifier) { _ in }
            }
        }

        // MARK: - WKUIDelegate

        func webView(
            _ webView: WKWebView,
            requestMediaCapturePermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            type: WKMediaCaptureType,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webView(
            _ webView: WKWebView,
            requestDeviceOrientationAndMotionPermissionFor origin: WKSecurityOrigin,
            initiatedByFrame frame: WKFrameInfo,
            decisionHandler: @escaping (WKPermissionDecision) -> Void
        ) {
            decisionHandler(.deny)
        }

        func webView(
            _ webView: WKWebView,
            createWebViewWith configuration: WKWebViewConfiguration,
            for navigationAction: WKNavigationAction,
            windowFeatures: WKWindowFeatures
        ) -> WKWebView? {
            if sandboxConfig.enablePopupBlocking {
                blockedPopupCount += 1
                return nil
            }
            return nil
        }

        // MARK: - WKNavigationDelegate

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping (WKNavigationActionPolicy) -> Void
        ) {
            if !sandboxConfig.enableNavigationVeto {
                decisionHandler(.allow)
                return
            }
            guard let frame = navigationAction.targetFrame else {
                if let url = navigationAction.request.url {
                    blockedNavigationURLs.append(url)
                }
                decisionHandler(.cancel)
                return
            }
            let allowed = InteractivePagePolicy.allowsNavigation(
                url: navigationAction.request.url,
                isMainFrame: frame.isMainFrame,
                expectedToken: token,
                entryURL: entryURL,
                didStartInitialLoad: didStartInitialLoad
            )
            if allowed {
                if frame.isMainFrame && !didStartInitialLoad {
                    didStartInitialLoad = true
                }
                decisionHandler(.allow)
            } else {
                if let url = navigationAction.request.url {
                    blockedNavigationURLs.append(url)
                }
                decisionHandler(.cancel)
            }
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard !isTornDown else { return }
            isLoaded = true
            onStateChange?(.ready)
            measureHeight(in: webView)
            scheduleFollowUpHeightMeasure(on: webView)
            startHeartbeat(on: webView)
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            handleLoadError(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            guard !isTornDown else { return }
            heartbeatTask?.cancel()
            heartbeatTask = nil
            isLoaded = false
            onStateChange?(.crashed)
        }

        private func handleLoadError(_ error: Error) {
            guard !isTornDown else { return }
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled { return }
            if nsError.domain == "WebKitErrorDomain" && nsError.code == 102 { return }
            interactivePageLog.warning("InteractivePage load error: \(String(describing: error), privacy: .public)")
            let msg = ChatFileLoadError.plainMessage(for: error, fallback: "This page couldn't be loaded.")
            onStateChange?(.loadError(msg))
        }

        private func measureHeight(in webView: WKWebView) {
            guard onContentHeightChange != nil else { return }
            webView.evaluateJavaScript(
                InlinePageFit.measureScript,
                in: nil,
                in: .defaultClient
            ) { [weak self, weak webView] result in
                Task { @MainActor in
                    guard let self, let webView, !self.isTornDown,
                          case .success(let value) = result,
                          let numbers = value as? [NSNumber],
                          let sample = InlinePageFit.Sample(
                              reading: numbers.map(\.doubleValue),
                              viewWidth: Double(webView.bounds.width)
                          )
                    else { return }
                    guard self.heightFit.take(sample) else {
                        self.nextHeightFollowUpDelay = Self.heightFollowUpDelay
                        return
                    }
                    self.onContentHeightChange?(self.heightFit)
                    // The page may answer its new frame with another height.
                    self.scheduleFollowUpHeightMeasure(on: webView)
                }
            }
        }

        private func scheduleFollowUpHeightMeasure(on webView: WKWebView) {
            guard onContentHeightChange != nil else { return }
            heightFollowUpTask?.cancel()
            let delay = nextHeightFollowUpDelay
            nextHeightFollowUpDelay = min(delay * 2, sandboxConfig.heartbeatInterval)
            heightFollowUpTask = Task { @MainActor [weak self, weak webView] in
                try? await Task.sleep(for: delay)
                guard let self, let webView, !self.isTornDown, !Task.isCancelled else { return }
                self.measureHeight(in: webView)
            }
        }

        private var isUnresponsive = false
        /// Shorter than the heartbeat's interval: the picture of a page that answers again is in
        /// the way.
        private static let recoveryCheckDelay: Duration = .milliseconds(250)

        private func startHeartbeat(on webView: WKWebView) {
            heartbeatTask?.cancel()
            setUnresponsive(false, on: webView)
            let interval = sandboxConfig.heartbeatInterval
            let timeout = sandboxConfig.heartbeatTimeout
            heartbeatTask = Task { @MainActor [weak self, weak webView] in
                while !Task.isCancelled {
                    let delay = self?.isUnresponsive == true ? min(interval, Self.recoveryCheckDelay) : interval
                    try? await Task.sleep(for: delay)
                    guard let self, let webView, !self.isTornDown, !Task.isCancelled else { return }
                    let alive = await self.probeAlive(webView: webView, timeout: timeout)
                    guard !self.isTornDown, !Task.isCancelled else { return }
                    if !alive {
                        if !self.isUnresponsive {
                            self.setUnresponsive(true, on: webView)
                            self.onStateChange?(.unresponsive)
                        }
                    } else if self.isUnresponsive {
                        self.setUnresponsive(false, on: webView)
                        self.onStateChange?(.ready)
                    } else if self.onContentHeightChange != nil {
                        self.measureHeight(in: webView)
                    }
                }
            }
        }

        /// Accessibility would wait for a page that hangs, and could not reach Stop in the meantime.
        private func setUnresponsive(_ value: Bool, on webView: WKWebView) {
            isUnresponsive = value
            (webView.superview as? InteractivePageHolder)?.isFrozen = value
        }

        private func probeAlive(webView: WKWebView, timeout: Duration) async -> Bool {
            // Do not use `withTaskGroup`: it waits for all child tasks to finish even after
            // `cancelAll()`, so a hung `evaluateJavaScript` callback on an infinite-loop page
            // would block forever and never report `.unresponsive`.
            @MainActor
            final class ProbeGate {
                var resumed = false
                var timerTask: Task<Void, Never>?
                var continuation: CheckedContinuation<Bool, Never>?

                func finish(_ value: Bool) {
                    guard !resumed else { return }
                    resumed = true
                    timerTask?.cancel()
                    timerTask = nil
                    let cont = continuation
                    continuation = nil
                    cont?.resume(returning: value)
                }
            }

            let gate = ProbeGate()
            return await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
                gate.continuation = continuation
                gate.timerTask = Task { @MainActor in
                    try? await Task.sleep(for: timeout)
                    gate.finish(false)
                }
                webView.evaluateJavaScript("1", in: nil, in: .defaultClient) { result in
                    Task { @MainActor in
                        if case .success = result {
                            gate.finish(true)
                        } else {
                            gate.finish(false)
                        }
                    }
                }
            }
        }
    }
}

/// Side-panel viewer for interactive agent pages (Step 3, herdrup#1552).
///
/// Reports its floating controls (`Reload`, `Source`, and `Stop` when unresponsive)
/// through the `controls` binding per `SPEC-step2.md` §3.
struct InteractivePageView: View {
    let file: ChatFile
    @Binding var controls: [ViewerControl]
    var assetLoader: InteractivePageAssetLoader? = nil
    var agentWorkingDirectory: String? = nil
    var sandboxConfig: InteractivePageSandboxConfig = InteractivePageView.defaultSandboxConfig
    var reloadTrigger: Int = 0
    var keepKey: InteractivePageKeeper.Key? = nil
    var onSave: (() -> Void)? = nil

    private static var defaultSandboxConfig: InteractivePageSandboxConfig {
        #if DEBUG
        if UITestConfig.environment["HERDR_ATTACK_FAST_WATCHDOG"] == "1" {
            var fast = InteractivePageSandboxConfig.production
            fast.heartbeatInterval = .milliseconds(300)
            fast.heartbeatTimeout = .milliseconds(400)
            return fast
        }
        #endif
        return .production
    }

    /// The page on screen, so that Reload and Stop end it for good.
    @MainActor private final class Shown { weak var coordinator: InteractivePageWebView.Coordinator? }
    @State private var shown = Shown()
    @Environment(\.commentPage) private var commentPage
    @State private var reloadNonce = UUID()
    @State private var token = InteractivePageToken.generate()
    @State private var state: InteractivePageState = .loading
    @State private var showSource = false
    @State private var sourceText: String? = nil
    @State private var stopped = false

    private var resolvedEntry: (rootDirectory: String, entryName: String, entryURL: URL, asset: InteractivePageAssetRequest)? {
        guard let split = InteractivePagePolicy.splitEntryPath(
            file.path,
            agentWorkingDirectory: agentWorkingDirectory
        ),
              let url = InteractivePagePolicy.pageURL(token: token, relativePath: split.entryName),
              let asset = try? InteractivePagePolicy.resolveAsset(
                  url: url,
                  expectedToken: token,
                  rootDirectory: split.rootDirectory,
                  agentWorkingDirectory: agentWorkingDirectory
              )
        else { return nil }
        return (split.rootDirectory, split.entryName, url, asset)
    }

    var body: some View {
        ZStack(alignment: .top) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.ground)

            if state == .unresponsive && !stopped && !showSource {
                InteractivePageUnresponsiveBanner(onStop: { stop() }, onReload: { reload() })
                    .padding(DesignTokens.Space.screenInset)
            }
        }
        .onAppear { syncControls() }
        .onChange(of: state) { _, _ in syncControls() }
        .onChange(of: showSource) { _, isSource in
            syncControls()
            if isSource && sourceText == nil {
                loadSource()
            }
        }
        .onChange(of: stopped) { _, _ in syncControls() }
        .onChange(of: reloadTrigger) { oldValue, newValue in
            if newValue != oldValue && newValue > 0 {
                reload()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interactive-page-viewer")
    }

    @ViewBuilder
    private var content: some View {
        if showSource {
            sourceView
        } else if stopped {
            statusCard(
                message: "This page was stopped.",
                actionTitle: "Reload",
                action: reload
            )
        } else if case .crashed = state {
            statusCard(
                message: "This page stopped working.",
                actionTitle: "Reload",
                action: reload
            )
        } else if case .failedClosed(let message) = state {
            statusCard(
                message: message,
                actionTitle: onSave != nil ? "Save" : nil,
                action: onSave
            )
        } else if case .loadError(let message) = state {
            statusCard(
                message: message,
                actionTitle: "Reload",
                action: reload
            )
        } else if let entry = resolvedEntry,
                  let assetLoader
        {
            InteractivePageWebView(
                token: token,
                rootDirectory: entry.rootDirectory,
                entryURL: entry.entryURL,
                loader: assetLoader,
                agentWorkingDirectory: agentWorkingDirectory,
                sandboxConfig: sandboxConfig,
                keepKey: keepKey,
                onStateChange: { newState in
                    state = newState
                },
                onOutdated: reload,
                onWebViewCreated: { web, coordinator in
                    shown.coordinator = coordinator
                    commentPage?.webView = web
                }
            )
            .id(reloadNonce)
            .accessibilityIdentifier("interactive-page-webview")
        } else {
            statusCard(
                message: assetLoader == nil
                    ? "This page couldn't be displayed safely, so it wasn't shown."
                    : "This page is in a folder that can't be opened here.",
                actionTitle: onSave != nil ? "Save" : nil,
                action: onSave
            )
        }
    }

    private func statusCard(message: String, actionTitle: String?, action: (() -> Void)?) -> some View {
        VStack(spacing: DesignTokens.Space.stackLarge) {
            Text(message)
                .font(Typography.app(DesignTokens.Text.Empty.size))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)

            if let actionTitle, let action {
                Button(action: action) {
                    Text(actionTitle)
                        .font(Typography.app(DesignTokens.Text.PillName.size, .semibold))
                        .foregroundStyle(Palette.onAccent)
                        .padding(.horizontal, DesignTokens.Space.screenInset)
                        .frame(height: DesignTokens.Size.control)
                        .background(Palette.brand, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("interactive-page-status-action")
            }
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var sourceView: some View {
        ScrollView {
            Text(sourceText ?? "Loading source…")
                .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(DesignTokens.Space.screenInset)
                .textSelection(.enabled)
        }
        .background(Palette.groundMachine)
        .accessibilityIdentifier("interactive-page-source")
    }

    /// Ends the running page for good, also one set aside while the source is shown.
    private func endPage() {
        shown.coordinator?.keepKey = nil
        if let keepKey { InteractivePageKeeper.shared.end(keepKey) }
    }

    private func stop() {
        endPage()
        stopped = true
    }

    private func reload() {
        endPage()
        stopped = false
        showSource = false
        sourceText = nil
        state = .loading
        token = InteractivePageToken.generate()
        reloadNonce = UUID()
    }

    private func loadSource() {
        guard let assetLoader else {
            sourceText = "Source unavailable."
            return
        }
        guard let entry = resolvedEntry else {
            sourceText = "This page couldn't be displayed safely, so it wasn't shown."
            return
        }
        let path = entry.asset.resolvedPath
        let maxBytes = min(entry.asset.maxBytes, InteractivePagePolicy.maxTextBytes)
        Task {
            do {
                let data = try await assetLoader.readAsset(path, maxBytes)
                sourceText = String(decoding: data, as: UTF8.self)
            } catch {
                sourceText = "Could not load source."
            }
        }
    }

    private func syncControls() {
        guard resolvedEntry != nil, assetLoader != nil else {
            controls = []
            return
        }
        if case .failedClosed = state {
            controls = []
            return
        }
        var items: [ViewerControl] = [
            ViewerControl(
                id: "page.reload",
                label: "Reload",
                icon: "arrow.clockwise",
                run: { reload() }
            ),
            ViewerControl(
                id: "page.source",
                label: showSource ? "Page" : "Source",
                icon: "chevron.left.forwardslash.chevron.right",
                run: { showSource.toggle() }
            ),
        ]
        if state == .unresponsive && !stopped {
            items.insert(
                ViewerControl(
                    id: "page.stop",
                    label: "Stop",
                    icon: "stop.fill",
                    run: { stop() }
                ),
                at: 0
            )
        }
        controls = items
    }
}

/// Says that a page hangs, over the page in the side panel and inside a reply.
private struct InteractivePageUnresponsiveBanner: View {
    let onStop: () -> Void
    let onReload: () -> Void

    var body: some View {
        HStack(spacing: DesignTokens.Space.stackLarge) {
            Text("This page is not responding.")
                .font(Typography.app(DesignTokens.Text.PillDetail.size, .medium))
                .foregroundStyle(Palette.text)
                .frame(maxWidth: .infinity, alignment: .leading)

            Button("Stop", action: onStop)
                .buttonStyle(.capsule(.plain, .compact))
                .accessibilityIdentifier("interactive-page-stop")

            Button("Reload", action: onReload)
                .buttonStyle(.capsule(.secondary, .compact))
                .accessibilityIdentifier("interactive-page-reload-banner")
        }
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackLarge)
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interactive-page-unresponsive-banner")
    }
}

/// Inline interactive page runner shown directly under a reply's `ChatFileCard` (`herdrup#1552`).
///
/// Uses the exact same isolated `InteractivePageWebView` sandbox as the side panel (non-persistent
/// store, per-token `WKContentRuleList`, pinned `WKURLSchemeHandler`, hardening script, and
/// heartbeat/crash handling). Never keeps pages in `InteractivePageKeeper`: hiding, leaving the
/// chat, switching agents, or removing the reply tears the web view down immediately.
struct InteractivePageInlineCard: View {
    let file: ChatFile
    let assetLoader: InteractivePageAssetLoader
    var agentWorkingDirectory: String? = nil
    var chatHeight: CGFloat = 0
    var sandboxConfig: InteractivePageSandboxConfig = .production
    var onHeightChange: (() -> Void)? = nil

    @State private var token = InteractivePageToken.generate()
    @State private var state: InteractivePageState = .loading
    @State private var fit = InlinePageFit()
    @State private var stopped = false
    @State private var reloadNonce = UUID()

    private var sizing: InlinePageLayout.Sizing {
        InlinePageLayout.sizing(for: fit, chatHeight: Double(chatHeight))
    }

    private var resolvedEntry: (rootDirectory: String, entryName: String, entryURL: URL, asset: InteractivePageAssetRequest)? {
        guard let split = InteractivePagePolicy.splitEntryPath(
            file.path,
            agentWorkingDirectory: agentWorkingDirectory
        ),
              let url = InteractivePagePolicy.pageURL(token: token, relativePath: split.entryName),
              let asset = try? InteractivePagePolicy.resolveAsset(
                  url: url,
                  expectedToken: token,
                  rootDirectory: split.rootDirectory,
                  agentWorkingDirectory: agentWorkingDirectory
              )
        else { return nil }
        return (split.rootDirectory, split.entryName, url, asset)
    }

    var body: some View {
        let layout = sizing
        ZStack(alignment: .top) {
            if stopped {
                inlineNotice(message: "This page was stopped.", canReload: true)
            } else if case .crashed = state {
                inlineNotice(message: "This page stopped working.", canReload: true)
            } else if case .failedClosed(let message) = state {
                inlineNotice(message: message, canReload: false)
            } else if case .loadError(let message) = state {
                inlineNotice(message: message, canReload: true)
            } else if let entry = resolvedEntry {
                ZStack {
                    InteractivePageWebView(
                        token: token,
                        rootDirectory: entry.rootDirectory,
                        entryURL: entry.entryURL,
                        loader: assetLoader,
                        agentWorkingDirectory: agentWorkingDirectory,
                        sandboxConfig: sandboxConfig,
                        keepKey: nil,
                        isInline: true,
                        allowsScrolling: layout.scrollsInternally,
                        onStateChange: { state = $0 },
                        onContentHeightChange: { next in
                            let height = InlinePageLayout.sizing(for: next, chatHeight: Double(chatHeight)).height
                            if InlinePageLayout.heightChangedSignificantly(from: sizing.height, to: height) {
                                onHeightChange?()
                            }
                            fit = next
                        }
                    )
                    .id(reloadNonce)
                    .frame(height: CGFloat(layout.height))
                    .accessibilityIdentifier("interactive-page-inline-webview")

                    if state == .loading {
                        ProgressView()
                            .tint(Palette.brand)
                            .allowsHitTesting(false)
                    }
                }
            } else {
                inlineNotice(
                    message: "This page is in a folder that can't be opened here.",
                    canReload: false
                )
            }

            if state == .unresponsive && !stopped {
                InteractivePageUnresponsiveBanner(onStop: { stopped = true }, onReload: { reload() })
                    .padding(DesignTokens.Space.stackLarge)
            }
        }
        .background(Palette.surface, in: RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous)
                .strokeBorder(Palette.hairline, lineWidth: DesignTokens.Size.hairline)
        )
        .clipShape(RoundedRectangle(cornerRadius: DesignTokens.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("interactive-page-inline-card")
    }

    private func reload() {
        stopped = false
        state = .loading
        fit = InlinePageFit()
        token = InteractivePageToken.generate()
        reloadNonce = UUID()
    }

    private func inlineNotice(message: String, canReload: Bool) -> some View {
        VStack(spacing: DesignTokens.Space.stackMedium) {
            Text(message)
                .font(Typography.app(DesignTokens.Text.PillDetail.size))
                .foregroundStyle(Palette.textDim)
                .multilineTextAlignment(.center)
            if canReload {
                Button("Reload") {
                    reload()
                }
                .buttonStyle(.capsule(.filled, .compact))
                .accessibilityIdentifier("interactive-page-status-action")
            }
        }
        .padding(DesignTokens.Space.screenInset)
        .frame(maxWidth: .infinity, minHeight: CGFloat(InlinePageLayout.leastMaxHeight))
    }
}
