import Foundation
import HerdrKit
import SwiftUI
import UIKit
import UniformTypeIdentifiers

// MARK: - SwiftUI Environment Seam

private struct OpenChatFileActionKey: EnvironmentKey {
    static let defaultValue: (@MainActor (ChatFile) -> Void)? = nil
}

private struct ChatFileSourceProviderKey: EnvironmentKey {
    static let defaultValue: (@Sendable (ChatFile) -> (any ChatFileRangeSource)?)? = nil
}

private struct ChatFileWorkingDirectoryKey: EnvironmentKey {
    static let defaultValue: String? = nil
}

extension EnvironmentValues {
    /// Opens a `ChatFile` in the side panel (wired by the panel host).
    var openChatFile: (@MainActor (ChatFile) -> Void)? {
        get { self[OpenChatFileActionKey.self] }
        set { self[OpenChatFileActionKey.self] = newValue }
    }

    /// Resolves a `ChatFileRangeSource` for a `ChatFile` (wired by the active pane/client).
    var chatFileSourceProvider: (@Sendable (ChatFile) -> (any ChatFileRangeSource)?)? {
        get { self[ChatFileSourceProviderKey.self] }
        set { self[ChatFileSourceProviderKey.self] = newValue }
    }

    /// The active agent's working directory, used to apply the same path policy inline as in the side panel.
    var chatFileWorkingDirectory: String? {
        get { self[ChatFileWorkingDirectoryKey.self] }
        set { self[ChatFileWorkingDirectoryKey.self] = newValue }
    }
}

// MARK: - Per-Open Temp File Staging

/// Stages untrusted file bytes into a fresh per-open encrypted temp directory for
/// QuickLook, Save, Share, and Open-in, and cleans it up when the viewer closes.
enum ChatFileTempStore {
    private static let tempPrefix = "chat-file-viewer-"

    static func makeTempURL(filename: String) throws -> URL {
        let safeName = GramStaging.safeFileName(filename.isEmpty ? "file" : filename)
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent(tempPrefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent(safeName)
    }

    static func writeTemp(data: Data, filename: String) throws -> URL {
        let url = try makeTempURL(filename: filename)
        try data.write(to: url, options: [.atomic, .completeFileProtection])
        return url
    }

    static func discard(_ url: URL) {
        let dir = url.deletingLastPathComponent()
        if dir.lastPathComponent.hasPrefix(tempPrefix) {
            try? FileManager.default.removeItem(at: dir)
        } else {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

// MARK: - Save & Share Helpers

/// `FileDocument` wrapper for SwiftUI's `.fileExporter`, letting the user save any
/// loaded `ChatFile` (including unsupported or broken files) to Files.
struct ChatFileExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.data] }

    let data: Data

    init(data: Data) {
        self.data = data
    }

    init(configuration: ReadConfiguration) throws {
        self.data = configuration.file.regularFileContents ?? Data()
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}

/// Presents the system Share / Open-in sheet (`UIActivityViewController`) for a local file URL.
struct ChatFileShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
