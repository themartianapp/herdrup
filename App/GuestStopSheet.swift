import HerdrKit
import SwiftUI

/// "Stop sharing" on a person's page: lists everything that ends, then ends all of it. An AI
/// app that only has the person's name may be the owner's own, so it ends only when ticked.
/// Whatever could not be ended is named here and the sheet stays open to try again.
struct GuestStopSheet: View {
    let client: HerdrClient
    @ObservedObject var model: GuestAccessModel
    /// As shown on the page when the sheet opened.
    let opened: Sharer
    /// An AI app with the agents it can use now, as the page shows it.
    let withLiveAgents: (SharedLink) -> SharedLink
    /// What is shared now, so that what ends is always what the sheet lists.
    private var person: Sharer {
        var person = model.sharer(name: opened.name) ?? opened
        person.updateApps(withLiveAgents)
        return person
    }

    @Environment(\.dismiss) private var dismiss
    @State private var ticked: Set<String> = []
    @State private var busy = false
    @State private var failures: [String] = []

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: DesignTokens.Space.stackLarge) {
                VStack(spacing: DesignTokens.Space.stackSmall) {
                    Text("Stop sharing with \(person.name)?")
                        .font(Typography.app(20, .bold)).foregroundStyle(Palette.text)
                        .accessibilityAddTraits(.isHeader)
                    Text(lead)
                        .font(Typography.app(13)).foregroundStyle(Palette.textDim)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, DesignTokens.Space.screenInset)

                endings

                if let error = model.linksError {
                    line("Couldn't check AI apps: \(error). Any that aren't listed here keep their access.")
                } else if let note = model.linksNote {
                    line("\(note) Any that aren't listed here keep their access.")
                }
                ForEach(model.failures) { failure in
                    line("Couldn't check \(failure.text). Anything shared there that isn't listed here stays shared.")
                }
                ForEach(failures, id: \.self) { failure in
                    FieldErrorLine(failure)
                        .padding(.horizontal, DesignTokens.Space.screenInset)
                        .accessibilityIdentifier("guest-stop-failure")
                }

                Button(failures.isEmpty ? "Stop sharing" : "Try again") {
                    Task { await stop() }
                }
                .buttonStyle(.capsule(.filled, .large, fullWidth: true, busy: busy))
                .disabled(busy)
                .padding(.horizontal, DesignTokens.Space.screenInset)
                .accessibilityIdentifier("guest-confirm-remove")
                Button(failures.isEmpty ? "Cancel" : "Close") { dismiss() }
                    .buttonStyle(.capsule(.plain, .large, fullWidth: true))
                    .disabled(busy)
                    .padding(.horizontal, DesignTokens.Space.screenInset)
                    .accessibilityIdentifier("guest-stop-cancel")
            }
            .padding(.vertical, DesignTokens.Space.screenInset + DesignTokens.Space.stackMedium)
        }
        .scrollBounceBehavior(.basedOnSize)
        .interactiveDismissDisabled(busy)
    }

    private var lead: String {
        let exception = person.untiedApps.isEmpty ? "" : ", except what you leave unticked"
        return "\(person.name) loses all of this right away\(exception), and open sessions close. "
            + "To come back, \(person.name) needs a new link."
    }

    /// In the order of the page: chats, AI apps, links.
    private var endings: some View {
        GuestStyle.card {
            ForEach(Array(person.chats.enumerated()), id: \.element.id) { index, chat in
                if index > 0 { GuestStyle.divider }
                row("Chat", GuestPeopleText.agents(chat.person, on: chat.machine),
                    GuestPeopleText.devices(chat.person))
            }
            ForEach(Array(person.apps.enumerated()), id: \.element.id) { index, app in
                if index > 0 || !person.chats.isEmpty { GuestStyle.divider }
                if app.known {
                    row(app.appName, app.detail)
                } else {
                    untiedRow(app)
                }
            }
            ForEach(Array(person.unopened.enumerated()), id: \.element.id) { index, link in
                if index > 0 || person.hasAccess { GuestStyle.divider }
                row(link.state, GuestPeopleText.link(link))
            }
        }
    }

    private func row(_ title: String, _ details: String...) -> some View {
        texts(title, details)
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("guest-stop-row")
    }

    private func untiedRow(_ app: SharedLink) -> some View {
        let checked = ticked.contains(app.id)
        return Button {
            if checked { ticked.remove(app.id) } else { ticked.insert(app.id) }
            AppHaptics.selection()
        } label: {
            HStack(spacing: DesignTokens.Space.stackLarge) {
                Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: DesignTokens.Size.check))
                    .foregroundStyle(checked ? Palette.brand : Palette.textFaint)
                texts(app.appName, [app.detail, "May be your own app. Tick it to end it too."])
            }
            .padding(.horizontal, DesignTokens.Space.screenInset)
            .padding(.vertical, DesignTokens.Space.stackLarge)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(busy)
        .accessibilityElement(children: .combine)
        .accessibilityValue(checked ? "selected" : "unselected")
        .accessibilityIdentifier("guest-stop-app-\(app.clientName)")
    }

    private func texts(_ title: String, _ details: [String]) -> some View {
        VStack(alignment: .leading, spacing: DesignTokens.Space.stackTight) {
            Text(title).font(Typography.app(15, .semibold)).foregroundStyle(Palette.text)
            ForEach(details, id: \.self) { detail in
                Text(detail).font(Typography.app(13)).foregroundStyle(Palette.textDim)
            }
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ text: String) -> some View {
        Text(text)
            .font(Typography.app(13)).foregroundStyle(Palette.waiting)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, DesignTokens.Space.screenInset)
    }

    private func stop() async {
        // The machines changed while this was open: the list confirmed may lack a part.
        guard model.allLoaded else {
            failures = ["What you share with \(person.name) is being loaded again. Nothing was stopped."]
            return
        }
        busy = true
        failures = []
        failures = await model.stop(ShareEnding.all(of: person, ticked: ticked, missed: model.missed), client: client)
        busy = false
        if failures.isEmpty { dismiss() }
    }
}
