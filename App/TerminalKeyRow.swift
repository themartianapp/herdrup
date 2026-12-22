import SwiftUI

/// The horizontal terminal quick-key row (`esc`, `space`, arrows, `end`/top/latest,
/// `tab`/`S-Tab`, `ctrl`/`^P`/`^C`, with Return pinned on the trailing edge).
///
/// Shared by the full-screen agent terminal view and the chat side-panel terminal so both
/// keep one layout, one cap style, and one set of keys.
struct TerminalKeyRow: View {
    @Binding var ctrlArmed: Bool
    var isInputEnabled: Bool = true
    var isJumpToLatestEnabled: Bool = true
    var leadingPadding: CGFloat = 24
    var trailingPadding: CGFloat = 16
    var containerIdentifier: String? = nil
    let onKey: (String) -> Void
    let onRawSequence: (String) -> Void
    let onJumpToLatest: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let row = HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                controlKeys
            }
            // Keys fade out just before the pinned Return instead of sliding under it.
            .mask(
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: 16)
                }
            )
            // The submit affordance rawKeys needs — typing never submits, so Return is the
            // deliberate second action. Highlighted, and pinned so it never scrolls away.
            keyCap(image: "ComposerKeyEnter", key: "Enter", primary: true)
                .padding(.trailing, trailingPadding)
        }
        if let containerIdentifier {
            row
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier(containerIdentifier)
        } else {
            row
        }
    }

    private var controlKeys: some View {
        HStack(spacing: 8) {
            keyCap(label: "esc", key: "Escape")
            keyCap(label: "space", key: "Space", minWidth: 84)
            ComposerKeyGroup {
                keyCap(image: "ComposerKeyLeft", key: "Left", grouped: true)
                ComposerKeyDivider()
                keyCap(image: "ComposerKeyUp", key: "Up", grouped: true)
                ComposerKeyDivider()
                keyCap(image: "ComposerKeyDown", key: "Down", grouped: true)
                ComposerKeyDivider()
                keyCap(image: "ComposerKeyRight", key: "Right", grouped: true)
            }
            // End (end-of-line cursor) + the two scroll jumps for a mouse-mode agent
            // like Claude Code: Ctrl+Home = jump to TOP, Ctrl+End = jump to BOTTOM
            // (and re-enable auto-follow). ESC[1;5H / ESC[1;5F are the xterm Ctrl+Home
            // / Ctrl+End sequences Claude Code's readline keymap honors (End alone is a
            // cursor key there, not a scroll — hence the two Ctrl jumps for scrolling).
            ComposerKeyGroup {
                keyCap(label: "end", key: "End", grouped: true)
                ComposerKeyDivider()
                rawCap(label: "Jump to top", image: "ComposerKeyTop", sequence: "\u{1b}[1;5H", grouped: true)
                ComposerKeyDivider()
                // Jump to the newest output. Routed through the pane rather than a raw
                // byte sequence, so a plain shell scrolls its own scrollback while a
                // mouse-mode agent gets Ctrl+End. Deliberately NOT disabled on
                // `sending || pendingPrefill` like the keycaps: this is local view
                // navigation, not input to the agent.
                Button {
                    AppHaptics.impact(.light)
                    onJumpToLatest()
                } label: {
                    ComposerQuickKeyLabel(text: "Jump to latest output", imageName: "ComposerKeyLatest",
                                          grouped: true)
                }
                .buttonStyle(ComposerQuickKeyButtonStyle())
                .disabled(!isJumpToLatestEnabled)
                .accessibilityLabel(Text("Jump to latest output"))
            }
            ComposerKeyGroup {
                keyCap(label: "tab", key: "Tab", grouped: true)
                ComposerKeyDivider()
                // Shift+Tab (CBT / back-tab, ESC[Z) — cycles Claude-Code modes. A
                // raw escape sequence, not a named key: delivered verbatim to the PTY.
                rawCap(label: "S-Tab", sequence: "\u{1b}[Z", grouped: true)
            }
            ComposerKeyGroup {
                // Sticky Ctrl: arm, then the next typed char becomes its control byte.
                ctrlCap
                ComposerKeyDivider()
                // ^P (previous prompt/history) — a one-tap control sequence for
                // navigating OMP's prompt history without first arming Ctrl.
                rawCap(label: "^P", sequence: "\u{10}", grouped: true)
                ComposerKeyDivider()
                // ^C (interrupt) — the common one-tap case; a raw control byte.
                rawCap(label: "^C", sequence: "\u{03}", grouped: true)
            }
        }
        .padding(.leading, leadingPadding).padding(.trailing, 12).padding(.vertical, 8)
    }

    private func keyCap(label: String? = nil, image: String? = nil, key: String, primary: Bool = false,
                        grouped: Bool = false, minWidth: CGFloat = 44) -> some View {
        Button {
            AppHaptics.impact(.light)
            ctrlArmed = false
            onKey(key)
        } label: {
            ComposerQuickKeyLabel(text: label ?? key, imageName: image, primary: primary,
                                  grouped: grouped, minWidth: minWidth)
        }
        .buttonStyle(ComposerQuickKeyButtonStyle())
        .disabled(!isInputEnabled)
        .accessibilityLabel(Text(key))
    }

    /// A cap that sends a raw byte SEQUENCE (a control byte or an escape sequence)
    /// straight to the PTY via `pane.send_text` — for keys herdr's named allow-list
    /// does not cover (Shift+Tab = `ESC[Z`, `^C` = `\u{03}`).
    private func rawCap(label: String, image: String? = nil, sequence: String, grouped: Bool = false) -> some View {
        Button {
            AppHaptics.impact(.light)
            ctrlArmed = false
            onRawSequence(sequence)
        } label: {
            ComposerQuickKeyLabel(text: label, imageName: image, grouped: grouped)
        }
        .buttonStyle(ComposerQuickKeyButtonStyle())
        .disabled(!isInputEnabled)
        .accessibilityLabel(Text(label))
    }

    /// One-shot Ctrl for direct terminal input (and the reply field in the Terminal tab).
    /// Tapping twice cancels without sending input.
    private var ctrlCap: some View {
        Button {
            AppHaptics.selection()
            withAnimation(AppMotion.snappy(reduceMotion: reduceMotion)) {
                ctrlArmed.toggle()
            }
        } label: {
            ComposerQuickKeyLabel(text: "ctrl", armed: ctrlArmed, grouped: true)
        }
        .buttonStyle(ComposerQuickKeyButtonStyle())
        .disabled(!isInputEnabled)
        .accessibilityLabel(Text(ctrlArmed ? "control armed" : "control"))
        .accessibilityIdentifier("terminal-ctrl")
    }
}
