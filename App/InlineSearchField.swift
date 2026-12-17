import SwiftUI

/// The inline search field used by the terminal pane header and the Gram header.
///
/// One component rather than two look-alikes: the two surfaces search different things
/// (the terminal walks matches in a scrollback, Gram filters a list) but they are the
/// same control to the reader — a magnifier in the header that becomes a field, and
/// gives the header back when dismissed. Keeping them literally the same view is what
/// stops them drifting into two slightly different search boxes.
///
/// Match navigation is OPTIONAL. Passing `matches` plus the two step closures gives the
/// terminal's "3/17" counter and chevrons; omitting them gives Gram's plain filter, with
/// no dead chevrons to explain.
struct InlineSearchField: View {
    let placeholder: String
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    /// `(index, total, capped)` for a walk-the-matches search; nil for a filter. `capped`
    /// means more matches exist than `total`: the counter reads "3/500+".
    var matches: (index: Int, total: Int, capped: Bool)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    /// Identifier prefix so each host's controls are addressable in UI tests.
    var identifierPrefix: String
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var hasMatches: Bool { (matches?.total ?? 0) > 0 }

    var body: some View {
        HStack(spacing: 6) {
            TextField(placeholder, text: $text, prompt: Text(placeholder).foregroundColor(Palette.textDim))
                .textFieldStyle(.plain)
                .font(Typography.app(14))
                .foregroundStyle(Palette.text)
                .tint(Palette.brand)
                .focused(focus)
                .clearsOnEscape($text)
                .submitLabel(.search)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .accessibilityIdentifier("\(identifierPrefix)-field")
                .onSubmit { onNext?() }

            if let matches {
                // Only a match-walking search reports a count. A filter's "how many" is
                // the list itself, and a "0 results" chip above a visibly empty list is
                // the same fact twice.
                if matches.total > 0 {
                    Text("\(matches.index)/\(matches.total)\(matches.capped ? "+" : "")")
                        .font(Typography.machine(11))
                        .foregroundStyle(Palette.textFaint)
                        .monospacedDigit()
                        .contentTransition(AppMotion.numericText(reduceMotion: reduceMotion))
                        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: matches.index)
                        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: matches.total)
                        .accessibilityIdentifier("\(identifierPrefix)-count")
                        .accessibilityLabel(matches.capped
                            ? "Match \(matches.index) of \(matches.total) or more matches"
                            : "\(matches.index)/\(matches.total)")
                } else if !text.isEmpty {
                    Text("none")
                        .font(Typography.machine(11))
                        .foregroundStyle(Palette.textFaint)
                        .transition(AppMotion.opacityTransition)
                        .accessibilityIdentifier("\(identifierPrefix)-count")
                }
            }

            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 14))
                        .foregroundStyle(Palette.textFaint)
                }
                .buttonStyle(.plain)
                .transition(AppMotion.iconSwapTransition(reduceMotion: reduceMotion))
                .accessibilityIdentifier("\(identifierPrefix)-clear")
                .accessibilityLabel("Clear search")
            }

            if let onPrevious {
                stepButton("chevron.up", label: "Previous match",
                           identifier: "\(identifierPrefix)-previous", action: onPrevious)
            }
            if let onNext {
                stepButton("chevron.down", label: "Next match",
                           identifier: "\(identifierPrefix)-next", action: onNext)
            }
        }
        .animation(AppMotion.snappy(reduceMotion: reduceMotion), value: text.isEmpty)
        .padding(.horizontal, DesignTokens.Space.stackLarge)
        .padding(.vertical, 6)
        .searchFieldChrome(focused: focus.wrappedValue)
    }

    private func stepButton(_ symbol: String, label: String,
                            identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // The glyph alone hit-tested at 14 x 8.5 pt; the target is the slot around it.
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(hasMatches ? Palette.textDim : Palette.textFaint)
                .frame(width: 22, height: 28)
                .contentShape(Rectangle())
        }
        .disabled(!hasMatches)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(label)
    }
}

/// The magnifier that opens one. Separate from the field so a header can place it
/// among its other icons without inheriting the field's layout.
struct InlineSearchToggle: View {
    let isOpen: Bool
    let identifier: String
    /// The tap target. A `.frame` applied OUTSIDE a Button lays it out larger but does not
    /// widen what it hit-tests, so a toggle inside a header capsule passes its slot here.
    /// nil keeps the bare glyph (the iPad search row and the pre-#358 terminal header).
    var target: CGSize? = nil
    /// Sized as a `SectionTopBar` control (`sectionBarSlot`) instead of `target`.
    var inSectionBar = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            let glyph = Image(systemName: "magnifyingglass")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(
                    inSectionBar
                        ? (isOpen ? Palette.brand : Palette.text)
                        : (isOpen ? Palette.text : Palette.textDim)
                )
            if inSectionBar {
                glyph.sectionBarSlot()
            } else {
                glyph
                    .frame(width: target?.width, height: target?.height)
                    .contentShape(Rectangle())
            }
        }
        .buttonStyle(.barIcon)
        .hoverEffect(.highlight)
        .accessibilityIdentifier(identifier)
        .accessibilityLabel(isOpen ? "Close search" : "Search")
        .help(isOpen ? "Close search" : "Search")
    }
}
