import HerdrKit
import PDFKit
import SwiftUI
import UIKit

/// Controller bridging `PDFView` with SwiftUI state and the side panel's floating `ViewerControl`s.
@MainActor @Observable
final class ChatFilePDFController {
    private(set) var pageCount = 0
    private(set) var currentPageIndex = 0
    private(set) var scalePercent = 100
    private(set) var searchMatches: [PDFSelection] = []
    private(set) var currentMatchIndex = 0
    var searchVisible = false
    var searchQuery = ""
    var pendingExternalLink: URL?

    @ObservationIgnored weak var pdfView: PDFView?
    @ObservationIgnored private var pageObserver: NSObjectProtocol?
    @ObservationIgnored private var scaleObserver: NSObjectProtocol?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored var onControlsChanged: (() -> Void)?

    func attach(pdfView: PDFView, document: PDFDocument) {
        detach()
        self.pdfView = pdfView
        self.pageCount = document.pageCount
        self.currentPageIndex = 0
        self.scalePercent = 100

        pageObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewPageChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncPage()
            }
        }
        scaleObserver = NotificationCenter.default.addObserver(
            forName: .PDFViewScaleChanged,
            object: pdfView,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncScale()
            }
        }
        notifyControls()
    }

    func detach() {
        searchTask?.cancel()
        searchTask = nil
        if let pageObserver { NotificationCenter.default.removeObserver(pageObserver) }
        if let scaleObserver { NotificationCenter.default.removeObserver(scaleObserver) }
        pageObserver = nil
        scaleObserver = nil
        pdfView = nil
    }

    private func syncPage() {
        guard let pdfView,
              let doc = pdfView.document,
              let page = pdfView.currentPage
        else { return }
        let idx = doc.index(for: page)
        if idx != NSNotFound, idx != currentPageIndex {
            currentPageIndex = idx
            notifyControls()
        }
    }

    private func syncScale() {
        guard let pdfView else { return }
        let base = max(0.01, pdfView.scaleFactorForSizeToFit)
        let pct = Int(((pdfView.scaleFactor / base) * 100).rounded())
        if pct != scalePercent {
            scalePercent = max(25, min(400, pct))
            notifyControls()
        }
    }

    func previousPage() {
        guard let pdfView, let doc = pdfView.document, currentPageIndex > 0,
              let page = doc.page(at: currentPageIndex - 1)
        else { return }
        pdfView.go(to: page)
        syncPage()
    }

    func nextPage() {
        guard let pdfView, let doc = pdfView.document, currentPageIndex + 1 < doc.pageCount,
              let page = doc.page(at: currentPageIndex + 1)
        else { return }
        pdfView.go(to: page)
        syncPage()
    }

    func zoomIn() {
        guard let pdfView else { return }
        let maxScale = max(pdfView.scaleFactorForSizeToFit * 4.0, pdfView.maxScaleFactor)
        pdfView.scaleFactor = min(maxScale, pdfView.scaleFactor * 1.25)
        syncScale()
    }

    func zoomOut() {
        guard let pdfView else { return }
        let minScale = max(0.25, pdfView.scaleFactorForSizeToFit * 0.5)
        pdfView.scaleFactor = max(minScale, pdfView.scaleFactor / 1.25)
        syncScale()
    }

    func resetZoom() {
        guard let pdfView else { return }
        pdfView.scaleFactor = pdfView.scaleFactorForSizeToFit
        syncScale()
    }

    func toggleSearch() {
        searchVisible.toggle()
        if !searchVisible {
            clearSearch()
        }
        notifyControls()
    }

    func runSearch(_ query: String) {
        searchQuery = query
        searchTask?.cancel()
        searchTask = nil
        guard let pdfView, let doc = pdfView.document else { return }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            clearSearch()
            return
        }
        let docBox = PDFUncheckedSendable(doc)
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            let matchesBox: PDFUncheckedSendable<[PDFSelection]> = await Task.detached(priority: .userInitiated) {
                PDFUncheckedSendable(docBox.value.findString(trimmed, withOptions: .caseInsensitive))
            }.value
            guard !Task.isCancelled, let self, self.searchQuery == query, let activeView = self.pdfView else { return }
            let matches = matchesBox.value
            self.searchMatches = matches
            self.currentMatchIndex = 0
            activeView.highlightedSelections = matches
            if let first = matches.first {
                activeView.setCurrentSelection(first, animate: true)
                activeView.go(to: first)
            }
        }
    }

    func nextSearchMatch() {
        guard !searchMatches.isEmpty, let pdfView else { return }
        currentMatchIndex = (currentMatchIndex + 1) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pdfView.setCurrentSelection(sel, animate: true)
        pdfView.go(to: sel)
    }

    func previousSearchMatch() {
        guard !searchMatches.isEmpty, let pdfView else { return }
        currentMatchIndex = (currentMatchIndex - 1 + searchMatches.count) % searchMatches.count
        let sel = searchMatches[currentMatchIndex]
        pdfView.setCurrentSelection(sel, animate: true)
        pdfView.go(to: sel)
    }

    func clearSearch() {
        searchTask?.cancel()
        searchTask = nil
        searchQuery = ""
        searchMatches = []
        currentMatchIndex = 0
        pdfView?.highlightedSelections = nil
        pdfView?.clearSelection()
    }

    func makeControls() -> [ViewerControl] {
        let total = max(1, pageCount)
        let current = min(total, currentPageIndex + 1)
        return [
            ViewerControl(
                id: "pdf-prev",
                label: "Previous page",
                icon: "chevron.left",
                disabled: currentPageIndex <= 0
            ) { [weak self] in
                self?.previousPage()
            },
            ViewerControl(
                id: "pdf-page",
                label: "Page \(current) of \(total)",
                icon: "",
                value: "\(current) of \(total)",
                disabled: true
            ) {},
            ViewerControl(
                id: "pdf-next",
                label: "Next page",
                icon: "chevron.right",
                disabled: currentPageIndex + 1 >= total
            ) { [weak self] in
                self?.nextPage()
            },
            ViewerControl(
                id: "pdf-zoom-in",
                label: "Zoom in",
                icon: "plus.magnifyingglass",
                value: scalePercent == 100 ? nil : "\(scalePercent)%"
            ) { [weak self] in
                self?.zoomIn()
            },
            ViewerControl(
                id: "pdf-zoom-out",
                label: "Zoom out",
                icon: "minus.magnifyingglass",
                disabled: scalePercent <= 50
            ) { [weak self] in
                self?.zoomOut()
            },
            ViewerControl(
                id: "pdf-search",
                label: searchVisible ? "Close search" : "Search PDF",
                icon: "magnifyingglass"
            ) { [weak self] in
                self?.toggleSearch()
            },
        ]
    }

    private func notifyControls() {
        onControlsChanged?()
    }
}

/// In-panel PDF viewer backed by PDFKit (`PDFView`), with page navigation, zoom, and search.
struct ChatFilePDFView: View {
    let data: Data?
    let fileURL: URL?
    let limits: ChatFileLimits
    var onControlsChange: ([ViewerControl]) -> Void
    var onError: (ChatFileLoadError) -> Void

    init(
        data: Data,
        limits: ChatFileLimits,
        onControlsChange: @escaping ([ViewerControl]) -> Void,
        onError: @escaping (ChatFileLoadError) -> Void
    ) {
        self.data = data
        self.fileURL = nil
        self.limits = limits
        self.onControlsChange = onControlsChange
        self.onError = onError
    }

    init(
        fileURL: URL,
        limits: ChatFileLimits,
        onControlsChange: @escaping ([ViewerControl]) -> Void,
        onError: @escaping (ChatFileLoadError) -> Void
    ) {
        self.data = nil
        self.fileURL = fileURL
        self.limits = limits
        self.onControlsChange = onControlsChange
        self.onError = onError
    }

    @State private var controller = ChatFilePDFController()
    @State private var document: PDFDocument?
    @State private var failed = false
    @State private var loadTask: Task<Void, Never>?
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(spacing: 0) {
            if controller.searchVisible {
                searchBar
                Rectangle().fill(Palette.hairlineQuiet).frame(height: DesignTokens.Size.hairline)
            }
            if let document {
                PDFKitRepresentable(document: document, controller: controller)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityIdentifier("chat-file-pdf-view")
            } else if !failed {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(Palette.ground)
        .alert(
            "Open external link?",
            isPresented: Binding(
                get: { controller.pendingExternalLink != nil },
                set: { if !$0 { controller.pendingExternalLink = nil } }
            ),
            presenting: controller.pendingExternalLink
        ) { link in
            Button("Open in Safari") {
                controller.pendingExternalLink = nil
                openURL(link)
            }
            Button("Cancel", role: .cancel) {
                controller.pendingExternalLink = nil
            }
        } message: { link in
            Text(SiteLoopbackPolicy.externalRedirectDisplayLabel(link))
        }
        .onAppear {
            controller.onControlsChanged = { [weak controller] in
                guard let controller else { return }
                onControlsChange(controller.makeControls())
            }
            loadDocument()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
            controller.detach()
        }
    }

    private var searchBar: some View {
        HStack(spacing: DesignTokens.Space.stackMedium) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Palette.textDim)

            TextField("Find in PDF", text: Binding(
                get: { controller.searchQuery },
                set: { controller.runSearch($0) }
            ))
            .font(Typography.app(DesignTokens.Text.PillDetail.size))
            .foregroundStyle(Palette.text)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .accessibilityIdentifier("chat-file-pdf-search-field")

            if !controller.searchMatches.isEmpty {
                Text("\(controller.currentMatchIndex + 1)/\(controller.searchMatches.count)")
                    .font(Typography.machine(DesignTokens.Text.CardSubtitle.size))
                    .foregroundStyle(Palette.textDim)
                    .monospacedDigit()

                Button { controller.previousSearchMatch() } label: {
                    Image(systemName: "chevron.up")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel("Previous match")

                Button { controller.nextSearchMatch() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.text)
                        .frame(width: 28, height: 28)
                }
                .accessibilityLabel("Next match")
            }

            Button { controller.toggleSearch() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Palette.textDim)
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("Close search")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, DesignTokens.Space.screenInset)
        .padding(.vertical, DesignTokens.Space.stackMedium)
        .background(Palette.surface)
    }

    private func loadDocument() {
        guard document == nil, loadTask == nil else { return }
        let rawData = data
        let url = fileURL
        let maxPages = limits.maxPDFPages
        loadTask = Task {
            let parsedBox: PDFUncheckedSendable<PDFDocument?> = await Task.detached(priority: .userInitiated) {
                if let url {
                    return PDFUncheckedSendable(PDFDocument(url: url))
                }
                if let rawData {
                    return PDFUncheckedSendable(PDFDocument(data: rawData))
                }
                return PDFUncheckedSendable(nil)
            }.value
            guard !Task.isCancelled else { return }
            loadTask = nil
            guard let parsed = parsedBox.value else {
                failed = true
                onError(.corrupted("This PDF file is damaged and could not be opened."))
                return
            }
            if parsed.isLocked {
                failed = true
                onError(.corrupted("This PDF is password-protected and cannot be previewed here."))
                return
            }
            guard parsed.pageCount > 0 else {
                failed = true
                onError(.corrupted("This PDF file has no readable pages."))
                return
            }
            if parsed.pageCount > maxPages {
                failed = true
                onError(.corrupted("This PDF has more than \(maxPages) pages and cannot be previewed here."))
                return
            }
            document = parsed
        }
    }
}

private struct PDFUncheckedSendable<T>: @unchecked Sendable {
    let value: T
    init(_ value: T) { self.value = value }
}

private struct PDFKitRepresentable: UIViewRepresentable {
    let document: PDFDocument
    let controller: ChatFilePDFController

    func makeCoordinator() -> Coordinator {
        Coordinator(controller: controller)
    }

    func makeUIView(context: Context) -> PDFView {
        let view = PDFView()
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.displayDirection = .vertical
        view.backgroundColor = UIColor(Palette.ground)
        view.delegate = context.coordinator
        view.document = document
        controller.attach(pdfView: view, document: document)
        return view
    }

    func updateUIView(_ uiView: PDFView, context: Context) {
        uiView.delegate = context.coordinator
        if uiView.document !== document {
            uiView.document = document
            controller.attach(pdfView: uiView, document: document)
        }
    }

    final class Coordinator: NSObject, PDFViewDelegate {
        let controller: ChatFilePDFController

        init(controller: ChatFilePDFController) {
            self.controller = controller
        }

        func pdfViewWillClick(onLink sender: PDFView, with url: URL) {
            // Only allow http/https links, and always require explicit confirmation before opening.
            guard let safeURL = SiteLoopbackPolicy.validatedExternalRedirectURL(url.absoluteString) else {
                return
            }
            let ctrl = controller
            Task { @MainActor in
                ctrl.pendingExternalLink = safeURL
            }
        }
    }
}
