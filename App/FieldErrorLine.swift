import SwiftUI

/// An error line standing on its own (desktop `.form-error`), for a field or a form that is not
/// wrapped in `FormField`: a small `died` dot and the message in `text` ink, never red words.
/// VoiceOver reads it as one element and hears it announced when it appears or changes, unless
/// its owner speaks the message itself (`announces: false`): GramView's manual refresh shows one
/// failure in two places and announces it once.
struct FieldErrorLine: View {
    let message: String
    var textScale: CGFloat = 1
    var announces = true

    init(_ message: String, textScale: CGFloat = 1, announces: Bool = true) {
        self.message = message
        self.textScale = textScale
        self.announces = announces
    }

    var body: some View {
        HStack(spacing: DesignTokens.Space.stackSmall) {
            StatusDot(.died)
            Text(message)
                .foregroundStyle(Palette.text)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .font(Typography.app(DesignTokens.Text.PillDetail.size * textScale, DesignTokens.Text.PillDetail.weight))
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isStaticText)
        .onAppear { if announces { AccessibilityNotification.Announcement(message).post() } }
        .onChange(of: message) { _, newMessage in
            if announces { AccessibilityNotification.Announcement(newMessage).post() }
        }
    }
}
