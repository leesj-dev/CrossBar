import AppKit
import CrossBarAccounts
import CrossBarLink
import SwiftUI

/// Settings → Devices: the web dashboard and the other Macs.
struct DevicesSettings: View {
    let openURL: (URL) -> Void

    @Environment(AppContainer.self) private var container

    private var link: LinkStore { container.link }

    var body: some View {
        phonePage
        MyMacsSettings(openURL: openURL)
    }

    // MARK: Phone page

    private func title(_ info: String) -> some View {
        HStack(spacing: 8) {
            SettingsIcon("globe")
            SettingsTitle("Web Dashboard", info: info)
                .fontWeight(.medium)
        }
    }

    @ViewBuilder
    private var ownPage: some View {
        @Bindable var link = link
        Toggle(isOn: $link.servesPhone) { title("Over Tailscale, devices on your account see limits and change accounts.") }
        if link.servesPhone {
            if link.problem == nil { LinkAddressRow(use: .phones, link: link, openURL: openURL) }
            Toggle(isOn: $link.guestsMayView) {
                SettingsTitle(
                    "Others Can View",
                    info: "Other Tailscale users who can reach this Mac see limits, account names, plans, tokens and costs. They can't change accounts.")
            }
        }
    }

    /// The dashboard of a connected Mac is the hub's, which shows all the Macs.
    @ViewBuilder
    private func hubPage(_ hub: String) -> some View {
        title("It shows all your Macs. Turn it on or off on \(hub), the hub.")
        if link.hubServesPage == false {
            Text("Turn on Web Dashboard on \(hub).").foregroundStyle(.secondary)
        } else if let origin = link.hubOrigin {
            PageAddressRow(origin: origin, showsOpen: true, openURL: openURL)
        }
    }

    private var phonePage: some View {
        Section {
            if let hub = link.mainMacName { hubPage(hub) } else { ownPage }
        } footer: {
            SectionNotes {
                if link.mainMacName == nil {
                    if link.isMacShared {
                        SettingsNote("Other users of this Mac can open the web dashboard as you and change accounts.")
                    }
                    if link.servesPhone { ServerProblemNote(link: link) }
                    if link.servesPhone, !container.launchAtLogin.isEnabled {
                        SettingsNote("Works only while CrossBar is open. Turn on Launch at Login.", isInfo: true)
                    }
                }
            }
        }
        .onAppear { link.lookAgain() }
        .onDisappear { link.dismissEnded() }
    }
}

/// The sentences under a section, in line with its title. Without any it takes no space.
struct SectionNotes<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        Group(subviews: content) { notes in
            if !notes.isEmpty {
                VStack(alignment: .leading, spacing: 6) { notes }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
            }
        }
    }
}

/// Why the server doesn't run, and what helps.
struct ServerProblemNote: View {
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

/// This Mac's address in Tailscale, or what is missing for one.
struct LinkAddressRow: View {
    enum Use { case phones, macs }

    let use: Use
    let link: LinkStore
    let openURL: (URL) -> Void

    var body: some View {
        switch link.address {
        case .notInstalled:
            row(text(
                "The web dashboard needs Tailscale on this Mac and your other device.",
                "Other Macs need Tailscale to connect, and so does this one."), "Get Tailscale…") {
                    openURL(URL(string: "https://tailscale.com/download")!)
                }
        case .off:
            tailscaleRow(text("Tailscale is off. Turn it on to use the web dashboard.", "Tailscale is off. Turn it on to let other Macs connect."))
        case .signedOut:
            tailscaleRow(text("Sign in to Tailscale to use the web dashboard.", "Sign in to Tailscale to let other Macs connect."))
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
            row(text(
                "Another service uses the address of the web dashboard on this Mac.",
                "Another service uses the address other Macs connect to."), "Use Another Address") { link.useAnotherAddress() }
        case .failed:
            row(text(
                "Tailscale couldn't publish the web dashboard.",
                "Tailscale couldn't make this Mac available to other Macs."), "Try Again") { link.tryAddressAgain() }
        case .working(let origin):
            PageAddressRow(origin: origin, showsOpen: use == .phones, openURL: openURL)
        }
    }

    private func text(_ phones: String, _ macs: String) -> String { use == .phones ? phones : macs }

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

/// An address in Tailscale, to copy or to open.
struct PageAddressRow: View {
    let origin: String
    let showsOpen: Bool
    let openURL: (URL) -> Void

    @Environment(\.concealsAccountNames) private var concealsNames

    var body: some View {
        LabeledContent {
            if showsOpen, let page = URL(string: origin) {
                Button("Open") { openURL(page) }
            }
            Button("Copy") { Pasteboard.copy(origin) }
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

/// Stands for what Privacy Mode keeps out of a capture.
struct HiddenMark: View {
    var body: some View {
        Image(systemName: "eye.slash")
            .foregroundStyle(.secondary)
            .accessibilityLabel("Hidden by Privacy Mode")
    }
}
