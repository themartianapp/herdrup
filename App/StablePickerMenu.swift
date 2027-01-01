import SwiftUI
import UIKit

// A tap-to-open choice menu (a menu Picker) that nothing rebuilds while it is open.
//
// SwiftUI's `Menu` has the fault StableContextMenu.swift describes for `.contextMenu`: each
// pass of the view holding it pushes a new UIMenu, with new actions, into the open menu. A tap
// landing on an item during the push is dropped: the item lights up, nothing is chosen and the
// menu stays open. Settings' "An agent finishes" menu dropped taps this way on CI (16 of 62
// macserve jobs in Nov-Dec 2026), and the test's next tap on the picker's spot hit the open
// menu's Off row.
//
// So the menu belongs to UIKit. A clear `UIButton` over the SwiftUI label opens it as its
// primary action. Its one `UIMenu`, set when the button is made, holds a single uncached
// deferred element, which builds the items from the model's current choices each time the
// menu opens. Nothing replaces the menu while it is up. SwiftUI passes only refresh the model.

/// A menu Picker drawn by `label`: a tap opens `choices` with the current one checked, and a
/// chosen item writes `selection`. The current choice is the one `selection` holds, or
/// `fallback` when it holds none of them (an unset or unknown stored setting). A caller whose
/// choices cover every value its binding can hold (an exhaustive enum) passes no fallback.
/// The current choice's label is both the button's accessibility value and the text `label`
/// gets, so what the row reads and what the menu checks can't disagree. The button carries the
/// accessibility element: `title`, the value and `identifier`, as
/// `.accessibilityLabel/Value/Identifier` on a `Menu`. `label` is told the current choice's
/// label and whether the button is pressed.
struct StablePickerMenu<Value: Hashable, Label: View>: View {
    let title: String
    let identifier: String
    let selection: Binding<Value>
    let choices: [(label: String, value: Value)]
    let fallback: Value?
    let label: (_ value: String, _ pressed: Bool) -> Label

    /// Kept for the view's life: the button holds only this, so a redraw never touches its menu.
    @State private var model = StablePickerMenuModel()
    @State private var pressed = false
    /// A disabled picker does not open, as with `Menu`.
    @Environment(\.isEnabled) private var isEnabled

    init(_ title: String, identifier: String, selection: Binding<Value>,
         choices: [(label: String, value: Value)], fallback: Value? = nil,
         @ViewBuilder label: @escaping (_ value: String, _ pressed: Bool) -> Label) {
        self.title = title
        self.identifier = identifier
        self.selection = selection
        self.choices = choices
        self.fallback = fallback
        self.label = label
    }

    /// The choice `selection` holds, or `fallback` when it holds none of them (nil without one).
    private static func current(_ choices: [(label: String, value: Value)], _ selection: Value,
                                fallback: Value?) -> Value? {
        choices.contains { $0.value == selection } ? selection : fallback
    }

    var body: some View {
        // Plain stores the menu reads when it opens; nothing observes them, so they draw nothing.
        // The closures capture only values and bindings, never `self`: `self` holds `_model`, so
        // a closure over it would make the model keep itself, and the view's state, alive after
        // the picker leaves the screen (herdrup#1045).
        model.actions = { [choices, selection, fallback] in
            let current = Self.current(choices, selection.wrappedValue, fallback: fallback)
            return choices.map { choice in
                UIAction(title: choice.label, state: choice.value == current ? .on : .off) { _ in
                    selection.wrappedValue = choice.value
                }
            }
        }
        model.setPressed = { [pressed = $pressed] in pressed.wrappedValue = $0 }
        let current = Self.current(choices, selection.wrappedValue, fallback: fallback)
        let value = choices.first { $0.value == current }?.label ?? ""
        return label(value, pressed)
            .accessibilityHidden(true)
            .overlay {
                StablePickerMenuButton(model: model, title: title, value: value, identifier: identifier,
                                       isEnabled: isEnabled)
            }
    }
}

/// A ⋯ menu of actions drawn by `label`, built from `items` each time it opens and never
/// rebuilt while open. Besides the dropped taps described above, a rebuild replaces the menu's
/// whole list and so puts it back at its top: at the largest text sizes the agent page's menu is
/// longer than the screen, and its lower entries could not be reached by scrolling.
/// The button carries the accessibility element: `title`, `value` and `identifier`.
struct StableActionsMenu<Label: View>: View {
    let title: String
    let identifier: String
    let value: String?
    let items: @MainActor () -> [UIMenuElement]
    let label: (_ pressed: Bool) -> Label

    @State private var model = StablePickerMenuModel()
    @State private var pressed = false
    @Environment(\.isEnabled) private var isEnabled

    init(title: String, identifier: String, value: String? = nil,
         items: @escaping @MainActor () -> [UIMenuElement],
         @ViewBuilder label: @escaping (_ pressed: Bool) -> Label) {
        self.title = title
        self.identifier = identifier
        self.value = value
        self.items = items
        self.label = label
    }

    var body: some View {
        // As in `StablePickerMenu`: nothing observes the model, and no closure captures `self`.
        model.actions = items
        model.setPressed = { [pressed = $pressed] in pressed.wrappedValue = $0 }
        return label(pressed)
            .accessibilityHidden(true)
            .overlay {
                StablePickerMenuButton(model: model, title: title, value: value, identifier: identifier,
                                       isEnabled: isEnabled)
            }
    }
}

extension UIAction {
    /// One entry of a `StableActionsMenu`.
    @MainActor
    static func entry(_ title: String, systemImage: String, identifier: String? = nil,
                      attributes: UIMenuElement.Attributes = [],
                      action: @escaping () -> Void) -> UIAction {
        var image = UIImage(systemName: systemImage)
        // Red title, icon in the label colour: as `StableMenuItem` draws a destructive item.
        if attributes.contains(.destructive) {
            image = image?.withTintColor(.label, renderingMode: .alwaysOriginal)
        }
        let entry = UIAction(title: title, image: image, attributes: attributes) { _ in action() }
        entry.accessibilityIdentifier = identifier
        return entry
    }
}

/// What a `StablePickerMenu` or `StableActionsMenu` offers. Its view stores this on every
/// SwiftUI update, and the menu reads it when it opens.
@MainActor
private final class StablePickerMenuModel {
    /// The open menu's items, built once per presentation from the current choices.
    var actions: @MainActor () -> [UIMenuElement] = { [] }
    /// The label's pressed look follows the button's highlight.
    var setPressed: (Bool) -> Void = { _ in }
}

/// The clear button over the label. Its menu is set once, when it is made; updates set only
/// whether it is enabled and its accessibility text.
private struct StablePickerMenuButton: UIViewRepresentable {
    let model: StablePickerMenuModel
    let title: String
    let value: String?
    let identifier: String
    let isEnabled: Bool

    func makeUIView(context: Context) -> StablePickerMenuButtonView {
        StablePickerMenuButtonView(model: model)
    }

    func updateUIView(_ button: StablePickerMenuButtonView, context: Context) {
        button.isEnabled = isEnabled
        button.accessibilityLabel = title
        button.accessibilityValue = value
        button.accessibilityIdentifier = identifier
    }

    /// Exactly the label's frame, which the overlay proposes.
    func sizeThatFits(_ proposal: ProposedViewSize, uiView: StablePickerMenuButtonView,
                      context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: .zero)
    }
}

private final class StablePickerMenuButtonView: UIButton {
    let model: StablePickerMenuModel

    init(model: StablePickerMenuModel) {
        self.model = model
        super.init(frame: .zero)
        showsMenuAsPrimaryAction = true
        // Uncached: asked again at every opening, never while the menu is up.
        menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak self] completion in
            MainActor.assumeIsolated { completion(self?.model.actions() ?? []) }
        }])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    override var isHighlighted: Bool {
        didSet { if isHighlighted != oldValue { model.setPressed(isHighlighted) } }
    }
}
