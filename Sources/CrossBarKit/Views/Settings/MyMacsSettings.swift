import AppKit
import CrossBarLink
import SwiftUI

/// The user's Macs in Settings → Devices, the same on each of them. The others are connected to one, the hub.
struct MyMacsSettings: View {
    let openURL: (URL) -> Void

    /// One Mac of the list.
    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let isOwn: Bool
        let isHub: Bool
        var isOnline = true
        var lastSeenAt: Int?
    }

    private enum Question: Equatable {
        case remove(LinkDevice)
        case disconnect
        case moveHub(Row)
    }

    @Environment(AppContainer.self) private var container
    @State private var question: Question?
    @State private var renaming: String?
    @State private var typedName = ""

    private var link: LinkStore { container.link }

    var body: some View {
        Section {
            ForEach(rows) { row in
                if renaming == row.id { nameField(row) } else { macRow(row) }
            }
            if link.isAddingMac { adding } else { addButton }
        } header: {
            Text("My Macs")
        } footer: {
            SectionNotes { notes }
        }
        .confirmationDialog(
            title, isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }),
            titleVisibility: .visible, presenting: question
        ) { question in
            switch question {
            case .remove(let device): Button("Remove", role: .destructive) { link.remove(device) }
            case .disconnect: Button("Disconnect", role: .destructive) { link.disconnect() }
            case .moveHub(let row): Button("Use as Hub") { link.moveHub(to: row.id) }
            }
        } message: { question in
            switch question {
            case .remove, .disconnect: Text("It will need a new link to connect again.")
            case .moveHub: Text("The limit history is copied to it, and your Macs connect to it from then on. If you use agentsmeter, its address changes and your devices have to connect again.")
            }
        }
        .onChange(of: container.popover.popoverShown) { _, shown in
            if !shown { (question, renaming) = (nil, nil) }
        }
        .onDisappear { link.dismissMacsNote() }
    }

    private var title: String {
        switch question {
        case .remove(let device): "Remove \(device.name)?"
        case .disconnect: "Disconnect from \(link.mainMacName ?? "")?"
        case .moveHub(let row): "Use \(row.name) as the hub?"
        case nil: ""
        }
    }

    // MARK: The list

    private var rows: [Row] {
        let hub = link.hubID
        let own = Row(id: link.ownID ?? "", name: link.ownName, isOwn: true, isHub: hub != nil && hub == link.ownID)
        var others = link.otherMacs.map {
            Row(id: $0.id, name: $0.name, isOwn: false, isHub: $0.id == hub, isOnline: $0.isOnline, lastSeenAt: $0.lastSeenAt)
        }
        // What is known before anything was reported.
        if let hub, hub != link.ownID, !others.contains(where: { $0.id == hub }) {
            others.insert(Row(id: hub, name: link.mainMacName ?? "", isOwn: false, isHub: true, isOnline: false), at: 0)
        }
        if link.mainMacName == nil, link.servesMacs {
            for device in link.connectedMacs where !others.contains(where: { $0.id == device.mac }) {
                others.append(Row(id: device.mac ?? device.id, name: device.name, isOwn: false, isHub: false, isOnline: false, lastSeenAt: device.lastSeenAt))
            }
        }
        return [own] + others
    }

    private func macRow(_ row: Row) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "laptopcomputer")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.name).lineLimit(1).truncationMode(.middle)
                TimelineView(.periodic(from: .now, by: 60)) { context in
                    Text(Self.status(row, hub: link.mainMacStatus, now: context.date))
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 0)
            Menu {
                Button("Rename…") { (typedName, renaming) = (row.name, row.id) }
                    .disabled(!row.isOwn && !link.canManageMacs)
                if !row.isHub, link.hubID != nil {
                    Button("Use as Hub…") { question = .moveHub(row) }
                        .disabled(!link.canManageMacs || !row.isOnline || isMovingHub)
                }
                if row.isOwn, link.mainMacName != nil {
                    Divider()
                    Button("Disconnect…") { question = .disconnect }
                } else if let device = link.connectedMacs.first(where: { $0.mac == row.id }), link.mainMacName == nil {
                    Divider()
                    Button("Remove…") { question = .remove(device) }
                }
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Options for \(row.name)")
        }
    }

    /// Such as "This Mac · Hub".
    static func status(_ row: Row, hub status: MainMacLink.Status?, now: Date) -> String {
        var parts: [String] = []
        if row.isOwn { parts.append("This Mac") }
        if row.isHub { parts.append("Hub") }
        if !row.isOwn {
            if row.isOnline {
                parts.append("Connected")
            } else if row.isHub, status == .connecting || status == .moved {
                parts.append("Connecting…")
            } else if let time = row.lastSeenAt {
                parts.append("Last seen \(DevicesSettings.ago(time, now: now))")
            } else {
                parts.append("Not connected")
            }
        }
        return parts.joined(separator: " · ")
    }

    private var isMovingHub: Bool { link.hubMove.map { $0.problem == nil } ?? false }

    private func nameField(_ row: Row) -> some View {
        HStack {
            TextField("Name", text: $typedName)
                .labelsHidden()
                .onSubmit { save(row) }
            Button("Cancel") { renaming = nil }
            Button("Save") { save(row) }
                .buttonStyle(.borderedProminent)
                .disabled(typedName.allSatisfy(\.isWhitespace))
        }
    }

    private func save(_ row: Row) {
        link.rename(row.id, to: typedName)
        renaming = nil
    }

    // MARK: Adding one

    private var addButton: some View {
        Button("Add Mac…") { link.addMac() }
            .disabled(link.mainMacName != nil && !link.canManageMacs || isMovingHub)
    }

    @ViewBuilder
    private var adding: some View {
        if let invitation = link.macInvitation {
            InvitationRows(invitation: invitation)
        } else if link.mainMacName == nil, link.problem == nil {
            LinkAddressRow(use: .macs, link: link, openURL: openURL)
        }
        if link.hubID == nil {
            @Bindable var link = link
            HStack {
                TextField("Link", text: $link.typedLink, prompt: Text("Or paste a link from another Mac"))
                    .labelsHidden()
                    .disabled(link.isConnecting)
                    .onSubmit(connect)
                if link.isConnecting { MotionAwareProgressView(controlSize: .small) }
                Button("Connect", action: connect)
                    .disabled(link.typedLink.isEmpty || link.isConnecting)
            }
        }
        HStack {
            Spacer()
            Button("Cancel") { link.cancelAddingMac() }
                .disabled(link.isConnecting)
        }
    }

    private func connect() { Task { await link.connect() } }

    // MARK: Notes

    @ViewBuilder
    private var notes: some View {
        if let move = link.hubMove {
            let name = rows.first { $0.id == move.to }?.name ?? "the other Mac"
            if let problem = move.problem {
                SettingsNote("The hub couldn't be moved to \(name). \(problem)")
            } else {
                HStack(spacing: 6) {
                    MotionAwareProgressView(controlSize: .mini)
                    SettingsNote("Moving the hub to \(name)…", isInfo: true)
                }
            }
        }
        if let main = link.mainMacName, let problem = Self.problem(link.mainMacStatus, main: main) { SettingsNote(problem) }
        if link.servesMacs, !link.servesPhone { ServerProblemNote(link: link) }
        if let failure = link.connectFailure ?? link.macsFailure ?? endedText { SettingsNote(failure) }
        if let added = link.addedMac ?? connectedText { SettingsNote("\(added) connected.", isInfo: true) }
        if !link.isAddingMac, link.hubID != nil, link.hubID == link.ownID {
            SettingsNote("Your other Macs see each other while CrossBar is open on this one.", isInfo: true)
        }
    }

    static func problem(_ status: MainMacLink.Status?, main: String) -> String? {
        switch status {
        case .connecting, .connected, .moved, nil: nil
        case .unreachable: "Can't reach \(main). Make sure CrossBar is open on it and both Macs use Tailscale."
        case .removed: "This Mac was removed from \(main). Disconnect, then connect again with a new link."
        case .off: "\(main) isn't the hub any more. Disconnect, then connect again with a new link."
        case .otherVersion: "The Macs have different versions of CrossBar. Update it on both."
        }
    }

    private var endedText: String? {
        guard link.endedGuest == .mac else { return nil }
        return switch link.ended {
        case .expired: "The link expired."
        case .locked: "A wrong code was entered too many times. Create a new link."
        case .used, .cancelled, nil: nil
        }
    }

    private var connectedText: String? {
        guard link.endedGuest == .mac, link.ended == .used else { return nil }
        return link.connectedMacs.max { $0.createdAt < $1.createdAt }?.name
    }
}

/// The link that connects one Mac.
private struct InvitationRows: View {
    let invitation: LinkStore.MacInvitation

    @Environment(\.concealsAccountNames) private var concealsNames

    var body: some View {
        LabeledContent {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(invitation.link, forType: .string)
            }
        } label: {
            if concealsNames {
                HiddenMark()
            } else {
                Text(invitation.link)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            Text("On the other Mac, click Add Mac and paste this link.")
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(PairingCodeView.remaining(until: invitation.expiresAt, now: context.date)).monospacedDigit()
            }
        }
    }
}
