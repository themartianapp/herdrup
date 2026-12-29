#if !os(Linux)
// Apple-only for the reason given in `ComposerUploader`.
import Observation
#endif

/// The pastes, picks and drops a composer is still copying into staging: ONE AT A TIME, in
/// the order they were added, however long each takes.
///
/// A drop can arrive while an earlier paste or photo is still loading. Each waits for the
/// one before it, and `isLoading`, which holds Send, stays true from the first `add` until
/// the last load has put its files in the draft. A load that finishes therefore never
/// opens Send while another is pending, and each one counts the attachment cap against
/// everything added before it.
///
/// SwiftUI observes `isLoading` (`Observable`, Apple platforms only: see the import).
@MainActor
public final class ComposerLoadLine {
    /// Whether any load is running or waiting for its turn.
    public var isLoading: Bool {
        #if !os(Linux)
        registrar.access(self, keyPath: \.isLoading)
        #endif
        return pending > 0
    }

    private var pending = 0
    private var last: Task<Void, Never>?

    #if !os(Linux)
    private let registrar = ObservationRegistrar()
    #endif

    /// Nonisolated so a SwiftUI view can hold one as `@State` from its initializer.
    public nonisolated init() {}

    /// Runs `load` once every load added before it has finished. `load` must put its files
    /// in the draft before it returns.
    public func add(_ load: @escaping @MainActor () async -> Void) {
        setPending(pending + 1)
        let earlier = last
        last = Task {
            await earlier?.value
            await load()
            setPending(pending - 1)
            if pending == 0 { last = nil }
        }
    }

    private func setPending(_ count: Int) {
        #if !os(Linux)
        registrar.withMutation(of: self, keyPath: \.isLoading) { pending = count }
        #else
        pending = count
        #endif
    }
}

#if !os(Linux)
extension ComposerLoadLine: Observable {}
#endif
