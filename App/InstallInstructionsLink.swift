import SwiftUI

/// The shared primary action that opens the fork's install instructions on GitHub.
/// One source of truth for the URL and the button styling.
struct InstallInstructionsLink: View {
    static let url = URL(string: "https://github.com/jerryfane/herdr")!

    /// Button label. The no-herdr screen, where a copy-paste command already sits above,
    /// says "Full install instructions".
    var label: String = "Install instructions"

    var body: some View {
        Link(destination: Self.url) {
            HStack(spacing: 6) {
                Text(label)
                Image(systemName: "arrow.up.right").font(.system(size: 12, weight: .semibold))
            }
            // A link, so the capsule's look on its label (`Link` takes no button style).
            .modifier(CapsuleLook(variant: .filled, size: .large, fullWidth: true))
        }
    }
}
