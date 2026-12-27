// Minimal Step 2 seam (SPEC-step2.md §3).
// The file-viewers helper owns `ChatFile` and `ChatFileViewer` and theirs wins on merge.

import HerdrKit
import SwiftUI

enum ChatFileKind: String, Codable, Equatable, Hashable, Sendable {
    case image
    case pdf
    case sheet
    case document
    case slides
    case audio
    case video
    case page
    case text
    case archive
    case other
}

struct ChatFile: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let title: String
    let path: String
    let kind: ChatFileKind
    let mime: String
    let size: Int?
    let namedAt: Int64
    let exists: Bool
    let paneId: String
    let hostId: String
}

struct ViewerControl: Identifiable {
    let id: String
    let label: String
    let icon: String
    let run: () -> Void
    var value: String? = nil
    var disabled: Bool = false
}

struct ChatFileViewer: View {
    let file: ChatFile
    @Binding var controls: [ViewerControl]
    var assetLoader: InteractivePageAssetLoader? = nil

    var body: some View {
        switch file.kind {
        case .page:
            InteractivePageView(
                file: file,
                controls: $controls,
                assetLoader: assetLoader
            )
        default:
            Text(file.title)
                .font(Typography.app(DesignTokens.Text.Empty.size))
                .foregroundStyle(Palette.textDim)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.ground)
        }
    }
}
