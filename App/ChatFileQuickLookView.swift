import HerdrKit
import QuickLook
import SwiftUI
import UIKit

/// Embedded in-panel QuickLook viewer (`QLPreviewController`) for Office documents
/// (`.docx`, `.doc`, `.rtf`, `.odt`, `.pages`, `.pptx`, `.ppt`, `.odp`, `.key`,
/// `.xlsx`, `.xls`, `.ods`, `.numbers`).
struct ChatFileQuickLookView: View {
    let url: URL
    let file: ChatFile
    var onControlsChange: ([ViewerControl]) -> Void
    var onUnsupported: ((String) -> Void)? = nil

    @State private var canPreview = true

    var body: some View {
        Group {
            if canPreview {
                EmbeddedQuickLookController(url: url, title: file.title)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("chat-file-quicklook-view")
            } else {
                VStack(spacing: DesignTokens.Space.stackLarge) {
                    Image(systemName: file.kind.symbolName)
                        .font(.system(size: 32, weight: .medium))
                        .foregroundStyle(Palette.textDim)
                    Text("This \(file.kind.displayLabel.lowercased()) cannot be previewed inline on this device.")
                        .font(Typography.app(DesignTokens.Text.Empty.size))
                        .foregroundStyle(Palette.textDim)
                        .multilineTextAlignment(.center)
                }
                .padding(DesignTokens.Space.screenInset)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.ground)
        .onAppear {
            let supported = QLPreviewController.canPreview(url as NSURL)
            canPreview = supported
            onControlsChange([])
            if !supported {
                onUnsupported?("This \(file.kind.displayLabel.lowercased()) cannot be previewed inline on this device.")
            }
        }
    }
}

private struct EmbeddedQuickLookController: UIViewControllerRepresentable {
    let url: URL
    let title: String

    func makeCoordinator() -> Coordinator {
        Coordinator(url: url, title: title)
    }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        controller.currentPreviewItemIndex = 0
        return controller
    }

    func updateUIViewController(_ uiViewController: QLPreviewController, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            context.coordinator.title = title
            uiViewController.reloadData()
        }
    }

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        var url: URL
        var title: String

        init(url: URL, title: String) {
            self.url = url
            self.title = title
        }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int {
            1
        }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> any QLPreviewItem {
            PreviewItem(url: url, title: title)
        }
    }

    private final class PreviewItem: NSObject, QLPreviewItem {
        let previewItemURL: URL?
        let previewItemTitle: String?

        init(url: URL, title: String) {
            self.previewItemURL = url
            self.previewItemTitle = title
        }
    }
}
