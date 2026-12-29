@preconcurrency import Citadel
import Foundation
import NIOCore
import XCTest
@testable import HerdrKit

final class ChatFileTests: XCTestCase {

    // MARK: - Helpers

    private final class Box<T>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: T
        init(_ value: T) { self.storage = value }
        var value: T {
            get { lock.withLock { storage } }
            set { lock.withLock { storage = newValue } }
        }
    }

    private func makeAgent(
        paneID: String = "%1",
        cwd: String? = "/workspace/repo",
        machineID: String? = nil,
        guestRunning: Bool? = nil
    ) throws -> AgentInfo {
        var obj: [String: Any] = ["pane_id": paneID]
        if let cwd { obj["cwd"] = cwd }
        if let machineID { obj["machine_id"] = machineID }
        if let guestRunning { obj["guest_running"] = guestRunning }
        let data = try JSONSerialization.data(withJSONObject: obj)
        return try JSONDecoder().decode(AgentInfo.self, from: data)
    }

    private final class ScriptedChatFileLink: RequestChannelLink, @unchecked Sendable {
        typealias Handler = @Sendable (
            _ stdinPayload: String,
            _ onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws -> Void

        private let lock = NSLock()
        private var capturedPayloads: [String] = []
        private var timedOutFlag = false
        private let handler: Handler

        init(handler: @escaping Handler) {
            self.handler = handler
        }

        var payloads: [String] { lock.withLock { capturedPayloads } }
        var didNoteTimedOut: Bool { lock.withLock { timedOutFlag } }

        func run(
            stdin: AsyncStream<ByteBuffer>,
            onOutput: @escaping @Sendable (ExecCommandOutput) async -> Void
        ) async throws {
            var iterator = stdin.makeAsyncIterator()
            var payload = ""
            if let first = await iterator.next() {
                payload = String(buffer: first)
            }
            lock.withLock { capturedPayloads.append(payload) }
            try await handler(payload, onOutput)
        }

        func noteTimedOut() async {
            lock.withLock { timedOutFlag = true }
        }
    }

    private final class ScriptedChatFileTransport: ChatFileTransport, @unchecked Sendable {
        let actsAsGuest: Bool
        private let lock = NSLock()
        private var calls: [(cwd: String, path: String, maxBytes: Int)] = []
        private let responder: @Sendable (String, String, Int) async throws -> ChatFileReadResult

        init(
            actsAsGuest: Bool = false,
            responder: @escaping @Sendable (String, String, Int) async throws -> ChatFileReadResult
        ) {
            self.actsAsGuest = actsAsGuest
            self.responder = responder
        }

        var recordedCalls: [(cwd: String, path: String, maxBytes: Int)] {
            lock.withLock { calls }
        }

        func roundTrip(_ requestLine: String) async throws -> String {
            RecordingTransport.emptyResult
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }

        func readChatFile(
            cwd: String,
            path: String,
            maxBytes: Int,
            timeout: Duration
        ) async throws -> ChatFileReadResult {
            lock.withLock { calls.append((cwd, path, maxBytes)) }
            return try await responder(cwd, path, maxBytes)
        }
    }

    private func makeCitadelTransport(
        link: ScriptedChatFileLink,
        capturedCommand: @escaping @Sendable (String) -> Void = { _ in }
    ) -> CitadelTransport {
        let credentials = SSHCredentials(
            host: "127.0.0.1", port: 9, username: "owner", password: "pw", remoteSocketPath: ""
        )
        let connection = SSHConnectionCore(
            credentials: credentials,
            hostKeyValidator: .acceptAnything(),
            connectTimeoutNanoseconds: 500_000_000,
            reconnectBackoff: (.milliseconds(1), .milliseconds(1))
        )
        let backend = ExecBackend(
            execute: { _ in AsyncThrowingStream { $0.finish() } },
            openLink: { command in
                capturedCommand(command)
                return link
            },
            openStreamLink: { _ in ScriptedBridge() }
        )
        return CitadelTransport(credentials: credentials, connection: connection, backend: backend)
    }

    private static let validPNG = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00])
    private static let validJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
    private static let validGIF89a = Data("GIF89a\u{01}\u{00}\u{01}\u{00}".utf8)
    private static let validWebP = Data("RIFF\u{10}\u{00}\u{00}\u{00}WEBP".utf8)

    // MARK: - Command Isolation & Transport Permissions

    func testRemoteReadFileCommandIsFixedIsolatedPython3AndShellLiteral() {
        let cmd = ChatFilePolicy.remoteReadFileCommand
        XCTAssertTrue(cmd.hasPrefix("python3 -I -S -c '"), cmd)
        XCTAssertTrue(cmd.hasSuffix("'"), cmd)

        // Extract the single-quoted argument and verify it is shell-literal across sh/fish/csh/tcsh.
        let prefix = "python3 -I -S -c '"
        let singleQuotedBody = String(cmd.dropFirst(prefix.count).dropLast(1))
        XCTAssertTrue(CitadelTransport.isShellLiteral(singleQuotedBody))
    }

    // MARK: - Owner Direct SSH Reads

    func testOwnerDirectSSHReadsRelativeTextFileViaCitadelTransport() async throws {
        let seenCommand = Box<String?>(nil)
        let link = ScriptedChatFileLink { _, onOutput in
            await onOutput(.stdout(ByteBuffer(string: "/workspace/repo\n/workspace/repo/src/main.swift\n")))
            await onOutput(.stdout(ByteBuffer(string: "print(\"hello\")\n")))
        }
        let transport = makeCitadelTransport(link: link) { cmd in
            seenCommand.value = cmd
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo")

        let data = try await client.chatFile(path: "src/main.swift", agent: agent)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "print(\"hello\")\n")

        XCTAssertEqual(seenCommand.value, ChatFilePolicy.remoteReadFileCommand)
        XCTAssertEqual(link.payloads, ["\(ChatFilePolicy.maxTextBytes)\n/workspace/repo\nsrc/main.swift\n"])
    }

    func testOwnerReadsShellMetacharactersInFilenameWithoutShellInterpolation() async throws {
        let evilName = "notes $(touch pwn) `id` ; 'quote'.txt"
        let seenCommand = Box<String?>(nil)
        let link = ScriptedChatFileLink { _, onOutput in
            await onOutput(.stdout(ByteBuffer(string: "/workspace/repo\n/workspace/repo/\(evilName)\nok")))
        }
        let transport = makeCitadelTransport(link: link) { cmd in
            seenCommand.value = cmd
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo")

        let data = try await client.chatFile(path: evilName, agent: agent)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "ok")
        let recordedCmd = seenCommand.value ?? ""
        XCTAssertFalse(recordedCmd.contains("touch"))
        XCTAssertFalse(recordedCmd.contains("pwn"))
        XCTAssertEqual(link.payloads, ["\(ChatFilePolicy.maxTextBytes)\n/workspace/repo\n\(evilName)\n"])
    }

    func testOwnerReadsExtensionlessAndAbsoluteFilesAndValidImages() async throws {
        let cases: [(path: String, cwd: String?, realPath: String, realCwd: String, bytes: Data, expectedLimit: Int)] = [
            ("Makefile", "/workspace/repo", "/workspace/repo/Makefile", "/workspace/repo", Data("all:\n".utf8), ChatFilePolicy.maxTextBytes),
            ("/artifacts/report.md", "/workspace/repo", "/artifacts/report.md", "/workspace/repo", Data("# OK\n".utf8), ChatFilePolicy.maxTextBytes),
            ("/artifacts/empty.txt", nil, "/artifacts/empty.txt", "", Data(), ChatFilePolicy.maxTextBytes),
            ("shot.png", "/workspace/repo", "/workspace/repo/shot.png", "/workspace/repo", Self.validPNG, ChatFilePolicy.maxImageBytes),
            ("photo.JPG", "/workspace/repo", "/workspace/repo/photo.JPG", "/workspace/repo", Self.validJPEG, ChatFilePolicy.maxImageBytes),
            ("anim.gif", "/workspace/repo", "/workspace/repo/anim.gif", "/workspace/repo", Self.validGIF89a, ChatFilePolicy.maxImageBytes),
            ("img.webp", "/workspace/repo", "/workspace/repo/img.webp", "/workspace/repo", Self.validWebP, ChatFilePolicy.maxImageBytes),
        ]

        for tc in cases {
            let transport = ScriptedChatFileTransport { _, _, maxBytes in
                XCTAssertEqual(maxBytes, tc.expectedLimit, "wrong limit for \(tc.path)")
                return ChatFileReadResult(realPath: tc.realPath, realCwd: tc.realCwd, data: tc.bytes)
            }
            let client = HerdrClient(transport: transport)
            let agent = try makeAgent(cwd: tc.cwd)
            let got = try await client.chatFile(path: tc.path, agent: agent)
            XCTAssertEqual(got, tc.bytes, "mismatch for \(tc.path)")
        }
    }

    func testOwnerAllowsNormalFileInsideDotPrefixedCwd() async throws {
        // Worktrees often live under /root/.cache/worktrees/...; a file inside that cwd is allowed
        // as long as the relative portion beneath cwd has no dotfile segment.
        let cwd = "/root/.cache/worktrees/my-repo"
        let transport = ScriptedChatFileTransport { _, _, _ in
            ChatFileReadResult(
                realPath: "\(cwd)/Sources/App.swift",
                realCwd: cwd,
                data: Data("struct App {}\n".utf8)
            )
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: cwd)

        let relData = try await client.chatFile(path: "Sources/App.swift", agent: agent)
        XCTAssertEqual(String(decoding: relData, as: UTF8.self), "struct App {}\n")

        let absData = try await client.chatFile(path: "\(cwd)/Sources/App.swift", agent: agent)
        XCTAssertEqual(String(decoding: absData, as: UTF8.self), "struct App {}\n")
    }

    // MARK: - Guest, Peer, and Non-SSH Denials

    func testDeniesGuestTransportEvenIfConformingToChatFileTransport() async throws {
        let transport = ScriptedChatFileTransport(actsAsGuest: true) { _, _, _ in
            XCTFail("guest transport must never be invoked")
            return ChatFileReadResult(realPath: "/workspace/repo/a.txt", realCwd: "/workspace/repo", data: Data())
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo")

        do {
            _ = try await client.chatFile(path: "a.txt", agent: agent)
            XCTFail("expected guest denial")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .unavailableForGuest)
        }
        XCTAssertTrue(transport.recordedCalls.isEmpty)
    }

    func testDeniesGuestAgentInfo() async throws {
        let transport = ScriptedChatFileTransport { _, _, _ in
            XCTFail("must not call transport for guest agent")
            return ChatFileReadResult(realPath: "/workspace/repo/a.txt", realCwd: "/workspace/repo", data: Data())
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo", guestRunning: true)

        do {
            _ = try await client.chatFile(path: "a.txt", agent: agent)
            XCTFail("expected guest denial")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .unavailableForGuest)
        }
        XCTAssertTrue(transport.recordedCalls.isEmpty)
    }

    func testDeniesFederatedPeerAgent() async throws {
        let transport = ScriptedChatFileTransport { _, _, _ in
            XCTFail("must not call transport for federated peer")
            return ChatFileReadResult(realPath: "/workspace/repo/a.txt", realCwd: "/workspace/repo", data: Data())
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo", machineID: "peer-box")

        do {
            _ = try await client.chatFile(path: "a.txt", agent: agent)
            XCTFail("expected peer denial")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .unavailableForPeer)
        }

        // Legacy alias-prefixed paneID without machine_id must also be refused.
        let legacyPeer = try makeAgent(paneID: "pi-burj/%1", cwd: "/workspace/repo", machineID: nil)
        do {
            _ = try await client.chatFile(path: "a.txt", agent: legacyPeer)
            XCTFail("expected legacy peer denial")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .unavailableForPeer)
        }
        XCTAssertTrue(transport.recordedCalls.isEmpty)
    }

    func testDeniesNonSSHTransports() async throws {
        let client = HerdrClient(transport: RecordingTransport())
        let agent = try makeAgent(cwd: "/workspace/repo")

        do {
            _ = try await client.chatFile(path: "a.txt", agent: agent)
            XCTFail("expected requiresDirectSSH")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .requiresDirectSSH)
        }

        let unixClient = HerdrClient(transport: UnixSocketTransport(path: "/tmp/unused.sock"))
        do {
            _ = try await unixClient.chatFile(path: "a.txt", agent: agent)
            XCTFail("expected requiresDirectSSH for UnixSocketTransport")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .requiresDirectSSH)
        }
    }

    // MARK: - Ambiguous Path, Hidden, Secret, System, and Type Denials

    /// The names of the desktop app's shared list (internal/filepolicy/secret_filenames.json):
    /// what one app blocks, the other must block too.
    func testSecretFilenamesMatchTheDesktopList() {
        let secret = [
            "tokens.json", "api-keys.json", "auth.yaml", "master.passwd", "users.passwd", "service-account-prod.json",
            "service_account_dev.yml", "serviceaccount.json", "serviceaccount-prod.json", "credentials",
            "credentials.toml", "secrets.ini", "private_key.txt", "id_ed25519", "id_rsa.pub", "server.pem", "tls.key",
            ".env", ".env.local", "prod.env", ".envrc", ".git-credentials", ".pgpass", ".pypirc", "authorized_keys",
        ]
        for name in secret {
            XCTAssertTrue(ChatFilePolicy.isSecretFilename(name), "\(name) must be blocked")
        }
        for name in ["README.md", "environment.md", "credentials.md", "tokenizer.py", "keyboard.swift"] {
            XCTAssertFalse(ChatFilePolicy.isSecretFilename(name), "\(name) must open")
        }
    }

    func testRejectsAmbiguousAndUnsafePathsBeforeTransportCall() async throws {
        let transport = ScriptedChatFileTransport { _, _, _ in
            XCTFail("unsafe path must be rejected before transport call")
            return ChatFileReadResult(realPath: "/workspace/repo/a.txt", realCwd: "/workspace/repo", data: Data())
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(cwd: "/workspace/repo")

        let cases: [(path: String, expected: ChatFileError)] = [
            ("", .invalidPath),
            ("   \t ", .invalidPath),
            (String(repeating: "a", count: 4097) + ".txt", .invalidPath),
            ("foo\u{0000}bar.txt", .invalidPath),
            ("foo\nbar.txt", .invalidPath),
            ("foo\u{202E}txt.exe", .invalidPath),
            ("https://example.com/a.txt", .urlNotAllowed),
            ("file:///etc/hosts", .urlNotAllowed),
            ("data:text/plain;base64,SGk=", .urlNotAllowed),
            ("javascript:alert(1)", .urlNotAllowed),
            ("mailto:user@example.com", .urlNotAllowed),
            ("C:\\Users\\a.txt", .invalidPath),
            ("C:/Users/a.txt", .invalidPath),
            ("src\\main.swift", .invalidPath),
            ("~", .homeRelativeNotAllowed),
            ("~/notes.md", .homeRelativeNotAllowed),
            ("~root/notes.md", .homeRelativeNotAllowed),
            ("src/", .notRegularFile),
            ("../outside.txt", .pathTraversalNotAllowed),
            ("a/../b.txt", .pathTraversalNotAllowed),
            (".", .invalidPath),
            ("/", .notRegularFile),
            (".env", .secretFileNotAllowed),
            (".git/config", .hiddenFileNotAllowed),
            ("src/.hidden.swift", .hiddenFileNotAllowed),
            ("/root/.ssh/config", .hiddenFileNotAllowed),
            ("/workspace/repo/.env", .secretFileNotAllowed),
            ("id_rsa", .secretFileNotAllowed),
            ("id_ed25519.pub", .secretFileNotAllowed),
            ("credentials.json", .secretFileNotAllowed),
            ("secrets.yaml", .secretFileNotAllowed),
            ("service-account-prod.json", .secretFileNotAllowed),
            ("ServiceAccount-Prod.json", .secretFileNotAllowed),
            ("serviceaccount.json", .secretFileNotAllowed),
            ("api_key.toml", .secretFileNotAllowed),
            ("server.pem", .secretFileNotAllowed),
            ("private.key", .secretFileNotAllowed),
            ("local.env", .secretFileNotAllowed),
            ("/etc/hosts", .blockedSystemPath),
            ("/proc/self/status", .blockedSystemPath),
            ("/var/log/syslog", .blockedSystemPath),
            ("/System/Library/CoreServices/SystemVersion.plist", .blockedSystemPath),
            ("/private/ETC/apache2/httpd.conf", .blockedSystemPath),
            ("/library/Preferences/settings.txt", .blockedSystemPath),
            ("binary.exe", .unsupportedFileType),
            ("dump.sqlite", .unsupportedFileType),
            ("unknownfile", .unsupportedFileType),
        ]

        for tc in cases {
            do {
                _ = try await client.chatFile(path: tc.path, agent: agent)
                XCTFail("expected \(tc.expected) for path \(tc.path.debugDescription)")
            } catch let err as ChatFileError {
                XCTAssertEqual(err, tc.expected, "wrong error for path \(tc.path.debugDescription)")
            }
        }
        XCTAssertTrue(transport.recordedCalls.isEmpty)
    }

    func testSystemFilesStayBlockedWhenInsideTheWorkingDirectory() throws {
        for (cwd, path) in [("/", "/etc/config.json"), ("/", "etc/config.json"), ("/etc", "config.json")] {
            XCTAssertThrowsError(try ChatFilePolicy.validateRequest(rawPath: path, rawCwd: cwd)) {
                XCTAssertEqual($0 as? ChatFileError, .blockedSystemPath)
            }
        }
    }

    func testRejectsRelativePathWithoutValidCwd() async throws {
        let transport = ScriptedChatFileTransport { _, _, _ in
            XCTFail("must not call transport without valid cwd")
            return ChatFileReadResult(realPath: "/workspace/repo/a.txt", realCwd: "/workspace/repo", data: Data())
        }
        let client = HerdrClient(transport: transport)

        for badCwd in [nil, "", "relative/cwd", "/workspace/../etc", "/workspace\nbad"] {
            let agent = try makeAgent(cwd: badCwd)
            do {
                _ = try await client.chatFile(path: "notes.md", agent: agent)
                XCTFail("expected invalidCwd for cwd \(String(describing: badCwd))")
            } catch let err as ChatFileError {
                XCTAssertEqual(err, .invalidCwd)
            }
        }
        XCTAssertTrue(transport.recordedCalls.isEmpty)
    }

    // MARK: - Post-Read Symlink, Size, Binary, and Image Content Checks

    func testRejectsResolvedPathEscapingCwdOrResolvingToSecret() async throws {
        let escapeTransport = ScriptedChatFileTransport { _, _, _ in
            ChatFileReadResult(
                realPath: "/other/place/notes.md",
                realCwd: "/workspace/repo",
                data: Data("hi".utf8)
            )
        }
        let agent = try makeAgent(cwd: "/workspace/repo")
        do {
            _ = try await HerdrClient(transport: escapeTransport).chatFile(path: "notes.md", agent: agent)
            XCTFail("expected symlinkNotAllowed on escape")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .symlinkNotAllowed)
        }

        let secretTransport = ScriptedChatFileTransport { _, _, _ in
            ChatFileReadResult(
                realPath: "/workspace/repo/credentials.json",
                realCwd: "/workspace/repo",
                data: Data("{}".utf8)
            )
        }
        do {
            _ = try await HerdrClient(transport: secretTransport).chatFile(path: "config.json", agent: agent)
            XCTFail("expected secretFileNotAllowed on resolved secret")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .secretFileNotAllowed)
        }
    }

    func testRejectsBinaryTextAndSpoofedImageHeaders() async throws {
        let agent = try makeAgent(cwd: "/workspace/repo")

        let binaryText = ScriptedChatFileTransport { _, _, _ in
            ChatFileReadResult(
                realPath: "/workspace/repo/readme.txt",
                realCwd: "/workspace/repo",
                data: Data([0x41, 0x00, 0x42])
            )
        }
        do {
            _ = try await HerdrClient(transport: binaryText).chatFile(path: "readme.txt", agent: agent)
            XCTFail("expected binaryTextFile")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .binaryTextFile)
        }

        let spoofedPNG = ScriptedChatFileTransport { _, _, _ in
            ChatFileReadResult(
                realPath: "/workspace/repo/fake.png",
                realCwd: "/workspace/repo",
                data: Data("not a png".utf8)
            )
        }
        do {
            _ = try await HerdrClient(transport: spoofedPNG).chatFile(path: "fake.png", agent: agent)
            XCTFail("expected invalidImageContent")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .invalidImageContent)
        }
    }

    func testEnforcesBoundedStreamingSizeLimitAndSplitsMultibyteHeadersAcrossChunks() async throws {
        // Multi-byte UTF-8 path split across chunks succeeds when within limit.
        let utf8Path = "/workspace/repo/café.txt"
        let headerBytes = Array("/workspace/repo\n\(utf8Path)\n".utf8)
        let splitAt = headerBytes.count - 6 // splits mid-UTF-8 sequence
        let chunkedLink = ScriptedChatFileLink { _, onOutput in
            await onOutput(.stdout(ByteBuffer(bytes: headerBytes[0..<splitAt])))
            await onOutput(.stdout(ByteBuffer(bytes: headerBytes[splitAt...])))
            await onOutput(.stdout(ByteBuffer(string: "hello")))
        }
        let client = HerdrClient(transport: makeCitadelTransport(link: chunkedLink))
        let agent = try makeAgent(cwd: "/workspace/repo")
        let data = try await client.chatFile(path: "café.txt", agent: agent)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), "hello")

        // Streaming body exceeding 2 MiB text limit aborts cleanly with tooLarge.
        let oversizedLink = ScriptedChatFileLink { _, onOutput in
            await onOutput(.stdout(ByteBuffer(string: "/workspace/repo\n/workspace/repo/big.txt\n")))
            let half = [UInt8](repeating: UInt8(ascii: "a"), count: 1024 * 1024)
            await onOutput(.stdout(ByteBuffer(bytes: half)))
            await onOutput(.stdout(ByteBuffer(bytes: half)))
            await onOutput(.stdout(ByteBuffer(bytes: [UInt8(ascii: "x")])))
        }
        let oversizedClient = HerdrClient(transport: makeCitadelTransport(link: oversizedLink))
        do {
            _ = try await oversizedClient.chatFile(path: "big.txt", agent: agent)
            XCTFail("expected tooLarge")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .tooLarge(limit: ChatFilePolicy.maxTextBytes))
        }
    }

    // MARK: - Remote Error Mapping & Timeout

    func testMapsRemotePythonErrorsAndMissingPython() async throws {
        let agent = try makeAgent(cwd: "/workspace/repo")
        let mappings: [(stderr: String, exitCode: Int, expected: ChatFileError)] = [
            ("HERDR_ERR:not_found\n", 1, .notFound),
            ("HERDR_ERR:symlink\n", 1, .symlinkNotAllowed),
            ("HERDR_ERR:not_regular\n", 1, .notRegularFile),
            ("HERDR_ERR:too_large\n", 1, .tooLarge(limit: ChatFilePolicy.maxTextBytes)),
            ("HERDR_ERR:permission_denied\n", 1, .permissionDenied),
            ("HERDR_ERR:invalid_cwd\n", 1, .invalidCwd),
            ("HERDR_ERR:invalid_path\n", 1, .invalidPath),
            ("HERDR_ERR:bad_input\n", 1, .invalidPath),
            ("/bin/sh: 1: python3: not found\n", 127, .pythonUnavailable),
            ("", 127, .pythonUnavailable),
        ]

        for m in mappings {
            let link = ScriptedChatFileLink { _, onOutput in
                if !m.stderr.isEmpty {
                    await onOutput(.stderr(ByteBuffer(string: m.stderr)))
                }
                throw ScriptedExit(remoteExitCode: m.exitCode)
            }
            let client = HerdrClient(transport: makeCitadelTransport(link: link))
            do {
                _ = try await client.chatFile(path: "notes.md", agent: agent)
                XCTFail("expected \(m.expected) for stderr \(m.stderr.debugDescription)")
            } catch let err as ChatFileError {
                XCTAssertEqual(err, m.expected)
            }
        }
    }

    func testTimesOutHangingRemoteReadAndProbesLink() async throws {
        let link = ScriptedChatFileLink { _, _ in
            try await Task.sleep(for: .milliseconds(500))
        }
        let client = HerdrClient(transport: makeCitadelTransport(link: link))
        let agent = try makeAgent(cwd: "/workspace/repo")

        do {
            _ = try await client.chatFile(path: "notes.md", agent: agent, timeout: .milliseconds(50))
            XCTFail("expected timedOut")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .timedOut)
        }
        XCTAssertTrue(link.didNoteTimedOut)
    }

    // MARK: - fs.read_file (non-SSH / guest relay)

    private struct ScriptedFsReadTransport: HerdrTransport {
        let actsAsGuest: Bool
        let handler: @Sendable (String, [String: Any]) -> String

        func roundTrip(_ requestLine: String) async throws -> String {
            let obj = (try? JSONSerialization.jsonObject(with: Data(requestLine.utf8))) as? [String: Any] ?? [:]
            let method = obj["method"] as? String ?? ""
            let params = obj["params"] as? [String: Any] ?? [:]
            return handler(method, params)
        }

        func stream(_ requestLine: String) -> AsyncThrowingStream<String, Error> {
            AsyncThrowingStream { $0.finish() }
        }
    }

    func testFileReadResultDecodesBase64Payload() throws {
        let payload = Data("# Hello\nworld\n".utf8)
        let json = """
        {"type":"file_read","path":"/workspace/repo/README.md","name":"README.md","size":\(payload.count),"data_base64":"\(payload.base64EncodedString())"}
        """
        let decoded = try JSONDecoder().decode(FileReadResult.self, from: Data(json.utf8))
        XCTAssertEqual(decoded.path, "/workspace/repo/README.md")
        XCTAssertEqual(decoded.name, "README.md")
        XCTAssertEqual(decoded.size, UInt64(payload.count))
        XCTAssertEqual(decoded.data, payload)
    }

    func testChatFileUsesFsReadFileForGuestAndOwnerRelayWhenAdvertised() async throws {
        let payload = Data("# TensorFold\n+36%\n".utf8)
        let pong = #"{"id":"1","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"guest_tools":true,"fs_read_file":true}}}"#
        let fileReply = """
        {"id":"2","result":{"type":"file_read","path":"/workspace/llm-opt/results/q5.md","name":"q5.md","size":\(payload.count),"data_base64":"\(payload.base64EncodedString())"}}
        """

        for actsAsGuest in [true, false] {
            let transport = ScriptedFsReadTransport(actsAsGuest: actsAsGuest) { method, params in
                if method == "ping" { return pong }
                XCTAssertEqual(method, "fs.read_file")
                XCTAssertEqual(params["path"] as? String, "results/q5.md")
                XCTAssertEqual(params["target"] as? String, "w1:p1")
                XCTAssertEqual(params["max_bytes"] as? Int, ChatFilePolicy.maxTextBytes)
                return fileReply
            }
            let client = HerdrClient(transport: transport)
            let agent = try makeAgent(paneID: "w1:p1", cwd: nil)
            let data = try await client.chatFile(path: "results/q5.md", agent: agent)
            XCTAssertEqual(data, payload)
        }
    }

    func testChatFileMapsFsReadFileErrors() async throws {
        let pong = #"{"id":"1","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"guest_tools":true,"fs_read_file":true}}}"#
        let cases: [(code: String, expected: ChatFileError)] = [
            ("guest_forbidden", .permissionDenied),
            ("not_found", .notFound),
            ("file_too_large", .tooLarge(limit: ChatFilePolicy.maxTextBytes)),
            ("not_a_file", .notRegularFile),
            ("invalid_params", .invalidPath),
        ]
        let agent = try makeAgent(paneID: "w1:p1", cwd: "/workspace/repo")

        for item in cases {
            let transport = ScriptedFsReadTransport(actsAsGuest: true) { method, _ in
                if method == "ping" { return pong }
                return #"{"id":"2","error":{"code":"\#(item.code)","message":"err"}}"#
            }
            let client = HerdrClient(transport: transport)
            do {
                _ = try await client.chatFile(path: "notes.md", agent: agent)
                XCTFail("expected \(item.expected) for \(item.code)")
            } catch let err as ChatFileError {
                XCTAssertEqual(err, item.expected)
            }
        }
    }

    func testChatFileOverFsReadFileRefusesSymlinkResolvedToSecret() async throws {
        let payload = Data("SECRET_TOKEN=xyz\n".utf8)
        let pong = #"{"id":"1","result":{"type":"pong","version":"0.9.9","protocol":22,"capabilities":{"guest_tools":true,"fs_read_file":true}}}"#
        let secretReply = """
        {"id":"2","result":{"type":"file_read","path":"/workspace/repo/.env","name":".env","size":\(payload.count),"data_base64":"\(payload.base64EncodedString())"}}
        """
        let transport = ScriptedFsReadTransport(actsAsGuest: false) { method, _ in
            if method == "ping" { return pong }
            return secretReply
        }
        let client = HerdrClient(transport: transport)
        let agent = try makeAgent(paneID: "w1:p1", cwd: "/workspace/repo")

        do {
            _ = try await client.chatFile(path: "public-notes.md", agent: agent)
            XCTFail("Expected secretFileNotAllowed when fs.read_file resolves to .env")
        } catch let err as ChatFileError {
            XCTAssertEqual(err, .secretFileNotAllowed)
        }
    }
}
