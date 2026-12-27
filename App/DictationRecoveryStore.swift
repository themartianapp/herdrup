import HerdrKit
import SwiftUI
import UniformTypeIdentifiers

/// Audio belongs to the app session, not a particular pane or network request. Never retain
/// credentials, agent context or draft text here. Only an explicit Files export writes audio.
@MainActor
final class DictationRecoveryStore: ObservableObject {
    static let shared = DictationRecoveryStore()

    struct Clip: Identifiable {
        let id = UUID()
        let date = Date()
        let wav: Data
        let sampleCount: Int
        /// The recording ran into its limit, so the speech may go on past the audio.
        let hitLimit: Bool
    }

    struct RecoveredText: Identifiable {
        let id: UUID
        let date: Date
        let text: String
        let hitLimit: Bool
    }

    @Published private(set) var clips: [Clip] = []
    @Published private(set) var recovered: [RecoveredText] = []
    @Published private(set) var uploading: Set<UUID> = []
    // Eight full-length clips cost about 31 MB. Never evict older speech to make room.
    var hasRoom: Bool { clips.count < 8 }

    func keep(_ samples: [Int16], hitLimit: Bool) -> Clip? {
        // A bump on the mic is not an unfinished upload. Never let accidental taps
        // exhaust recovery capacity; the composer can still export the short audio.
        guard samples.count >= VoiceWAVEncoder.minSampleCount else { return nil }
        let clip = Clip(wav: VoiceWAVEncoder.encodePCM16LE(samples), sampleCount: samples.count, hitLimit: hitLimit)
        clips.insert(clip, at: 0)
        return clip
    }

    func clip(_ id: UUID) -> Clip? { clips.first { $0.id == id } }

    func begin(_ id: UUID) -> Bool {
        guard clip(id) != nil, !uploading.contains(id) else { return false }
        uploading.insert(id)
        return true
    }

    /// A successful upload can never be retried or charged again. Keep the text, not
    /// the audio, until a composer accepts it or the user dismisses it in Settings.
    func finish(_ id: UUID, transcript: String? = nil) {
        guard uploading.remove(id) != nil, let transcript, let clip = clip(id) else { return }
        recovered.insert(RecoveredText(id: id, date: clip.date, text: transcript, hitLimit: clip.hitLimit), at: 0)
        clips.removeAll { $0.id == id }
    }

    func discardCommand(_ id: UUID) {
        uploading.remove(id)
        discard(id)
    }

    func discard(_ id: UUID) {
        guard !uploading.contains(id) else { return }
        if let index = recovered.firstIndex(where: { $0.id == id }) { recovered.remove(at: index) }
        if let index = clips.firstIndex(where: { $0.id == id }) { clips.remove(at: index) }
    }
}

#if DEBUG
extension DictationRecoveryStore {
    /// UITestReset: kept clips and recovered text live only in memory, so a relaunch has none.
    func resetForUITest() {
        clips = []
        recovered = []
        uploading = []
    }
}
#endif

struct DictationAudioDocument: FileDocument {
    static let readableContentTypes: [UTType] = [.wav]
    let data: Data
    init(_ data: Data) { self.data = data }
    init(configuration: ReadConfiguration) throws {
        guard let data = configuration.file.regularFileContents else { throw CocoaError(.fileReadCorruptFile) }
        self.data = data
    }
    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Shared by the composer alert and Voice settings. Cancelling or failing an export is
/// non-destructive; a successful export also leaves Retry available in the app.
struct DictationExporter: ViewModifier {
    @Binding var document: DictationAudioDocument?
    @State private var failed = false

    func body(content: Content) -> some View {
        content.fileExporter(isPresented: Binding(get: { document != nil }, set: { if !$0 { document = nil } }),
                             document: document, contentType: .wav, defaultFilename: "Dictation.wav") { result in
            if case .failure = result { failed = true }
        }
        .alert("Couldn't save audio", isPresented: $failed) {
            Button("OK", role: .cancel) {}
        } message: { Text("Your recording is still available in Settings → Voice until you quit the app.") }
    }
}

struct UnfinishedDictations: View {
    @ObservedObject private var store = DictationRecoveryStore.shared
    @StateObject private var dictator = SpeechDictator()
    @State private var document: DictationAudioDocument?
    @State private var deleting: UUID?
    @State private var selected: UUID?

    var body: some View {
        if !store.clips.isEmpty || !store.recovered.isEmpty {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackMedium) {
                Text("Unfinished dictations").foregroundStyle(Palette.text)
                Text("Kept in memory until you quit. Save audio to keep a copy. Retry sends the recording to OpenRouter for text only. It never runs a command or sends a message.")
                    .foregroundStyle(Palette.textDim)
                ForEach(store.recovered) { item in
                    Divider()
                    Text(item.date, style: .time).foregroundStyle(Palette.textDim)
                    Text(item.text).textSelection(.enabled)
                    if item.hitLimit { Text(SpeechDictator.limitNote).foregroundStyle(Palette.textDim) }
                    HStack {
                        Button("Copy text") { UIPasteboard.general.string = item.text }
                        Spacer()
                        Button("Done") { store.discard(item.id) }
                    }
                }
                ForEach(store.clips) { clip in
                    Divider()
                    HStack {
                        Text(clip.date, style: .time)
                        Text("· \(max(1, clip.sampleCount / VoiceWAVEncoder.sampleRate))s")
                        Spacer()
                        if store.uploading.contains(clip.id) {
                            ProgressView()
                        } else {
                            Button("Retry") {
                                selected = clip.id
                                dictator.retry(clip.id)
                            }.disabled(dictator.isBusy)
                            Button("Save audio") { document = DictationAudioDocument(clip.wav) }
                            Button { deleting = clip.id } label: { Image(systemName: "trash") }
                                .accessibilityLabel("Delete recording")
                        }
                    }
                    if selected == clip.id, !dictator.isBusy, let note = dictator.note {
                        Text(note).foregroundStyle(Palette.textDim)
                    }
                }
            }
            .font(Typography.app(DesignTokens.Text.CardSubtitle.size))
            .buttonStyle(.borderless)
            .padding(DesignTokens.Space.screenInset)
            .settingsGroup()
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.top, DesignTokens.Space.stackMedium)
            .modifier(DictationExporter(document: $document))
            .confirmationDialog("Delete recording?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible, presenting: deleting) { id in
                Button("Delete recording", role: .destructive) { store.discard(id) }
            }
            .onDisappear { dictator.cancel() }
        }
    }
}
