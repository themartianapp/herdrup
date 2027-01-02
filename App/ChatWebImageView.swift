import HerdrKit
import ImageIO
import Observation
import SwiftUI
import UIKit

/// Whether a finger or its momentum moves the chat. Only a view that reads `isActive` in its body
/// is drawn again when it changes.
@MainActor
@Observable
final class ChatScrolling {
    var isActive = false
}

/// The chat around a web picture: whether its page is the one on screen and has landed at its
/// end, and how to hold the text being read still when something above it changes height, which
/// works only while the reader is not scrolling.
struct ChatReading {
    let isActive: Bool
    let scrolling: ChatScrolling
    let moved: @MainActor (Double) -> Void
}

private struct ChatReadingKey: EnvironmentKey {
    static let defaultValue: ChatReading? = nil
}

private struct ChatReplyIsGrowingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var chatReading: ChatReading? {
        get { self[ChatReadingKey.self] }
        set { self[ChatReadingKey.self] = newValue }
    }

    /// The agent may still be writing this reply: a tag in it can turn out to be code.
    var chatReplyIsGrowing: Bool {
        get { self[ChatReplyIsGrowingKey.self] }
        set { self[ChatReplyIsGrowingKey.self] = newValue }
    }
}

/// The web pictures of the chat, in memory only: each address is fetched once for everyone who
/// shows it, at most three at a time, and a fetch nobody shows any more is cancelled. Cleared
/// with `ChatReplyImageStore.invalidate()`.
enum ChatWebImageStore {
    final class Picture: Sendable {
        let image: UIImage
        let data: Data
        let mime: String

        init(image: UIImage, data: Data, mime: String) {
            self.image = image
            self.data = data
            self.mime = mime
        }
    }

    private final class Flight: @unchecked Sendable {
        let task: Task<Picture, Error>
        /// Guarded by `lock`.
        var waiters: Set<UUID> = []

        init(task: Task<Picture, Error>) { self.task = task }
    }

    /// A small file can expand to a very large bitmap: more pixels than this are not decoded.
    private static let maxPixels = 50_000_000
    private static let slots = AsyncSlots(limit: 3)
    private static let lock = NSLock()
    private static var flights: [URL: Flight] = [:]
    private static var failures: [URL: ChatWebImage.Failure] = [:]
    private static let pictures: NSCache<NSURL, Picture> = {
        let cache = NSCache<NSURL, Picture>()
        cache.totalCostLimit = 64 * 1024 * 1024
        return cache
    }()

    static func picture(_ address: ChatWebImage.Address) -> Picture? {
        pictures.object(forKey: address.url as NSURL)
    }

    static func failure(_ address: ChatWebImage.Address) -> ChatWebImage.Failure? {
        lock.withLock { failures[address.url] }
    }

    /// Forgets that `address` failed, so it is fetched again.
    static func retry(_ address: ChatWebImage.Address) {
        lock.withLock { failures[address.url] = nil }
    }

    /// The picture at `address`, joining a fetch already on its way.
    static func load(_ address: ChatWebImage.Address) async throws -> Picture {
        let waiter = UUID()
        let flight = join(address, waiter: waiter)
        return try await withTaskCancellationHandler {
            defer { leave(flight, address: address, waiter: waiter) }
            return try await flight.task.value
        } onCancel: {
            leave(flight, address: address, waiter: waiter)
        }
    }

    static func invalidate() {
        lock.withLock {
            for flight in flights.values { flight.task.cancel() }
            flights.removeAll()
            failures.removeAll()
            pictures.removeAllObjects()
        }
    }

    /// Writes `picture` to a temporary file for the full-screen viewer, which shares a file.
    static func file(_ picture: Picture) async throws -> URL {
        let name = "image." + picture.mime.dropFirst("image/".count)
        return try GramPreviewRouter.preview(data: picture.data, name: name, mime: picture.mime, cachedAt: nil).fileURL
    }

    private static func join(_ address: ChatWebImage.Address, waiter: UUID) -> Flight {
        lock.withLock {
            let flight = flights[address.url] ?? Flight(task: Task { try await fetch(address) })
            flight.waiters.insert(waiter)
            flights[address.url] = flight
            return flight
        }
    }

    private static func leave(_ flight: Flight, address: ChatWebImage.Address, waiter: UUID) {
        lock.withLock {
            flight.waiters.remove(waiter)
            guard flight.waiters.isEmpty else { return }
            if flights[address.url] === flight { flights[address.url] = nil }
            flight.task.cancel()
        }
    }

    private static func fetch(_ address: ChatWebImage.Address) async throws -> Picture {
        try await slots.acquire()
        defer { slots.release() }
        if let known = picture(address) { return known }
        if let failure = failure(address) { throw failure }
        do {
            let loaded = try await ChatWebImage.load(address, protocolClasses: protocolClasses)
            let picture = Picture(image: try await decode(loaded.data), data: loaded.data, mime: loaded.mime)
            let bitmap = picture.image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            try lock.withLock {
                try Task.checkCancellation()
                pictures.setObject(picture, forKey: address.url as NSURL, cost: bitmap + picture.data.count)
            }
            return picture
        } catch let failure as ChatWebImage.Failure {
            lock.withLock { if !Task.isCancelled { failures[address.url] = failure } }
            throw failure
        }
    }

    private static func decode(_ data: Data) async throws -> UIImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int, width > 0, height > 0
        else { throw ChatWebImage.Failure.notPicture }
        guard width <= maxPixels / height else { throw ChatWebImage.Failure.tooLarge }
        guard let image = await ChatReplyImageStore.decodeOffMain(data) else { throw ChatWebImage.Failure.notPicture }
        return image
    }

    /// The screenshot mocks answer for the web themselves and never reach the network.
    private static var protocolClasses: [AnyClass]? {
        #if DEBUG
        if ScreenshotMock.mode != nil { return [MockWebImageURLProtocol.self] }
        #endif
        return nil
    }
}

/// A picture from the web in an assistant reply (`ChatMarkdownBlock.webImage`), in the frame of a
/// local reply image. It loads once it is on screen in a finished reply; until then, and when it
/// cannot be shown, a neutral card names the site it comes from.
struct ChatWebImageView: View {
    let address: ChatWebImage.Address
    let alt: String

    var body: some View {
        // A reply that changed its address in place shows nothing of the one before.
        ChatWebImageContent(address: address, alt: alt).id(address)
    }
}

private struct ChatWebImageContent: View {
    let address: ChatWebImage.Address
    let alt: String

    @Environment(\.chatReading) private var reading
    @Environment(\.chatReplyIsGrowing) private var isGrowing
    @Environment(\.chatComposerCover) private var composerCover
    @Environment(\.chatTextScale) private var textScale

    @State private var picture: ChatWebImageStore.Picture?
    @State private var failure: ChatWebImage.Failure?
    /// What came back, until it may take the placeholder's place.
    @State private var loaded: Result<ChatWebImageStore.Picture, ChatWebImage.Failure>?
    @State private var onScreen = false
    @State private var attempt = 0
    @State private var opened: OpenedPicture?
    @State private var openFailure: String?

    private struct LoadKey: Equatable {
        let wanted: Bool
        let attempt: Int
    }

    private struct OpenedPicture: Identifiable {
        let id = UUID()
        let file: URL
    }

    /// What is already known shows at once: a row that is built again never falls back to the
    /// placeholder.
    init(address: ChatWebImage.Address, alt: String) {
        self.address = address
        self.alt = alt
        _picture = State(initialValue: ChatWebImageStore.picture(address))
        _failure = State(initialValue: ChatWebImageStore.failure(address))
    }

    private var source: String { "Image from \(address.host)" }

    var body: some View {
        let wanted = onScreen && reading?.isActive == true && !isGrowing && picture == nil && failure == nil
        // The chat's place cannot be held while the reader scrolls, so a card changes its height
        // only after that. `loaded` comes first: no other picture watches the scrolling.
        let settled = loaded != nil && wanted && reading?.scrolling.isActive == false
        Group {
            if let picture {
                ChatReplyImageView.imageCard(
                    image: picture.image, name: "image from \(address.host)", alt: alt, textScale: textScale,
                    identifier: "chat-web-image"
                ) { open(picture) }
            } else if let failure {
                failureCard(failure)
            } else {
                placeholder
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .modifier(AgentFoldPlaceModifier(place: { proxy in
            .picture(height: Double(proxy.size.height),
                     minY: Double(proxy.frame(in: .named(ChatView.scrollSpace)).minY))
        }, moved: { shift in
            if shift != 0 { reading?.moved(shift) }
        }))
        .onGeometryChange(for: Bool.self) { [composerCover] proxy in
            proxy.showsInChat(space: ChatView.scrollSpace, composerCover: Double(composerCover))
        } action: { onScreen = $0 }
        .task(id: LoadKey(wanted: wanted, attempt: attempt)) {
            if wanted, loaded == nil { await load() }
        }
        .onChange(of: settled) { _, settled in
            guard settled, let loaded else { return }
            switch loaded {
            case .success(let picture): self.picture = picture
            case .failure(let failure): self.failure = failure
            }
            self.loaded = nil
        }
        .fullScreenCover(item: $opened) { opened in
            ChatImageViewer(items: [.local(id: address.url.absoluteString, url: opened.file,
                                           name: alt.isEmpty ? source : alt)], initialIndex: 0)
                .onDisappear { GramPreviewRouter.discard(opened.file) }
        }
        .alert("Can't open this picture", isPresented: $openFailure.isPresent()) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(openFailure ?? "")
        }
        .coversChat(opened != nil || openFailure != nil)
    }

    private func load() async {
        do {
            loaded = .success(try await ChatWebImageStore.load(address))
        } catch let error as ChatWebImage.Failure where !Task.isCancelled {
            loaded = .failure(error)
        } catch {
            // Cancelled: it loads when it is on screen again.
        }
    }

    private func open(_ picture: ChatWebImageStore.Picture) {
        Task {
            do {
                opened = OpenedPicture(file: try await ChatWebImageStore.file(picture))
            } catch {
                openFailure = error.localizedDescription
            }
        }
    }

    private var placeholder: some View {
        VStack(spacing: DesignTokens.Space.stackSmall) {
            Image(systemName: "photo")
                .font(.system(size: DesignTokens.Size.icon * textScale, weight: .regular))
                .foregroundStyle(Palette.textFaint)
                .accessibilityHidden(true)
            names
        }
        .multilineTextAlignment(.center)
        .modifier(CardFrame(alignment: .center, border: Palette.hairlineQuiet))
        .accessibilityElement(children: .combine)
        .accessibilityValue("Loading")
        .accessibilityIdentifier("chat-web-image-loading")
    }

    private func failureCard(_ failure: ChatWebImage.Failure) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackSmall) {
            names
            Text(failure.message)
                .font(Typography.app(13 * textScale))
                .foregroundStyle(Palette.textDim)
                .fixedSize(horizontal: false, vertical: true)
            Link(destination: address.url) {
                Text(verbatim: address.url.absoluteString)
                    .font(Typography.app(13 * textScale))
                    .foregroundStyle(Palette.working)
                    .underline()
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityIdentifier("chat-web-image-link")
            Button("Try again") {
                ChatWebImageStore.retry(address)
                self.failure = nil
                attempt += 1
            }
            .buttonStyle(.capsule(.secondary, .compact, textScale: textScale))
            .accessibilityIdentifier("chat-web-image-retry")
        }
        .modifier(CardFrame(alignment: .leading, border: Palette.hairline))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("chat-web-image-failed")
    }

    /// The alt text, and the site's whole host: cut short it could pass for another site.
    @ViewBuilder private var names: some View {
        if !alt.isEmpty {
            Text(alt)
                .font(Typography.app(13 * textScale))
                .foregroundStyle(Palette.textDim)
                .lineLimit(2)
        }
        Text(verbatim: source)
            .font(Typography.app(12 * textScale))
            .foregroundStyle(Palette.textFaint)
            .fixedSize(horizontal: false, vertical: true)
    }

    private struct CardFrame: ViewModifier {
        let alignment: Alignment
        let border: Color

        func body(content: Content) -> some View {
            content
                .padding(.horizontal, DesignTokens.Space.stackLarge)
                .padding(.vertical, DesignTokens.Space.stackMedium)
                .frame(maxWidth: .infinity, minHeight: ChatReplyImageView.loadingHeight, alignment: alignment)
                .background(Palette.surface, in: ChatReplyImageView.shape)
                .overlay(ChatReplyImageView.shape.strokeBorder(border, lineWidth: DesignTokens.Size.hairline))
        }
    }
}
