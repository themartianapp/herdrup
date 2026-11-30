import SwiftUI

/// An error line standing on its own (desktop `.form-error`), for a field or a form that is not
/// wrapped in `FormField`: a small `died` dot and the message in `text` ink, never red words.
/// VoiceOver reads it as one element and hears it announced when it appears or changes.
struct FieldErrorLine: View {
    let message: String
    var textScale: CGFloat = 1

    init(_ message: String, textScale: CGFloat = 1) {
        self.message = message
        self.textScale = textScale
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
        .onAppear { AccessibilityNotification.Announcement(message).post() }
        .onChange(of: message) { _, newMessage in AccessibilityNotification.Announcement(newMessage).post() }
    }
}
