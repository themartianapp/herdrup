import Citadel
import Foundation
import NIOCore

/// A duplex WebSocket tunnel for ONE `site.ws.open` connection. Holds a single SSH
/// exec channel running `herdr remote-api-bridge` (placed like `GramUploadChannel`:
/// on the shared connection while it has room, `SharedFirstLink`) and exchanges
/// newline-delimited JSON frames (`SiteWSFrame`) with the daemon.
public actor SiteWSChannel: SiteWSConnection {
    public enum ChannelError: Error, Equatable, Sendable {
        case unsupported
        case closedBeforeOpen
        case closed
        case remoteError(APIError)
    }

    private struct OpenedEnvelope: Decodable {
        struct ResultBody: Decodable {
            let type: String
            let protocolName: String?
            let headers: [SiteHeader]?

            enum CodingKeys: String, CodingKey {
                case type
                case protocolName = "protocol"
                case headers
            }
        }
        let result: ResultBody
    }

    private let link: RequestChannelLink
    private let openLine: String
    private let decoder = JSONDecoder()

    public nonisolated let incoming: AsyncStream<SiteWSFrame>
    private let incomingCont: AsyncStream<SiteWSFrame>.Continuation

    private var framesCont: AsyncStream<ByteBuffer>.Continuation?
    private var runner: Task<Void, Never>?
    private var stdout = LineAccumulator()
    private var live = false

    private var openContinuation: CheckedContinuation<SiteWSOpened, Error>?
    private var openOutcome: Result<SiteWSOpened, Error>?
    private var openSettled = false

    /// Slice size matching `GramUploadChannel.maxWriteBytes` (32 KiB = one OpenSSH packet)
    /// so a large WebSocket frame cannot starve requests sharing the SSH connection.
    static let maxWriteBytes = 32 * 1024

    init(link: RequestChannelLink, openLine: String) {
        self.link = link
        self.openLine = openLine
        let (stream, cont) = AsyncStream<SiteWSFrame>.makeStream()
        self.incoming = stream
        self.incomingCont = cont
    }

    /// Opens the exec channel, writes the `site.ws.open` request line, and awaits the
    /// daemon's `site_ws_opened` handshake reply.
    public func start() async throws -> SiteWSOpened {
        guard #available(macOS 15.0, *) else { throw ChannelError.unsupported }

        let (stream, cont) = AsyncStream<ByteBuffer>.makeStream()
        framesCont = cont
        cont.yield(ByteBuffer(string: openLine + "\n"))

        runner = Task { [weak self] in
            await self?.run(stream)
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<SiteWSOpened, Error>) in
            if let outcome = openOutcome {
                continuation.resume(with: outcome)
            } else {
                openContinuation = continuation
            }
        }
    }

    /// Writes one bidirectional `SiteWSFrame` NDJSON line to the daemon.
    public func send(_ frame: SiteWSFrame) async throws {
        guard live, let framesCont else { throw ChannelError.closed }
        let line = try frame.encodeLine()
        var buffer = ByteBuffer()
        buffer.reserveCapacity(line.utf8.count + 1)
        buffer.writeString(line)
        buffer.writeInteger(UInt8(ascii: "\n"))
        for slice in Self.slices(of: buffer) {
            framesCont.yield(slice)
        }
    }

    /// Closes the duplex channel and ends the `incoming` stream. Idempotent.
    public func close() async {
        markDead()
        runner?.cancel()
        runner = nil
    }

    // MARK: - Internals

    static func slices(of buffer: ByteBuffer) -> [ByteBuffer] {
        var rest = buffer
        var out: [ByteBuffer] = []
        out.reserveCapacity(rest.readableBytes / maxWriteBytes + 1)
        while let slice = rest.readSlice(length: min(maxWriteBytes, rest.readableBytes)), slice.readableBytes > 0 {
            out.append(slice)
        }
        return out
    }

    private func run(_ frameStream: AsyncStream<ByteBuffer>) async {
        do {
            try await link.run(stdin: frameStream) { [weak self] chunk in
                await self?.receive(chunk)
            }
        } catch {
            // Channel failed to open or dropped mid-stream.
        }
        settleOpen(.failure(ChannelError.closedBeforeOpen))
        markDead()
    }

    private func receive(_ chunk: ExecCommandOutput) {
        guard case .stdout(let bytes) = chunk else { return }
        for line in stdout.append(bytes) {
            handleLine(line)
        }
    }

    /// Decodes one stdout line from the daemon. Internal so unit tests can drive the
    /// handshake and frame flow without an SSH connection.
    func handleLine(_ line: String) {
        let data = Data(line.utf8)

        if !openSettled {
            if let err = try? decoder.decode(ErrorEnvelope.self, from: data) {
                settleOpen(.failure(ChannelError.remoteError(err.error)))
                markDead()
                return
            }
            if let opened = try? decoder.decode(OpenedEnvelope.self, from: data),
               opened.result.type == "site_ws_opened" {
                live = true
                settleOpen(.success(SiteWSOpened(
                    protocolName: opened.result.protocolName,
                    headers: opened.result.headers ?? []
                )))
                return
            }
            settleOpen(.failure(ChannelError.closedBeforeOpen))
            markDead()
            return
        }

        guard let frame = SiteWSFrame.decodeLine(line) else { return }
        incomingCont.yield(frame)
        if case .error = frame {
            markDead()
        }
    }

    private func settleOpen(_ result: Result<SiteWSOpened, Error>) {
        guard !openSettled else { return }
        openSettled = true
        if let continuation = openContinuation {
            openContinuation = nil
            continuation.resume(with: result)
        } else {
            openOutcome = result
        }
    }

    private func markDead() {
        live = false
        framesCont?.finish()
        framesCont = nil
        incomingCont.finish()
    }
}
