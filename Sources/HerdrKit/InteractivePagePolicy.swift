import Foundation
#if canImport(Darwin)
import CoreFoundation
#endif

/// 128-bit random lowercase hexadecimal token identifying one isolated interactive page
/// instance (`herdrup-page://<token>/...`).
public enum InteractivePageToken {
    public static let byteLength = 16
    public static let hexLength = 32

    public static func generate() -> String {
        var rng = SystemRandomNumberGenerator()
        var hex = ""
        hex.reserveCapacity(hexLength)
        for _ in 0..<2 {
            let word = rng.next()
            let formatted = String(word, radix: 16, uppercase: false)
            if formatted.count < 16 {
                hex.append(String(repeating: "0", count: 16 - formatted.count))
            }
            hex.append(formatted)
        }
        return hex
    }

    public static func isValid(_ token: String) -> Bool {
        guard token.utf8.count == hexLength else { return false }
        for byte in token.utf8 {
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isLowerHex = byte >= 0x61 && byte <= 0x66
            if !isDigit && !isLowerHex { return false }
        }
        return true
    }
}

/// Errors returned by `InteractivePagePolicy` and the interactive page scheme handler.
public enum InteractivePageError: Error, LocalizedError, Equatable, Sendable {
    case invalidToken
    case invalidScheme
    case tokenMismatch
    case invalidRootDirectory
    case invalidPath
    case pathTraversal
    case hiddenFileNotAllowed
    case secretFileNotAllowed
    case unsupportedAssetType
    case assetTooLarge(limit: Int)
    case pageBudgetExceeded(limit: Int)
    case notFound
    case symlinkNotAllowed
    case notRegularFile
    case loadFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidToken:
            return "Invalid page token."
        case .invalidScheme:
            return "Only isolated page URLs are allowed."
        case .tokenMismatch:
            return "Cross-page asset access is not allowed."
        case .invalidRootDirectory:
            return "Invalid page directory."
        case .invalidPath:
            return "Invalid asset path."
        case .pathTraversal:
            return "Path traversal is not allowed."
        case .hiddenFileNotAllowed:
            return "Hidden files cannot be loaded by a page."
        case .secretFileNotAllowed:
            return "Sensitive files cannot be loaded by a page."
        case .unsupportedAssetType:
            return "This asset type is not allowed."
        case .assetTooLarge:
            return "Asset exceeds the size limit."
        case .pageBudgetExceeded:
            return "Page exceeded its total asset size limit."
        case .notFound:
            return "Asset not found."
        case .symlinkNotAllowed:
            return "Symbolic links cannot be loaded by a page."
        case .notRegularFile:
            return "Only regular files can be loaded by a page."
        case .loadFailed(let detail):
            return detail.isEmpty ? "Could not load page asset." : detail
        }
    }
}

/// A validated asset request inside a page's root directory.
public struct InteractivePageAssetRequest: Equatable, Sendable {
    /// Clean relative POSIX path beneath the page's root directory (no leading `/`).
    public let relativePath: String
    /// Full POSIX path inside the page's root directory.
    public let resolvedPath: String
    /// MIME type from the closed allowlist.
    public let mimeType: String
    /// Maximum allowed byte length for this asset.
    public let maxBytes: Int
    /// Whether this asset is text/script/style/SVG rather than binary media/font.
    public let isTextLike: Bool

    public init(relativePath: String, resolvedPath: String, mimeType: String, maxBytes: Int, isTextLike: Bool) {
        self.relativePath = relativePath
        self.resolvedPath = resolvedPath
        self.mimeType = mimeType
        self.maxBytes = maxBytes
        self.isTextLike = isTextLike
    }
}

/// Pure, Foundation-only security policy for interactive agent pages (Step 3, herdrup#1552).
///
/// Enforces per-token origin isolation, strict root-directory containment, closed MIME
/// allowlisting, navigation freezing, and fixed-schema page-to-host messages.
public enum InteractivePagePolicy {
    public static let scheme = "herdrup-page"
    public static let maxPathBytes = 4096
    public static let maxTextBytes = 2 * 1024 * 1024      // 2 MiB
    public static let maxBinaryBytes = 10 * 1024 * 1024   // 10 MiB
    public static let maxTotalPageBytes = 25 * 1024 * 1024 // 25 MiB per page session

    /// Origin string (`herdrup-page://<token>`) for a valid token.
    public static func origin(token: String) -> String? {
        guard InteractivePageToken.isValid(token) else { return nil }
        return "\(scheme)://\(token)"
    }

    /// Splits a page's entry file path (e.g. `"/work/calc/index.html"` or `"calc/index.html"`)
    /// into its root directory and entry file name.
    ///
    /// When `agentWorkingDirectory` is provided and eligible (not `/`, a home folder root, or
    /// a secret folder), a page root lying inside `agentWorkingDirectory` (compared by whole
    /// path segments after cleaning) only checks segments below the working folder for dot
    /// folders and bypasses the system folder blocklist.
    public static func splitEntryPath(
        _ fullPath: String,
        agentWorkingDirectory: String? = nil
    ) -> (rootDirectory: String, entryName: String)? {
        guard !fullPath.isEmpty,
              fullPath.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(fullPath)
        else { return nil }

        let isWindowsAbs = isWindowsDriveAbsolute(fullPath)
        let normalizedPath: String
        if isWindowsAbs {
            normalizedPath = fullPath.replacingOccurrences(of: "\\", with: "/")
        } else {
            guard !fullPath.contains("\\") else { return nil }
            normalizedPath = fullPath
        }
        guard !normalizedPath.hasSuffix("/") else { return nil }

        let parts = normalizedPath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard let last = parts.last,
              !last.isEmpty,
              last != ".",
              last != "..",
              !last.hasPrefix("."),
              !isSecretFileName(last)
        else {
            return nil
        }
        guard !parts.contains("..") else { return nil }

        if normalizedPath.hasPrefix("/") || isWindowsAbs {
            let dirRaw: String
            if let lastSlash = normalizedPath.lastIndex(of: "/") {
                let prefix = normalizedPath[..<lastSlash]
                if isWindowsAbs && prefix.count == 2 && prefix.hasSuffix(":") {
                    dirRaw = String(prefix) + "/"
                } else if prefix.isEmpty {
                    dirRaw = "/"
                } else {
                    dirRaw = String(prefix)
                }
            } else {
                return nil
            }
            guard let cleanRoot = try? validateRootDirectory(
                dirRaw,
                agentWorkingDirectory: agentWorkingDirectory
            ), !cleanRoot.isEmpty else {
                return nil
            }
            return (cleanRoot, last)
        } else {
            let rawDirParts = parts.dropLast().filter { !$0.isEmpty }
            if rawDirParts.contains(where: { $0.hasPrefix(".") && $0 != "." }) {
                return nil
            }
            let dirParts = rawDirParts.filter { $0 != "." }
            let root = dirParts.joined(separator: "/")
            return (root, last)
        }
    }

    /// Builds the `herdrup-page://<token>/<relativePath>` URL for a page or sibling asset.
    public static func pageURL(token: String, relativePath: String) -> URL? {
        guard InteractivePageToken.isValid(token),
              !relativePath.isEmpty,
              !relativePath.hasPrefix("/"),
              !relativePath.contains("\\"),
              !hasControlOrBidiChars(relativePath)
        else { return nil }

        let segments = relativePath.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            if seg.isEmpty || seg == "." || seg == ".." || seg.hasPrefix(".") {
                return nil
            }
        }

        var components = URLComponents()
        components.scheme = scheme
        components.host = token
        components.path = "/" + segments.joined(separator: "/")
        return components.url
    }

    /// Validates and resolves a `herdrup-page://<token>/<relpath>` request strictly within
    /// `rootDirectory`.
    ///
    /// Refuses wrong schemes, cross-token URLs, parent traversal (raw or percent-encoded),
    /// backslashes, null/control/bidi characters, dotfiles, secret filenames, blocked system
    /// directories, and extensions outside the closed asset allowlist.
    public static func resolveAsset(
        url: URL,
        expectedToken: String,
        rootDirectory: String,
        agentWorkingDirectory: String? = nil
    ) throws -> InteractivePageAssetRequest {
        guard InteractivePageToken.isValid(expectedToken) else {
            throw InteractivePageError.invalidToken
        }
        guard url.scheme?.lowercased() == scheme else {
            throw InteractivePageError.invalidScheme
        }
        guard let host = url.host?.lowercased(), host == expectedToken else {
            throw InteractivePageError.tokenMismatch
        }
        guard url.port == nil, url.user == nil, url.password == nil else {
            throw InteractivePageError.invalidPath
        }

        let cleanRoot = try validateRootDirectory(
            rootDirectory,
            agentWorkingDirectory: agentWorkingDirectory
        )

        // Inspect raw percent-encoded path before decoding to defeat `%2e%2e`, `%2f`, `%5c`, `%00`.
        let rawPath = extractRawPath(from: url)
        guard !rawPath.isEmpty,
              rawPath.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(rawPath)
        else {
            throw InteractivePageError.invalidPath
        }
        let lowerRaw = rawPath.lowercased()
        if lowerRaw.contains("%00") || lowerRaw.contains("%2f") || lowerRaw.contains("%5c") {
            throw InteractivePageError.pathTraversal
        }

        guard let decodedPath = rawPath.removingPercentEncoding else {
            throw InteractivePageError.invalidPath
        }
        guard decodedPath.hasPrefix("/"),
              !decodedPath.hasSuffix("/"),
              decodedPath.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(decodedPath),
              !decodedPath.contains("\\")
        else {
            throw InteractivePageError.invalidPath
        }

        let trimmed = String(decodedPath.dropFirst())
        guard !trimmed.isEmpty else {
            throw InteractivePageError.invalidPath
        }

        let segments = trimmed.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        for seg in segments {
            if seg.isEmpty || seg == "." {
                throw InteractivePageError.invalidPath
            }
            if seg == ".." {
                throw InteractivePageError.pathTraversal
            }
            if seg.hasPrefix(".") {
                throw InteractivePageError.hiddenFileNotAllowed
            }
            if isSecretFileName(seg) {
                throw InteractivePageError.secretFileNotAllowed
            }
        }

        let relativePath = segments.joined(separator: "/")
        let resolvedPath: String
        if cleanRoot.isEmpty {
            resolvedPath = relativePath
        } else {
            resolvedPath = cleanRoot + "/" + relativePath
            guard resolvedPath.hasPrefix(cleanRoot + "/") else {
                throw InteractivePageError.pathTraversal
            }
        }

        let ext = (segments.last.flatMap { name -> String? in
            guard let dot = name.lastIndex(of: ".") else { return nil }
            let suffix = name[name.index(after: dot)...]
            return suffix.isEmpty ? nil : suffix.lowercased()
        }) ?? ""

        guard let assetType = allowedAssetTypes[ext] else {
            throw InteractivePageError.unsupportedAssetType
        }

        return InteractivePageAssetRequest(
            relativePath: relativePath,
            resolvedPath: resolvedPath,
            mimeType: assetType.mime,
            maxBytes: assetType.isTextLike ? maxTextBytes : maxBinaryBytes,
            isTextLike: assetType.isTextLike
        )
    }

    /// Decides whether the WebView navigation delegate may allow a navigation action.
    ///
    /// - Subframes (`!isMainFrame`): always refused (`frame-src 'none'`).
    /// - Main frame before initial load: allowed ONLY for `entryURL` (same token & path).
    /// - Main frame after initial load: allowed ONLY for same-document fragment jumps
    ///   (`#anchor`) on `entryURL`; every external URL, `<meta refresh>`, `<form>` submit,
    ///   `location = ...`, or cross-token URL is refused.
    public static func allowsNavigation(
        url: URL?,
        isMainFrame: Bool,
        expectedToken: String,
        entryURL: URL,
        didStartInitialLoad: Bool
    ) -> Bool {
        guard isMainFrame,
              let url,
              InteractivePageToken.isValid(expectedToken),
              url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == expectedToken
        else {
            return false
        }

        let sameDocument = stripFragment(url) == stripFragment(entryURL)
        if !didStartInitialLoad {
            return sameDocument
        }
        return sameDocument && url.fragment != nil
    }

    // MARK: - Closed Asset MIME Allowlist

    private struct AssetType {
        let mime: String
        let isTextLike: Bool
    }

    private static let allowedAssetTypes: [String: AssetType] = [
        "html": AssetType(mime: "text/html", isTextLike: true),
        "htm":  AssetType(mime: "text/html", isTextLike: true),
        "js":   AssetType(mime: "application/javascript", isTextLike: true),
        "mjs":  AssetType(mime: "application/javascript", isTextLike: true),
        "css":  AssetType(mime: "text/css", isTextLike: true),
        "json": AssetType(mime: "application/json", isTextLike: true),
        "txt":  AssetType(mime: "text/plain", isTextLike: true),
        "md":   AssetType(mime: "text/markdown", isTextLike: true),
        "csv":  AssetType(mime: "text/csv", isTextLike: true),
        "svg":  AssetType(mime: "image/svg+xml", isTextLike: true),
        "png":  AssetType(mime: "image/png", isTextLike: false),
        "jpg":  AssetType(mime: "image/jpeg", isTextLike: false),
        "jpeg": AssetType(mime: "image/jpeg", isTextLike: false),
        "gif":  AssetType(mime: "image/gif", isTextLike: false),
        "webp": AssetType(mime: "image/webp", isTextLike: false),
        "avif": AssetType(mime: "image/avif", isTextLike: false),
        "ico":  AssetType(mime: "image/x-icon", isTextLike: false),
        "woff": AssetType(mime: "font/woff", isTextLike: false),
        "woff2": AssetType(mime: "font/woff2", isTextLike: false),
        "ttf":  AssetType(mime: "font/ttf", isTextLike: false),
        "otf":  AssetType(mime: "font/otf", isTextLike: false),
        "mp3":  AssetType(mime: "audio/mpeg", isTextLike: false),
        "wav":  AssetType(mime: "audio/wav", isTextLike: false),
        "ogg":  AssetType(mime: "audio/ogg", isTextLike: false),
        "m4a":  AssetType(mime: "audio/mp4", isTextLike: false),
        "mp4":  AssetType(mime: "video/mp4", isTextLike: false),
        "webm": AssetType(mime: "video/webm", isTextLike: false),
        "wasm": AssetType(mime: "application/wasm", isTextLike: false),
    ]

    // MARK: - Helpers

    private struct CleanedAbsolutePath {
        /// `nil` for POSIX paths starting with `/`; lowercase ASCII drive letter for Windows paths.
        let windowsDrive: String?
        let segments: [String]
        let canonical: String

        var isPOSIX: Bool { windowsDrive == nil }
    }

    private static let secretFolderNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker", ".config",
    ]

    private static func isWindowsDriveAbsolute(_ path: String) -> Bool {
        let utf8 = Array(path.utf8)
        guard utf8.count >= 3 else { return false }
        let first = utf8[0]
        let isLetter = (first >= 0x41 && first <= 0x5A) || (first >= 0x61 && first <= 0x7A)
        guard isLetter, utf8[1] == 0x3A else { return false } // ':'
        return utf8[2] == 0x2F || utf8[2] == 0x5C // '/' or '\'
    }

    private static func parseAbsoluteDirectory(_ raw: String) -> CleanedAbsolutePath? {
        guard !raw.isEmpty,
              raw.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(raw)
        else { return nil }

        if raw.hasPrefix("/") {
            guard !raw.contains("\\") else { return nil }
            let segments = raw.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if segments.contains(where: { $0 == "." || $0 == ".." }) { return nil }
            let canonical = segments.isEmpty ? "/" : "/" + segments.joined(separator: "/")
            return CleanedAbsolutePath(windowsDrive: nil, segments: segments, canonical: canonical)
        }

        if isWindowsDriveAbsolute(raw) {
            let driveChar = raw[raw.startIndex]
            let lowerDrive = String(driveChar).lowercased()
            let upperDrive = String(driveChar).uppercased()
            let restStart = raw.index(raw.startIndex, offsetBy: 2)
            let normalizedRest = raw[restStart...].replacingOccurrences(of: "\\", with: "/")
            let segments = normalizedRest.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            if segments.contains(where: { $0 == "." || $0 == ".." }) { return nil }
            let canonical = segments.isEmpty
                ? "\(upperDrive):/"
                : "\(upperDrive):/" + segments.joined(separator: "/")
            return CleanedAbsolutePath(windowsDrive: lowerDrive, segments: segments, canonical: canonical)
        }

        return nil
    }

    private static func isHomeFolderRoot(_ path: CleanedAbsolutePath) -> Bool {
        let lower = path.segments.map { $0.lowercased() }
        if path.isPOSIX {
            if lower == ["root"] || lower == ["var", "root"] { return true }
            if lower == ["home"] || lower == ["users"] { return true }
            if lower.count == 2 && (lower[0] == "home" || lower[0] == "users") { return true }
            return false
        } else {
            if lower == ["users"] { return true }
            if lower.count == 2 && lower[0] == "users" { return true }
            return false
        }
    }

    private static func eligibleWorkingDirectory(_ raw: String?) -> CleanedAbsolutePath? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let cleaned = parseAbsoluteDirectory(trimmed) else { return nil }
        guard !cleaned.segments.isEmpty else { return nil }
        if isHomeFolderRoot(cleaned) { return nil }
        if cleaned.segments.contains(where: { secretFolderNames.contains($0.lowercased()) }) {
            return nil
        }
        return cleaned
    }

    private static func segmentsBelow(
        _ path: CleanedAbsolutePath,
        workingDirectory cwd: CleanedAbsolutePath
    ) -> [String]? {
        guard path.windowsDrive == cwd.windowsDrive else { return nil }
        guard path.segments.count >= cwd.segments.count else { return nil }
        for (pSeg, cSeg) in zip(path.segments, cwd.segments) {
            if path.isPOSIX {
                if pSeg != cSeg { return nil }
            } else {
                if pSeg.lowercased() != cSeg.lowercased() { return nil }
            }
        }
        return Array(path.segments.dropFirst(cwd.segments.count))
    }

    private static func isTempRootDirectory(_ path: CleanedAbsolutePath) -> Bool {
        let lower = path.segments.map { $0.lowercased() }
        if path.isPOSIX {
            if lower.first == "tmp" { return true }
            if lower.count >= 2 && lower[0] == "private" && lower[1] == "tmp" { return true }
            if lower.count >= 2 && lower[0] == "var" && lower[1] == "folders" { return true }
            if lower.count >= 3 && lower[0] == "private" && lower[1] == "var" && lower[2] == "folders" {
                return true
            }
            return false
        } else {
            if lower.count >= 5
                && lower[0] == "users"
                && !lower[1].isEmpty
                && lower[2] == "appdata"
                && lower[3] == "local"
                && lower[4] == "temp"
            {
                return true
            }
            if lower.count >= 2 && lower[0] == "windows" && lower[1] == "temp" {
                return true
            }
            return false
        }
    }

    private static func validateRootDirectory(
        _ root: String,
        agentWorkingDirectory: String? = nil
    ) throws -> String {
        if root.isEmpty { return "" }
        guard root.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(root)
        else {
            throw InteractivePageError.invalidRootDirectory
        }

        if root.hasPrefix("/") || isWindowsDriveAbsolute(root) {
            guard let cleaned = parseAbsoluteDirectory(root), !cleaned.segments.isEmpty else {
                throw InteractivePageError.invalidRootDirectory
            }
            if let cwd = eligibleWorkingDirectory(agentWorkingDirectory),
               let relativeBelowCwd = segmentsBelow(cleaned, workingDirectory: cwd)
            {
                if relativeBelowCwd.contains(where: { $0.hasPrefix(".") }) {
                    throw InteractivePageError.invalidRootDirectory
                }
                return cleaned.canonical
            }
            if cleaned.segments.contains(where: { $0.hasPrefix(".") }) {
                throw InteractivePageError.invalidRootDirectory
            }
            if !isTempRootDirectory(cleaned) && isBlockedRootDirectory(cleaned) {
                throw InteractivePageError.invalidRootDirectory
            }
            return cleaned.canonical
        }

        guard !root.contains("\\") else {
            throw InteractivePageError.invalidRootDirectory
        }
        let segments = root.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        if segments.contains(where: { $0 == ".." || $0 == "." || $0.hasPrefix(".") }) {
            throw InteractivePageError.invalidRootDirectory
        }
        return segments.joined(separator: "/")
    }

    private static func isBlockedRootDirectory(_ path: CleanedAbsolutePath) -> Bool {
        guard !path.segments.isEmpty else { return true }
        let lower = path.segments.map { $0.lowercased() }
        if path.isPOSIX {
            let singleBlocked: Set<String> = [
                "etc", "proc", "sys", "dev", "var", "system", "library", "usr", "bin", "sbin",
            ]
            if singleBlocked.contains(lower[0]) { return true }
            if lower.count >= 2 && lower[0] == "private" && (lower[1] == "etc" || lower[1] == "var") {
                return true
            }
            return false
        } else {
            let windowsBlocked: Set<String> = [
                "windows", "program files", "program files (x86)", "programdata",
                "system volume information", "$recycle.bin",
            ]
            return windowsBlocked.contains(lower[0])
        }
    }

    private static func extractRawPath(from url: URL) -> String {
        let raw = url.absoluteString
        guard let schemeRange = raw.range(of: "://") else { return "" }
        let afterScheme = raw[schemeRange.upperBound...]
        let beforeQuery = afterScheme.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        let beforeFragment = beforeQuery.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? ""
        guard let slash = beforeFragment.firstIndex(of: "/") else { return "" }
        return String(beforeFragment[slash...])
    }

    private static func stripFragment(_ url: URL) -> String {
        var components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        components?.fragment = nil
        return components?.string ?? url.absoluteString
    }

    private static func hasControlOrBidiChars(_ value: String) -> Bool {
        for scalar in value.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return true }
            if (v >= 0x202A && v <= 0x202E) || (v >= 0x2066 && v <= 0x2069) { return true }
        }
        return false
    }

    private static func isSecretFileName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let exact: Set<String> = [
            "id_rsa", "id_ed25519", "id_ecdsa", "id_dsa",
            "authorized_keys", "known_hosts",
            "shadow", "passwd", "master.passwd",
            "credentials", "credentials.json", "secrets.json", "secrets.yaml", "secrets.yml",
        ]
        if exact.contains(lower) { return true }
        let secretExtensions = [".pem", ".key", ".p12", ".pfx", ".jks", ".kdbx", ".env"]
        for ext in secretExtensions where lower.hasSuffix(ext) {
            return true
        }
        return false
    }
}

/// Fixed-schema page-to-host messages (SPEC-step3-4 §8.10).
///
/// Only height, alive, and crashed are accepted in Step 3. Paths, commands, and arbitrary
/// text payloads are always rejected.
public enum PageHostMessage: Equatable, Sendable {
    case height(Double)
    case alive
    case crashed

    public static let maxHeight: Double = 20_000
    public static let maxKeys = 2

    public static func decode(_ raw: Any) -> PageHostMessage? {
        guard let dict = raw as? [String: Any],
              dict.count >= 1,
              dict.count <= maxKeys,
              let kind = dict["type"] as? String
        else { return nil }

        switch kind {
        case "height":
            guard dict.count == 2 else { return nil }
            let rawValue = dict["value"]
            if rawValue is Bool { return nil }
            #if canImport(Darwin)
            if let number = rawValue as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            #endif
            let value: Double
            if let d = rawValue as? Double {
                value = d
            } else if let i = rawValue as? Int {
                value = Double(i)
            } else if let number = rawValue as? NSNumber {
                value = number.doubleValue
            } else {
                return nil
            }
            guard value.isFinite, value >= 0, value <= maxHeight else { return nil }
            return .height(value)
        case "alive":
            guard dict.count == 1 else { return nil }
            return .alive
        case "crashed":
            guard dict.count == 1 else { return nil }
            return .crashed
        default:
            return nil
        }
    }
}
