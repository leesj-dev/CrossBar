import AppKit
import CrossBarLink
import SwiftUI

/// The other Macs in Settings → Devices. One Mac is the main one, which the others connect to with a link from it.
struct OtherMacsSettings: View {
    let openURL: (URL) -> Void

    @Environment(AppContainer.self) private var container
    @State private var removing: LinkDevice?
    @State private var isDisconnecting = false

    private var link: LinkStore { container.link }

    var body: some View {
        Section {
            if let main = link.mainMacName {
                connected(to: main)
            } else {
                mainMac
            }
        } header: {
            Text("Other Macs")
        } footer: {
            SectionNotes { notes }
        }
        .confirmationDialog(
            removing.map { "Remove \($0.name)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { link.remove(device) }
        } message: { _ in
            Text("It will need a new link to connect again.")
        }
        .confirmationDialog(
            "Disconnect from \(link.mainMacName ?? "")?", isPresented: $isDisconnecting, titleVisibility: .visible
        ) {
            Button("Disconnect", role: .destructive) { link.disconnect() }
        } message: {
            Text("This Mac will need a new link to connect again.")
        }
        .onChange(of: container.popover.popoverShown) { _, shown in
            if !shown { (removing, isDisconnecting) = (nil, false) }
        }
    }

    // MARK: Connected to another Mac

    private func connected(to main: String) -> some View {
        LabeledContent {
            Button("Disconnect…") { isDisconnecting = true }
        } label: {
            if link.mainMacStatus == .connecting {
                Text("Connecting to \(main)…")
            } else if link.mainMacStatus == .connected {
                Text("Connected to \(main)")
            } else {
                Text("Not connected to \(main)")
            }
        }
    }

    static func problem(_ status: MainMacLink.Status?, main: String) -> String? {
        switch status {
        case .connecting, .connected, nil: nil
        case .unreachable: "Can't reach \(main). Make sure CrossBar is open on it and both Macs use Tailscale."
        case .removed: "This Mac was removed from \(main). Disconnect, then connect again with a new link."
        case .off: "\(main) doesn't let other Macs connect now. You can turn this on in Settings > Devices there."
        case .otherVersion: "The Macs have different versions of CrossBar. Update it on both."
        }
    }

    // MARK: The main Mac

    @ViewBuilder
    private var mainMac: some View {
        @Bindable var link = link
        Toggle(isOn: $link.servesMacs) {
            SettingsTitle("Let Other Macs Connect", info: "See and change the accounts of all your Macs on each of them, over Tailscale.")
        }
        .disabled(link.isConnecting)
        if link.servesMacs {
            if link.problem == nil { invitation }
            ForEach(link.connectedMacs, content: row)
        } else if link.isEnteringLink {
            TextField("Link", text: $link.typedLink, prompt: Text(verbatim: "https://…"))
                .disabled(link.isConnecting)
                .onSubmit(connect)
            HStack {
                if link.isConnecting { MotionAwareProgressView(controlSize: .small) }
                Spacer()
                Button("Cancel") { link.isEnteringLink = false }
                Button("Connect", action: connect)
                    .buttonStyle(.borderedProminent)
                    .disabled(link.typedLink.isEmpty)
            }
            .disabled(link.isConnecting)
        } else {
            Button("Connect to Another Mac…") { link.isEnteringLink = true }
        }
    }

    private func connect() { Task { await link.connect() } }

    @ViewBuilder
    private var invitation: some View {
        if case .working = link.address {
            if let code = link.code, code.guest == .mac, let text = link.pairingLink {
                InvitationRows(link: text, code: code) { link.cancelCode() }
            } else {
                Button("Add Mac…") { link.createCode(for: .mac) }
            }
        } else if !link.servesPhone {
            // The phone page says the same above.
            LinkAddressRow(use: .macs, link: link, openURL: openURL)
        }
    }

    private func row(_ device: LinkDevice) -> some View {
        let mac = link.otherMacs.first { $0.id == device.mac }
        return LabeledContent {
            Button("Remove…") { removing = device }
                .accessibilityLabel("Remove \(device.name)")
        } label: {
            Text(device.name)
            TimelineView(.periodic(from: .now, by: 60)) { context in
                Text(mac?.isOnline == true ? "Connected" : "Last seen \(DevicesSettings.ago(mac?.lastSeenAt ?? device.lastSeenAt, now: context.date))")
            }
        }
    }

    // MARK: Notes

    @ViewBuilder
    private var notes: some View {
        if let main = link.mainMacName {
            if let problem = Self.problem(link.mainMacStatus, main: main) { SettingsNote(problem) }
        } else if link.servesMacs {
            if !link.servesPhone { ServerProblemNote(link: link) }
            if link.endedGuest == .mac, let ended = endedText { SettingsNote(ended, isInfo: link.ended == .used) }
            SettingsNote("Other Macs see each other while CrossBar is open on this one.", isInfo: true)
        } else if let failure = link.connectFailure {
            SettingsNote(failure)
        } else if link.isEnteringLink {
            SettingsNote("On the other Mac, turn on Let Other Macs Connect here, then click Add Mac to get a link.", isInfo: true)
        }
    }

    private var endedText: String? {
        switch link.ended {
        case .used: link.connectedMacs.max { $0.createdAt < $1.createdAt }.map { "\($0.name) connected." }
        case .expired: "The link expired."
        case .locked: "A wrong code was entered too many times. Create a new link."
        case .cancelled, nil: nil
        }
    }
}

/// The link that connects one Mac.
private struct InvitationRows: View {
    let link: String
    let code: LinkStore.PairingCode
    let cancel: () -> Void

    @Environment(\.concealsAccountNames) private var concealsNames

    var body: some View {
        LabeledContent {
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(link, forType: .string)
            }
        } label: {
            if concealsNames {
                HiddenMark()
            } else {
                Text(link)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        LabeledContent {
            Button("Cancel", action: cancel)
        } label: {
            Text("On the other Mac, click Connect to Another Mac and paste this link.")
                .fixedSize(horizontal: false, vertical: true)
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(PairingCodeView.remaining(until: code.expiresAt, now: context.date)).monospacedDigit()
            }
        }
    }
}
