import AppKit
import CrossBarLink
import SwiftUI

/// Settings → Devices: the phone page, the phones that use it, and the limit history.
struct DevicesSettings: View {
    let openURL: (URL) -> Void

    @Environment(AppContainer.self) private var container
    @State private var removing: LinkDevice?

    private var link: LinkStore { container.link }

    var body: some View {
        phonePage
        if !link.devices.isEmpty { phones }
        limitHistory
    }

    // MARK: Phone page

    @ViewBuilder
    private var phonePage: some View {
        @Bindable var link = link
        Section {
            Toggle(isOn: $link.servesPhone) {
                SettingsTitle("Phone Page", info: "See limits and change accounts from your phone, over Tailscale.")
            }
            if link.servesPhone, link.problem == nil {
                PhoneAddressRow(address: link.address, link: link, openURL: openURL)
                if case .working = link.address { addPhone }
            }
        } header: {
            Text("Phone Page")
        } footer: {
            SectionNotes {
                if link.servesPhone { ServerProblemNote(link: link) }
                if let ended = endedText { SettingsNote(ended, isInfo: link.ended == .used) }
                if !container.launchAtLogin.isEnabled {
                    SettingsNote("The phone page works while CrossBar is open. Turn on Launch at Login to keep it available.", isInfo: true)
                }
            }
        }
        .onAppear { link.lookAgain() }
        .onDisappear { link.dismissEnded() }
    }

    @ViewBuilder
    private var addPhone: some View {
        if let code = link.code {
            PairingCodeView(code: code, qrText: link.pairingLink) { link.cancelCode() }
        } else if link.isAddingPhone {
            NewCodeRows(link: link)
        } else {
            Button("Add Phone…") { link.isAddingPhone = true }
        }
    }

    private var endedText: String? {
        switch link.ended {
        case .used: link.devices.max { $0.createdAt < $1.createdAt }.map { "\($0.name) connected." }
        case .expired: "The code expired."
        case .locked: "The code was entered wrong too many times. Create a new one."
        case .cancelled, nil: nil
        }
    }

    // MARK: Phones

    private var phones: some View {
        Section("Phones") {
            ForEach(link.devices) { device in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.name)
                        TimelineView(.periodic(from: .now, by: 60)) { context in
                            Text(Self.lastUsed(device, now: context.date))
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Menu {
                        Toggle("Can Change Accounts", isOn: Binding(
                            get: { device.canChange }, set: { link.setCanChange($0, device) }))
                        Divider()
                        Button("Remove…") { removing = device }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .menuStyle(.button)
                    .buttonStyle(.plain)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Options for \(device.name)")
                }
            }
        }
        .confirmationDialog(
            removing.map { "Remove \($0.name)?" } ?? "", isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
            titleVisibility: .visible, presenting: removing
        ) { device in
            Button("Remove", role: .destructive) { link.remove(device) }
        } message: { _ in
            Text("It will need a new code to connect again.")
        }
        .onChange(of: container.popover.popoverShown) { _, shown in
            if !shown { removing = nil }
        }
    }

    static func lastUsed(_ device: LinkDevice, now: Date) -> String {
        let date = Date(timeIntervalSince1970: TimeInterval(device.lastSeenAt))
        guard now.timeIntervalSince(date) >= 60 else { return "Last used just now" }
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = Locale(identifier: "en_US")
        return "Last used \(formatter.localizedString(for: date, relativeTo: now))"
    }

    // MARK: Limit history

    @ViewBuilder
    private var limitHistory: some View {
        @Bindable var link = link
        Section {
            // The phone page needs the history, so it is recorded as well.
            Toggle("Record Limit History", isOn: link.servesPhone ? .constant(true) : $link.recordsHistory)
                .disabled(link.servesPhone)
        } header: {
            Text("Limit History")
        } footer: {
            SectionNotes {
                if link.recordsHistory, !link.servesPhone { ServerProblemNote(link: link) }
                SettingsNote(Self.recording(since: link.historySince), isInfo: true)
            }
        }
    }

    static func recording(since date: Date?) -> String {
        "Recorded while CrossBar is open." + (date.map { " Recording since \(Formatters.monthDayLabel($0))." } ?? "")
    }
}

/// The sentences under a section, in line with its title.
private struct SectionNotes<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) { content }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
    }
}

/// Why the server doesn't run, and what helps.
private struct ServerProblemNote: View {
    let link: LinkStore

    var body: some View {
        switch link.problem {
        case .keepsEnding:
            note("CrossBar can't start its history service. It will try again.", button: "Try Now") { link.tryServerNow() }
        case .newerDatabase:
            SettingsNote("This history was saved by a newer version of CrossBar. Update CrossBar to use it.")
        case .unreadableData:
            note("CrossBar can't read its limit history.", button: "Show in Finder") {
                if let folder = link.dataFolder { NSWorkspace.shared.activateFileViewerSelecting([folder]) }
            }
        case .damaged:
            SettingsNote("CrossBar's history service is damaged. Install CrossBar again.")
        case nil:
            EmptyView()
        }
    }

    private func note(_ text: String, button: String, action: @escaping () -> Void) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            SettingsNote(text)
            Spacer(minLength: 0)
            Button(button, action: action)
                .controlSize(.small)
                .fixedSize()
        }
    }
}

/// The page's address, or what is missing for one.
private struct PhoneAddressRow: View {
    let address: PhoneAddress
    let link: LinkStore
    let openURL: (URL) -> Void

    @Environment(\.concealsAccountNames) private var concealsNames

    var body: some View {
        switch address {
        case .notInstalled:
            row("The phone page needs Tailscale on this Mac and on your phone.", "Get Tailscale…") {
                openURL(URL(string: "https://tailscale.com/download")!)
            }
        case .off:
            tailscaleRow("Tailscale is off. Turn it on to use the phone page.")
        case .signedOut:
            tailscaleRow("Sign in to Tailscale to use the phone page.")
        case .awaitingApproval:
            Text("This Mac is waiting for approval in Tailscale.")
        case .connecting:
            HStack(spacing: 8) {
                MotionAwareProgressView(controlSize: .small)
                Text("Connecting…").foregroundStyle(.secondary)
            }
        case .needsHTTPS:
            row("Turn on MagicDNS and HTTPS Certificates in Tailscale.", "Open Tailscale Settings…") {
                openURL(URL(string: "https://login.tailscale.com/admin/dns")!)
            }
        case .portTaken:
            row("Another service uses this Mac's phone page address.", "Use Another Address") { link.useAnotherAddress() }
        case .failed:
            row("Tailscale couldn't publish the phone page.", "Try Again") { link.tryAddressAgain() }
        case .working(let origin):
            LabeledContent {
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(origin, forType: .string)
                }
            } label: {
                if concealsNames {
                    HiddenMark()
                } else {
                    Text(origin)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                }
            }
        }
    }

    /// Only the command line tool can be installed, and then there is no app to open.
    @ViewBuilder
    private func tailscaleRow(_ text: String) -> some View {
        if let app = link.tailscaleApp() {
            row(text, "Open Tailscale") { openURL(app) }
        } else {
            Text(text)
        }
    }

    private func row(_ text: String, _ button: String, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(text).fixedSize(horizontal: false, vertical: true)
            Button(button, action: action)
        }
    }
}

/// What the new phone may do, before its code is made.
private struct NewCodeRows: View {
    let link: LinkStore
    @State private var canChange = false

    var body: some View {
        Toggle("Can change accounts", isOn: $canChange)
        HStack {
            Spacer()
            Button("Cancel") { link.isAddingPhone = false }
            Button("Create Code") { link.createCode(canChange: canChange) }
                .buttonStyle(.borderedProminent)
        }
    }
}

struct PairingCodeView: View {
    let code: LinkStore.PairingCode
    let qrText: String?
    let cancel: () -> Void

    @Environment(\.concealsAccountNames) private var concealsNames

    var body: some View {
        VStack(spacing: 10) {
            if concealsNames {
                HiddenMark().frame(width: 160, height: 160)
            } else {
                if let image = qrText.flatMap(QRCode.image) {
                    // Cameras need the light margin, also on a dark panel.
                    Image(decorative: image, scale: 1)
                        .interpolation(.high)
                        .resizable()
                        .frame(width: 144, height: 144)
                        .padding(8)
                        .background(.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .accessibilityElement()
                        .accessibilityLabel("QR Code")
                }
                Text(code.code)
                    .font(.system(size: 26, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
            }
            TimelineView(.periodic(from: .now, by: 1)) { context in
                Text(Self.remaining(until: code.expiresAt, now: context.date))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            Button("Cancel", action: cancel)
            BalancedLines {
                Text("Scan the code with your phone. To keep agentsmeter on the Home Screen, add it there first, then enter the code in it.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 4)
    }

    static func remaining(until end: Date, now: Date) -> String {
        let seconds = max(0, Int(end.timeIntervalSince(now).rounded(.up)))
        return "Expires in \(seconds / 60):\(String(format: "%02d", seconds % 60))"
    }
}

/// Stands for what Privacy Mode keeps out of a capture.
private struct HiddenMark: View {
    var body: some View {
        Image(systemName: "eye.slash")
            .foregroundStyle(.secondary)
            .accessibilityLabel("Hidden by Privacy Mode")
    }
}
