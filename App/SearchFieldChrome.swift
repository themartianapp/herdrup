import SwiftUI

extension View {
    /// The search field's look (desktop `.search-field`), one for every search box: a
    /// `surfaceRaised` fill at `Radius.group`, a `brand` edge while `focused`, else the
    /// hairline (`outlined`) or no edge. The caller lays out the magnifier, the text and a
    /// Clear button that shows only once there is text, and clears on Esc
    /// (`clearsOnEscape(_:)`).
    func searchFieldChrome(focused: Bool, outlined: Bool = true) -> some View {
        modifier(SearchFieldChrome(focused: focused, outlined: outlined))
    }

    /// Esc (a hardware keyboard) empties a search field's text; an empty field lets Esc pass on.
    func clearsOnEscape(_ text: Binding<String>) -> some View {
        onKeyPress(.escape) {
            guard !text.wrappedValue.isEmpty else { return .ignored }
            text.wrappedValue = ""
            return .handled
        }
    }
}

private struct SearchFieldChrome: ViewModifier {
    let focused: Bool
    let outlined: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: DesignTokens.Radius.group, style: .continuous)
        content
            .background(shape.fill(Palette.surfaceRaised))
            .overlay(shape.strokeBorder(focused ? Palette.brand : outlined ? Palette.hairline : Color.clear,
                                        lineWidth: DesignTokens.Size.hairline))
            .animation(AppMotion.fade(reduceMotion: reduceMotion), value: focused)
    }
}
