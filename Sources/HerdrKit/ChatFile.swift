@preconcurrency import Citadel
import Foundation
import NIOCore

/// Errors surfaced by `HerdrClient.chatFile(path:agent:)` for owner-initiated
/// bounded file reads over a direct SSH connection.
public enum ChatFileError: Error, LocalizedError, Equatable, CustomStringConvertible, Sendable {
    case requiresDirectSSH
    case unavailableForGuest
    case unavailableForPeer
    case invalidPath
    case invalidCwd
    case urlNotAllowed
    case homeRelativeNotAllowed
    case pathTraversalNotAllowed
    case hiddenFileNotAllowed
    case secretFileNotAllowed
    case blockedSystemPath
    case unsupportedFileType
    case notFound
    case symlinkNotAllowed
    case notRegularFile
    case tooLarge(limit: Int)
    case permissionDenied
    case binaryTextFile
    case invalidImageContent
    case pythonUnavailable
    case timedOut
    case cancelled
    case fileChanged
    case remoteReadFailed(String)

    public var description: String {
        switch self {
        case .requiresDirectSSH:
            return "File preview is only available for your own SSH connections."
        case .unavailableForGuest:
            return "File preview is only available for your own SSH connections."
        case .unavailableForPeer:
            return "File preview is not available for federated peer agents."
        case .invalidPath:
            return "Invalid file path."
        case .invalidCwd:
            return "Agent working directory is unavailable on the remote host."
        case .urlNotAllowed:
            return "URLs cannot be opened as files."
        case .homeRelativeNotAllowed:
            return "Home-relative paths are not supported; use a workspace or absolute path."
        case .pathTraversalNotAllowed:
            return "Path traversal is not allowed."
        case .hiddenFileNotAllowed:
            return "Hidden files and dotfiles cannot be previewed."
        case .secretFileNotAllowed:
            return "Sensitive or secret files cannot be previewed."
        case .blockedSystemPath:
            return "System files outside the workspace cannot be previewed."
        case .unsupportedFileType:
            return "This file type is not supported for preview."
        case .notFound:
            return "File not found on the remote host."
        case .symlinkNotAllowed:
            return "Symbolic links cannot be previewed."
        case .notRegularFile:
            return "Only regular files can be previewed."
        case .tooLarge:
            return "File exceeds the preview size limit."
        case .permissionDenied:
            return "Permission denied reading this file on the remote host."
        case .binaryTextFile:
            return "Binary files cannot be previewed as text."
        case .invalidImageContent:
            return "File content does not match the expected image format."
        case .pythonUnavailable:
            return "File preview requires Python 3 on the connected machine."
        case .timedOut:
            return "Timed out reading the file from the remote host."
        case .cancelled:
            return "File preview was cancelled."
        case .fileChanged:
            return "The file changed while it was being read."
        case .remoteReadFailed(let detail):
            return detail.isEmpty ? "Could not read file from the remote host." : "Could not read file: \(detail)"
        }
    }

    public var errorDescription: String? { description }
}

/// Canonical paths and bounded bytes returned by a direct SSH file read.
struct ChatFileReadResult: Sendable, Equatable {
    let realPath: String
    let realCwd: String
    let data: Data
}

/// Internal host capability for reading one bounded regular file referenced in chat
/// over the owner's direct SSH connection. Only `CitadelTransport` conforms;
/// `RelayTransport` (guest) and `UnixSocketTransport` do not. No arbitrary remote
/// command execution is exposed.
protocol ChatFileTransport: HerdrTransport {
    func readChatFile(
        cwd: String,
        path: String,
        maxBytes: Int,
        timeout: Duration
    ) async throws -> ChatFileReadResult
}

extension ChatFileTransport {
    func readChatFile(cwd: String, path: String, maxBytes: Int) async throws -> ChatFileReadResult {
        try await readChatFile(cwd: cwd, path: path, maxBytes: maxBytes, timeout: ChatFilePolicy.defaultTimeout)
    }
}

/// Validation, allowlists, content checks, and isolated remote reader plumbing for
/// `HerdrClient.chatFile(path:agent:)`. Matches the Desktop shipped security model.
enum ChatFilePolicy {
    static let maxPathBytes = 4096
    static let maxTextBytes = 2 * 1024 * 1024     // 2 MiB for text/source/HTML/Markdown
    static let maxImageBytes = 10 * 1024 * 1024   // 10 MiB for PNG/WebP/JPEG/GIF
    static let maxHeaderLineBytes = 8 * 1024
    static let maxStderrBytes = 16 * 1024
    static let defaultTimeout = Duration.seconds(15)

    struct RequestSpec: Equatable, Sendable {
        let reqPath: String
        let cwd: String
        let isRelative: Bool
        let mime: String
        let maxBytes: Int
        let isImage: Bool
    }

    /// Isolated Python 3 helper run on the remote host via `python3 -I -S -c`.
    /// Parameters (`limit`, `cwd`, `request`) arrive exclusively as three newline-terminated
    /// lines on stdin (using `readline()` so Citadel's `withExec` channel does not need
    /// half-close EOF). Opens every path component from `/` with `O_NOFOLLOW | O_DIRECTORY`
    /// and opens the target file with `O_NOFOLLOW`, refusing symlinks, non-regular files,
    /// and files larger than `limit`.
    static let remoteReadFileScript = """
import errno, os, stat, sys

def fail(reason):
    sys.exit("HERDR_ERR:" + reason)

def read_line():
    raw = sys.stdin.buffer.readline()
    if not raw.endswith(b"\\n"):
        fail("bad_input")
    return raw[:-1].decode("utf-8")

try:
    limit = int(read_line())
    cwd = read_line()
    request = read_line()
except (ValueError, UnicodeDecodeError):
    fail("bad_input")

if limit <= 0 or limit > 10485760:
    fail("bad_input")
if cwd and not os.path.isdir(cwd):
    fail("invalid_cwd")
root = os.path.realpath(cwd) if cwd else ""
if "\\n" in root or "\\r" in root:
    fail("invalid_cwd")
target = os.path.join(root, request) if request else ""
if not target.startswith("/"):
    fail("invalid_path")
flags = os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
parent = -1
try:
    parent = os.open("/", flags | os.O_DIRECTORY)
    parts = target.lstrip("/").split("/")
    for component in parts[:-1]:
        if component in ("", ".", ".."):
            fail("invalid_path")
        child = os.open(component, flags | os.O_DIRECTORY, dir_fd=parent)
        os.close(parent)
        parent = child
    name = parts[-1]
    if name in ("", ".", ".."):
        fail("invalid_path")
    mode = os.stat(name, dir_fd=parent, follow_symlinks=False).st_mode
    if stat.S_ISLNK(mode):
        fail("symlink")
    if not stat.S_ISREG(mode):
        fail("not_regular")
    fd = os.open(name, flags, dir_fd=parent)
    os.close(parent)
    parent = -1
    info = os.fstat(fd)
    if not stat.S_ISREG(info.st_mode):
        os.close(fd)
        fail("not_regular")
    if info.st_size > limit:
        os.close(fd)
        fail("too_large")
    with os.fdopen(fd, "rb") as f:
        data = f.read(limit + 1)
    if len(data) > limit:
        fail("too_large")
except FileNotFoundError:
    fail("not_found")
except PermissionError:
    fail("permission_denied")
except NotADirectoryError:
    fail("symlink")
except OSError as exc:
    if exc.errno == errno.ELOOP:
        fail("symlink")
    fail("invalid_path")
finally:
    if parent >= 0:
        os.close(parent)
out = sys.stdout.buffer
out.write((root + "\\n" + target + "\\n").encode("utf-8"))
out.write(data)
out.flush()
"""

    /// Fixed constant exec command with zero caller interpolation.
    /// Base64-wrapping the static script keeps the single-quoted argument strictly
    /// `CitadelTransport.isShellLiteral` (no `'`, `\`, `!`, `\n`, `\r`), so every
    /// remote login shell (`sh`, `bash`, `zsh`, `fish`, `csh`, `tcsh`) executes it
    /// identically without escaping differences.
    static let remoteReadFileCommand: String = {
        let encoded = Data(remoteReadFileScript.utf8).base64EncodedString()
        return #"python3 -I -S -c 'import base64;exec(base64.b64decode("\#(encoded)"))'"#
    }()

    // MARK: - Request & Resolved Path Validation

    static func validateRequest(rawPath: String, rawCwd: String?, requiresLocalCwd: Bool = true) throws -> RequestSpec {
        guard !rawPath.isEmpty,
              !rawPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              rawPath.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(rawPath)
        else {
            throw ChatFileError.invalidPath
        }

        let lower = rawPath.lowercased()
        if rawPath.contains("://")
            || lower.hasPrefix("data:")
            || lower.hasPrefix("mailto:")
            || lower.hasPrefix("javascript:")
            || lower.hasPrefix("file:")
            || lower.hasPrefix("http:")
            || lower.hasPrefix("https:")
            || lower.hasPrefix("ssh:")
            || lower.hasPrefix("ftp:")
            || lower.hasPrefix("ws:")
            || lower.hasPrefix("wss:")
        {
            throw ChatFileError.urlNotAllowed
        }

        if rawPath.contains("\\") || isWindowsDrivePath(rawPath) {
            throw ChatFileError.invalidPath
        }

        if rawPath.hasPrefix("~") {
            throw ChatFileError.homeRelativeNotAllowed
        }

        if rawPath.hasSuffix("/") {
            throw ChatFileError.notRegularFile
        }

        if hasDotDotSegment(rawPath) {
            throw ChatFileError.pathTraversalNotAllowed
        }

        let isRelative = !rawPath.hasPrefix("/")
        let cleanReq = cleanPOSIXPath(rawPath)
        if cleanReq == "." || cleanReq == "/" || cleanReq == ".." || cleanReq.hasPrefix("../") {
            throw ChatFileError.invalidPath
        }

        var cleanCwd = ""
        if let rawCwd, !rawCwd.isEmpty {
            guard rawCwd.hasPrefix("/"),
                  !hasControlOrBidiChars(rawCwd),
                  !rawCwd.contains("\\"),
                  !hasDotDotSegment(rawCwd)
            else {
                throw ChatFileError.invalidCwd
            }
            cleanCwd = cleanPOSIXPath(rawCwd)
        }
        if requiresLocalCwd && isRelative && cleanCwd.isEmpty {
            throw ChatFileError.invalidCwd
        }

        try checkSafety(cleanPath: cleanReq, cleanCwd: cleanCwd, isRelative: isRelative)

        guard let classified = classifyFileType(cleanReq) else {
            throw ChatFileError.unsupportedFileType
        }

        return RequestSpec(
            reqPath: cleanReq,
            cwd: cleanCwd,
            isRelative: isRelative,
            mime: classified.mime,
            maxBytes: classified.maxBytes,
            isImage: classified.isImage
        )
    }

    static func validateResolved(
        realPath: String,
        realCwd: String,
        wasRelative: Bool
    ) throws -> RequestSpec {
        guard realPath.hasPrefix("/"),
              !hasControlOrBidiChars(realPath),
              !realPath.contains("\\"),
              !hasDotDotSegment(realPath)
        else {
            throw ChatFileError.invalidPath
        }
        let cleanReal = cleanPOSIXPath(realPath)
        if cleanReal == "/" {
            throw ChatFileError.notRegularFile
        }

        var cleanCwd = ""
        if !realCwd.isEmpty {
            guard realCwd.hasPrefix("/"),
                  !hasControlOrBidiChars(realCwd),
                  !realCwd.contains("\\"),
                  !hasDotDotSegment(realCwd)
            else {
                throw ChatFileError.invalidCwd
            }
            cleanCwd = cleanPOSIXPath(realCwd)
        }

        if wasRelative {
            guard !cleanCwd.isEmpty, isWithinDir(cleanReal, dir: cleanCwd) else {
                throw ChatFileError.symlinkNotAllowed
            }
        }

        try checkSafety(cleanPath: cleanReal, cleanCwd: cleanCwd, isRelative: false)

        guard let classified = classifyFileType(cleanReal) else {
            throw ChatFileError.unsupportedFileType
        }

        return RequestSpec(
            reqPath: cleanReal,
            cwd: cleanCwd,
            isRelative: false,
            mime: classified.mime,
            maxBytes: classified.maxBytes,
            isImage: classified.isImage
        )
    }

    // MARK: - Content Validation

    static func validateContent(data: Data, mime: String, isImage: Bool) throws {
        if !isImage {
            if data.contains(0) {
                throw ChatFileError.binaryTextFile
            }
            return
        }

        let bytes = [UInt8](data.prefix(12))
        switch mime {
        case "image/png":
            let pngSig: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
            guard bytes.count >= 8, Array(bytes[0..<8]) == pngSig else {
                throw ChatFileError.invalidImageContent
            }
        case "image/jpeg":
            guard bytes.count >= 3, bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF else {
                throw ChatFileError.invalidImageContent
            }
        case "image/gif":
            let gif87a: [UInt8] = Array("GIF87a".utf8)
            let gif89a: [UInt8] = Array("GIF89a".utf8)
            guard bytes.count >= 6,
                  Array(bytes[0..<6]) == gif87a || Array(bytes[0..<6]) == gif89a
            else {
                throw ChatFileError.invalidImageContent
            }
        case "image/webp":
            let riff: [UInt8] = Array("RIFF".utf8)
            let webp: [UInt8] = Array("WEBP".utf8)
            guard bytes.count >= 12,
                  Array(bytes[0..<4]) == riff,
                  Array(bytes[8..<12]) == webp
            else {
                throw ChatFileError.invalidImageContent
            }
        default:
            throw ChatFileError.unsupportedFileType
        }
    }

    // MARK: - Safety & Allowlists

    static func checkSafety(cleanPath: String, cleanCwd: String, isRelative: Bool) throws {
        let base = basename(of: cleanPath)
        if isSecretFilename(base) {
            throw ChatFileError.secretFileNotAllowed
        }
        // A working directory of / or a system directory is not an exemption.
        let absolute = isRelative ? (cleanCwd == "/" ? "/" : cleanCwd + "/") + cleanPath : cleanPath
        if isBlockedSystemPath(absolute) {
            throw ChatFileError.blockedSystemPath
        }
        if isRelative {
            if hasDotfileSegment(cleanPath) {
                throw ChatFileError.hiddenFileNotAllowed
            }
            return
        }
        if !cleanCwd.isEmpty && isWithinDir(cleanPath, dir: cleanCwd) {
            let prefix = cleanCwd == "/" ? "/" : cleanCwd + "/"
            let rel = String(cleanPath.dropFirst(prefix.count))
            if hasDotfileSegment(rel) {
                throw ChatFileError.hiddenFileNotAllowed
            }
            return
        }
        if hasDotfileSegment(cleanPath) {
            throw ChatFileError.hiddenFileNotAllowed
        }
    }

    static func classifyFileType(_ cleanPath: String) -> (mime: String, maxBytes: Int, isImage: Bool)? {
        let base = basename(of: cleanPath)
        guard !base.isEmpty else { return nil }
        if let dotIndex = base.lastIndex(of: "."), dotIndex != base.startIndex {
            let ext = String(base[dotIndex...]).lowercased()
            if let imgMime = allowedImageExtensions[ext] {
                return (imgMime, maxImageBytes, true)
            }
            if let txtMime = allowedTextExtensions[ext] {
                return (txtMime, maxTextBytes, false)
            }
            return nil
        }
        if allowedExtensionlessNames.contains(base) {
            return ("text/plain", maxTextBytes, false)
        }
        return nil
    }

    static func isSecretFilename(_ base: String) -> Bool {
        if isSecretFilenameLiteral(base) {
            return true
        }
        if let decoded = base.removingPercentEncoding, decoded != base {
            if isSecretFilenameLiteral(decoded) {
                return true
            }
            if decoded.contains("/") || decoded.contains("\\") {
                let normalized = decoded.replacingOccurrences(of: "\\", with: "/")
                for part in normalized.split(separator: "/", omittingEmptySubsequences: true) {
                    let s = String(part)
                    if isSecretFilenameLiteral(s) || secretFolderNames.contains(s.lowercased()) {
                        return true
                    }
                }
            }
        }
        return false
    }

    private static func isSecretFilenameLiteral(_ base: String) -> Bool {
        let lower = base.lowercased()
        if lower == ".env" || lower.hasPrefix(".env.") {
            return true
        }
        if secretExactNames.contains(lower) {
            return true
        }
        for prefix in secretKeyPrefixes {
            if lower == prefix || lower.hasPrefix(prefix + ".") {
                return true
            }
        }
        if let dotIndex = lower.lastIndex(of: "."), dotIndex != lower.startIndex {
            let ext = String(lower[lower.index(after: dotIndex)...])
            if secretExtensions.contains(ext) {
                return true
            }
            let stem = String(lower[..<dotIndex])
            if secretDataExtensions.contains(ext), isSecretDataStem(stem) {
                return true
            }
        }
        return false
    }

    /// Strips any trailing `#fragment` or `?query` from a path-like string.
    static func stripQueryAndFragment(_ s: String) -> String {
        var out = s
        if let hash = out.firstIndex(of: "#") {
            out = String(out[..<hash])
        }
        if let q = out.firstIndex(of: "?") {
            out = String(out[..<q])
        }
        return out
    }

    /// Central client-side guard used by the start page, reply cards, remembered tabs,
    /// `ChatFileViewer`, and `ChatFileReader` (including Save/Share) so secret or hidden
    /// files are never listed, opened, or exported.
    static func isBlockedChatFilePath(_ rawPath: String, cwd: String? = nil) -> Bool {
        let trimmed = stripQueryAndFragment(rawPath.trimmingCharacters(in: .whitespacesAndNewlines))
        if isBlockedPathCandidate(trimmed, cwd: cwd) {
            return true
        }
        if let decoded = trimmed.removingPercentEncoding, decoded != trimmed {
            if isBlockedPathCandidate(decoded, cwd: cwd) {
                return true
            }
        }
        return false
    }

    private static func isBlockedPathCandidate(_ trimmed: String, cwd: String?) -> Bool {
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= maxPathBytes,
              !hasControlOrBidiChars(trimmed),
              !trimmed.contains("\\"),
              !isWindowsDrivePath(trimmed),
              !trimmed.hasPrefix("~"),
              !trimmed.hasSuffix("/"),
              !hasDotDotSegment(trimmed)
        else {
            return true
        }

        let isRelative = !trimmed.hasPrefix("/")
        let clean = cleanPOSIXPath(trimmed)
        if clean == "." || clean == "/" || clean == ".." || clean.hasPrefix("../") {
            return true
        }

        let segments = clean.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard let base = segments.last else { return true }
        if isSecretFilename(base) {
            return true
        }
        for seg in segments {
            let lowerSeg = seg.lowercased()
            if secretFolderNames.contains(lowerSeg) || isSecretFilename(seg) {
                return true
            }
        }

        let cleanCwd: String
        if let cwd, !cwd.isEmpty, cwd.hasPrefix("/"), !hasControlOrBidiChars(cwd), !cwd.contains("\\"), !hasDotDotSegment(cwd) {
            cleanCwd = cleanPOSIXPath(cwd)
        } else {
            cleanCwd = ""
        }

        do {
            try checkSafety(cleanPath: clean, cleanCwd: cleanCwd, isRelative: isRelative)
            return false
        } catch {
            return true
        }
    }

    private static func isSecretDataStem(_ stem: String) -> Bool {
        if secretDataStems.contains(stem) {
            return true
        }
        if stem.hasPrefix("service-account-") || stem.hasPrefix("service-account_")
            || stem.hasPrefix("service_account-") || stem.hasPrefix("service_account_")
            || stem.hasPrefix("serviceaccount-") || stem.hasPrefix("serviceaccount_")
        {
            return true
        }
        return false
    }

    static func hasControlOrBidiChars(_ s: String) -> Bool {
        for scalar in s.unicodeScalars {
            let v = scalar.value
            if v < 0x20 || v == 0x7F { return true }
            if (0x202A...0x202E).contains(v) || (0x2066...0x2069).contains(v) { return true }
        }
        return false
    }

    static func hasTransportLineBreakOrNul(_ s: String) -> Bool {
        s.utf8.contains { $0 == 0 || $0 == 0x0A || $0 == 0x0D }
    }

    static func isWindowsDrivePath(_ s: String) -> Bool {
        let bytes = Array(s.utf8.prefix(3))
        guard bytes.count >= 3 else { return false }
        let first = bytes[0]
        let isLetter = (65...90).contains(first) || (97...122).contains(first)
        return isLetter && bytes[1] == UInt8(ascii: ":") && (bytes[2] == UInt8(ascii: "/") || bytes[2] == UInt8(ascii: "\\"))
    }

    static func hasDotDotSegment(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    static func hasDotfileSegment(_ path: String) -> Bool {
        path.split(separator: "/", omittingEmptySubsequences: false).contains { seg in
            seg.count > 1 && seg.first == "."
        }
    }

    static func isWithinDir(_ filePath: String, dir: String) -> Bool {
        if dir == "/" {
            return filePath.hasPrefix("/") && filePath != "/"
        }
        return filePath.hasPrefix(dir + "/")
    }

    static func isBlockedSystemPath(_ cleanPath: String) -> Bool {
        // The host may have a case-insensitive filesystem. Fold only for policy,
        // never the spelling used to open the file.
        let folded = cleanPath.lowercased()
        return blockedSystemPrefixes.contains { folded == $0 || folded.hasPrefix($0 + "/") }
    }

    static func basename(of path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        return String(path[path.index(after: slash)...])
    }

    /// POSIX lexical path cleaner matching Go's `path.Clean` for paths without `..`.
    static func cleanPOSIXPath(_ path: String) -> String {
        if path.isEmpty { return "." }
        let isAbsolute = path.hasPrefix("/")
        var parts: [Substring] = []
        for seg in path.split(separator: "/", omittingEmptySubsequences: true) {
            if seg == "." { continue }
            if seg == ".." {
                if let last = parts.last, last != ".." {
                    parts.removeLast()
                } else if !isAbsolute {
                    parts.append("..")
                }
            } else {
                parts.append(seg)
            }
        }
        if isAbsolute {
            return "/" + parts.joined(separator: "/")
        }
        return parts.isEmpty ? "." : parts.joined(separator: "/")
    }

    // MARK: - Remote Execution & Error Mapping

    static func classifyRemoteStderrIfKnown(_ stderr: String, limit: Int = maxImageBytes) -> ChatFileError? {
        for rawLine in stderr.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.hasPrefix("HERDR_ERR:") else { continue }
            let rest = line.dropFirst("HERDR_ERR:".count)
            let code = rest.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            switch code {
            case "not_found":
                return .notFound
            case "symlink":
                return .symlinkNotAllowed
            case "not_regular":
                return .notRegularFile
            case "too_large":
                return .tooLarge(limit: limit)
            case "permission_denied":
                return .permissionDenied
            case "invalid_cwd":
                return .invalidCwd
            case "invalid_path", "bad_input":
                return .invalidPath
            default:
                continue
            }
        }
        if stderr.contains("python3:") {
            return .pythonUnavailable
        }
        return nil
    }

    static func classifyRemoteStderr(_ stderr: String, exitCode: Int, limit: Int = maxImageBytes) -> ChatFileError {
        if let mapped = classifyRemoteStderrIfKnown(stderr, limit: limit) {
            return mapped
        }
        if exitCode == 127 {
            return .pythonUnavailable
        }
        let trimmed = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .remoteReadFailed("remote file reader exited with status \(exitCode)")
        }
        return .remoteReadFailed(trimmed)
    }

    /// Runs the fixed isolated `python3 -I -S` reader over a `RequestChannelLink`,
    /// enforcing bounded header/body/stderr sizes, timeout, and cancellation.
    static func runReadFile(
        openLink: @Sendable (_ command: String) async throws -> RequestChannelLink,
        cwd: String,
        path: String,
        maxBytes: Int,
        timeout: Duration = defaultTimeout
    ) async throws -> ChatFileReadResult {
        guard !path.isEmpty, !hasTransportLineBreakOrNul(path) else {
            throw ChatFileError.invalidPath
        }
        if !cwd.isEmpty {
            guard cwd.hasPrefix("/"), !hasTransportLineBreakOrNul(cwd) else {
                throw ChatFileError.invalidCwd
            }
        }
        if !path.hasPrefix("/") && cwd.isEmpty {
            throw ChatFileError.invalidCwd
        }
        let effectiveLimit = (maxBytes > 0 && maxBytes <= maxImageBytes) ? maxBytes : maxImageBytes
        if Task.isCancelled {
            throw ChatFileError.cancelled
        }

        let link: RequestChannelLink
        do {
            link = try await openLink(remoteReadFileCommand)
        } catch is CancellationError {
            throw ChatFileError.cancelled
        }

        let (stdin, stdinSink) = AsyncStream<ByteBuffer>.makeStream()
        let payload = "\(effectiveLimit)\n\(cwd)\n\(path)\n"
        stdinSink.yield(ByteBuffer(string: payload))

        let accumulator = ChatFileOutputAccumulator(maxBytes: effectiveLimit) {
            stdinSink.finish()
        }

        return try await withTaskCancellationHandler {
            defer { stdinSink.finish() }
            return try await withThrowingTaskGroup(of: ChatFileReadResult?.self) { group in
                group.addTask {
                    do {
                        try await link.run(stdin: stdin) { chunk in
                            accumulator.receive(chunk)
                        }
                    } catch is CancellationError {
                        throw ChatFileError.cancelled
                    } catch let failure as RemoteExitError {
                        if let early = accumulator.earlyError {
                            throw early
                        }
                        throw classifyRemoteStderr(
                            accumulator.stderrString,
                            exitCode: failure.remoteExitCode,
                            limit: effectiveLimit
                        )
                    } catch {
                        if let early = accumulator.earlyError {
                            throw early
                        }
                        if let mapped = classifyRemoteStderrIfKnown(accumulator.stderrString, limit: effectiveLimit) {
                            throw mapped
                        }
                        throw error
                    }
                    if Task.isCancelled {
                        throw ChatFileError.cancelled
                    }
                    return try accumulator.finalize(requestedCwd: cwd, maxBytes: effectiveLimit)
                }

                group.addTask {
                    do {
                        try await Task.sleep(for: timeout)
                    } catch is CancellationError {
                        return nil
                    }
                    await link.noteTimedOut()
                    stdinSink.finish()
                    throw ChatFileError.timedOut
                }

                while let result = try await group.next() {
                    if let result {
                        group.cancelAll()
                        return result
                    }
                }
                throw ChatFileError.cancelled
            }
        } onCancel: {
            stdinSink.finish()
        }
    }

    // MARK: - Static Tables

    private static let blockedSystemPrefixes: [String] = [
        "/etc",
        "/proc",
        "/sys",
        "/dev",
        "/boot",
        "/sbin",
        "/usr/sbin",
        "/run",
        "/var/log",
        "/var/run",
        "/var/spool",
        "/var/lib",
        "/private/etc",
        "/private/var/db",
        "/private/var/log",
        "/system",
        "/library",
    ]

    private static let secretKeyPrefixes: [String] = [
        "id_rsa",
        "id_ed25519",
        "id_ecdsa",
        "id_dsa",
    ]

    private static let secretExtensions: Set<String> = [
        "pem", "key", "p12", "pfx", "jks", "keystore", "kdbx", "ovpn", "ppk", "htpasswd", "passwd", "secret", "secrets", "env",
    ]

    private static let secretDataExtensions: Set<String> = [
        "json", "yaml", "yml", "toml", "xml", "ini", "conf", "cfg", "txt", "env", "properties",
    ]

    private static let secretDataStems: Set<String> = [
        "auth", "cookies", "secret", "secrets", "credential", "credentials",
        "application_default_credentials", "token", "tokens",
        "private-key", "private_key", "privatekey",
        "master-key", "master_key", "masterkey",
        "service-account", "service_account", "serviceaccount",
        "api-key", "api_key", "apikey", "api-keys", "api_keys", "apikeys",
    ]

    private static let secretFolderNames: Set<String> = [
        ".ssh", ".gnupg", ".aws", ".azure", ".kube", ".docker",
    ]

    private static let secretExactNames: Set<String> = [
        ".env",
        ".envrc",
        ".netrc",
        ".pgpass",
        ".htpasswd",
        ".npmrc",
        ".pypirc",
        ".git-credentials",
        "authorized_keys",
        "known_hosts",
        "netrc",
        "_netrc",
        "pgpass",
        "htpasswd",
        "shadow",
        "gshadow",
        "passwd",
        "master.passwd",
        "sudoers",
        "credentials",
        "credentials.json",
        "credentials.yaml",
        "credentials.yml",
        "credentials.toml",
        "credentials.ini",
        "credentials.txt",
        "secrets.json",
        "secrets.yaml",
        "secrets.yml",
        "secrets.toml",
        "secrets.ini",
        "secrets.txt",
        "service-account.json",
        "service_account.json",
        "application_default_credentials.json",
        "cookies.txt",
        "cookies.json",
        "auth.json",
    ]

    private static let allowedExtensionlessNames: Set<String> = [
        "Makefile",
        "Justfile",
        "justfile",
        "Dockerfile",
        "Containerfile",
        "Procfile",
        "Gemfile",
        "Rakefile",
        "Brewfile",
        "Vagrantfile",
        "LICENSE",
        "README",
        "CHANGELOG",
        "AUTHORS",
        "NOTICE",
        "COPYING",
    ]

    private static let allowedTextExtensions: [String: String] = [
        ".md": "text/markdown",
        ".markdown": "text/markdown",
        ".mdx": "text/markdown",
        ".html": "text/html",
        ".htm": "text/html",
        ".txt": "text/plain",
        ".log": "text/plain",
        ".diff": "text/plain",
        ".patch": "text/plain",
        ".csv": "text/csv",
        ".tsv": "text/tab-separated-values",
        ".json": "application/json",
        ".jsonc": "application/json",
        ".jsonl": "application/json",
        ".yaml": "text/yaml",
        ".yml": "text/yaml",
        ".toml": "application/toml",
        ".xml": "application/xml",
        ".ini": "text/plain",
        ".cfg": "text/plain",
        ".conf": "text/plain",
        ".sql": "text/plain",
        ".graphql": "text/plain",
        ".gql": "text/plain",
        ".proto": "text/plain",
        ".css": "text/css",
        ".scss": "text/css",
        ".sass": "text/css",
        ".less": "text/css",
        ".js": "text/javascript",
        ".mjs": "text/javascript",
        ".cjs": "text/javascript",
        ".jsx": "text/javascript",
        ".ts": "text/typescript",
        ".mts": "text/typescript",
        ".cts": "text/typescript",
        ".tsx": "text/typescript",
        ".go": "text/plain",
        ".rs": "text/plain",
        ".py": "text/plain",
        ".rb": "text/plain",
        ".java": "text/plain",
        ".kt": "text/plain",
        ".kts": "text/plain",
        ".swift": "text/plain",
        ".c": "text/plain",
        ".h": "text/plain",
        ".cc": "text/plain",
        ".cpp": "text/plain",
        ".cxx": "text/plain",
        ".hpp": "text/plain",
        ".hh": "text/plain",
        ".cs": "text/plain",
        ".php": "text/plain",
        ".lua": "text/plain",
        ".zig": "text/plain",
        ".nim": "text/plain",
        ".ex": "text/plain",
        ".exs": "text/plain",
        ".erl": "text/plain",
        ".hrl": "text/plain",
        ".hs": "text/plain",
        ".ml": "text/plain",
        ".mli": "text/plain",
        ".r": "text/plain",
        ".scala": "text/plain",
        ".clj": "text/plain",
        ".cljs": "text/plain",
        ".dart": "text/plain",
        ".vue": "text/plain",
        ".svelte": "text/plain",
        ".astro": "text/plain",
        ".sh": "text/plain",
        ".bash": "text/plain",
        ".zsh": "text/plain",
        ".fish": "text/plain",
        ".ps1": "text/plain",
        ".bat": "text/plain",
        ".cmd": "text/plain",
        ".mk": "text/plain",
        ".cmake": "text/plain",
        ".tf": "text/plain",
        ".hcl": "text/plain",
        ".nix": "text/plain",
        ".vim": "text/plain",
        ".el": "text/plain",
        ".pl": "text/plain",
        ".pm": "text/plain",
        ".awk": "text/plain",
        ".sed": "text/plain",
        ".tex": "text/plain",
        ".rst": "text/plain",
        ".adoc": "text/plain",
        ".org": "text/plain",
    ]

    private static let allowedImageExtensions: [String: String] = [
        ".png": "image/png",
        ".webp": "image/webp",
        ".jpg": "image/jpeg",
        ".jpeg": "image/jpeg",
        ".gif": "image/gif",
    ]
}

/// Incrementally parses `<realCwd>\n<realPath>\n<raw bytes>` from stdout chunks while
/// enforcing strict byte caps on headers, body, and stderr. Aborts early if the remote
/// stream exceeds the allowed limit so unbounded output is never buffered in memory.
final class ChatFileOutputAccumulator: @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int
    private let maxHeaderLineBytes: Int
    private let maxStderrBytes: Int
    private let onAbort: @Sendable () -> Void

    private var headerBuffer = Data()
    private var realCwd: String?
    private var realPath: String?
    private var body = Data()
    private var stderrData = Data()
    private var abortError: ChatFileError?

    init(
        maxBytes: Int,
        maxHeaderLineBytes: Int = ChatFilePolicy.maxHeaderLineBytes,
        maxStderrBytes: Int = ChatFilePolicy.maxStderrBytes,
        onAbort: @escaping @Sendable () -> Void = {}
    ) {
        self.maxBytes = maxBytes
        self.maxHeaderLineBytes = maxHeaderLineBytes
        self.maxStderrBytes = maxStderrBytes
        self.onAbort = onAbort
    }

    var earlyError: ChatFileError? {
        lock.withLock { abortError }
    }

    var stderrString: String {
        lock.withLock { String(decoding: stderrData, as: UTF8.self) }
    }

    func receive(_ chunk: ExecCommandOutput) {
        let shouldAbort = lock.withLock { () -> Bool in
            switch chunk {
            case .stderr(let buffer):
                let space = maxStderrBytes - stderrData.count
                if space > 0 {
                    stderrData.append(contentsOf: buffer.readableBytesView.prefix(space))
                }
                return false

            case .stdout(let buffer):
                if abortError != nil { return false }
                let view = buffer.readableBytesView
                var cursor = view.startIndex

                while (realCwd == nil || realPath == nil) && cursor < view.endIndex {
                    let remaining = view[cursor..<view.endIndex]
                    if let nl = remaining.firstIndex(of: 0x0A) {
                        let segmentCount = remaining.distance(from: cursor, to: nl)
                        if headerBuffer.count + segmentCount > maxHeaderLineBytes {
                            abortError = .invalidPath
                            return true
                        }
                        headerBuffer.append(contentsOf: view[cursor..<nl])
                        guard let line = String(data: headerBuffer, encoding: .utf8) else {
                            abortError = .invalidPath
                            return true
                        }
                        if realCwd == nil {
                            realCwd = line
                        } else {
                            realPath = line
                        }
                        headerBuffer.removeAll(keepingCapacity: true)
                        cursor = view.index(after: nl)
                    } else {
                        if headerBuffer.count + remaining.count > maxHeaderLineBytes {
                            abortError = .invalidPath
                            return true
                        }
                        headerBuffer.append(contentsOf: remaining)
                        return false
                    }
                }

                if cursor < view.endIndex {
                    let tail = view[cursor..<view.endIndex]
                    if body.count + tail.count > maxBytes {
                        abortError = .tooLarge(limit: maxBytes)
                        return true
                    }
                    body.append(contentsOf: tail)
                }
                return false
            }
        }
        if shouldAbort {
            onAbort()
        }
    }

    func finalize(requestedCwd: String, maxBytes: Int) throws -> ChatFileReadResult {
        let snapshot = lock.withLock {
            (abortError: abortError, realCwd: realCwd, realPath: realPath, body: body, stderr: String(decoding: stderrData, as: UTF8.self))
        }
        if let err = snapshot.abortError {
            throw err
        }
        guard let realCwd = snapshot.realCwd, let realPath = snapshot.realPath else {
            if let mapped = ChatFilePolicy.classifyRemoteStderrIfKnown(snapshot.stderr, limit: maxBytes) {
                throw mapped
            }
            throw ChatFileError.notFound
        }
        guard realPath.hasPrefix("/") else {
            throw ChatFileError.invalidPath
        }
        if !requestedCwd.isEmpty && !realCwd.hasPrefix("/") {
            throw ChatFileError.invalidCwd
        }
        guard snapshot.body.count <= maxBytes else {
            throw ChatFileError.tooLarge(limit: maxBytes)
        }
        return ChatFileReadResult(realPath: realPath, realCwd: realCwd, data: snapshot.body)
    }
}
