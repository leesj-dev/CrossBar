import CrossBarAccounts
import SwiftUI

enum DashboardCommand: Equatable {
    case refresh([String])
    case manageAccounts
    case open(URL)
    case rename(String)
    case editAccount(String)
    case hide(String)
}

struct DashboardMenuItem: Equatable {
    let title: String
    var command: DashboardCommand?
    var systemImage: String?
}

enum DashboardMenus {
    typealias Sections = [[DashboardMenuItem]]

    static func provider(_ family: DashboardFamily) -> Sections {
        [
            [DashboardMenuItem(title: "Refresh", command: .refresh(family.accountIDs))],
            [DashboardMenuItem(title: "Manage Accounts…", command: .manageAccounts)],
            links(family.card)
        ].filter { !$0.isEmpty }
    }

    private static func links(_ card: AccountCard) -> [DashboardMenuItem] {
        card.links.map { DashboardMenuItem(title: $0.label, command: .open($0.url)) }
    }

    static func metric(_ metricID: String) -> [DashboardMenuItem] {
        [DashboardMenuItem(title: "Hide", command: .hide(metricID), systemImage: "eye.slash")]
    }

    static func account(_ account: DashboardAccount, status: String?) -> Sections {
        [
            status.map { [DashboardMenuItem(title: $0)] } ?? [],
            [
                DashboardMenuItem(title: "Refresh", command: .refresh([account.id])),
                DashboardMenuItem(title: "Rename", command: .rename(account.id)),
                DashboardMenuItem(title: "Edit Account…", command: .editAccount(account.id))
            ],
            account.card.organizationBillingPage.map { [DashboardMenuItem(title: "Organization Billing", command: .open($0))] } ?? []
        ].filter { !$0.isEmpty }
    }
}

struct DashboardMenu: View {
    let sections: DashboardMenus.Sections
    let perform: (DashboardCommand) -> Void

    var body: some View {
        ForEach(sections.indices, id: \.self) { index in
            if index > 0 { Divider() }
            ForEach(sections[index].indices, id: \.self) { item in
                let entry = sections[index][item]
                Button {
                    if let command = entry.command { perform(command) }
                } label: {
                    if let systemImage = entry.systemImage {
                        Label(entry.title, systemImage: systemImage)
                    } else {
                        Text(entry.title)
                    }
                }
                .disabled(entry.command == nil)
            }
        }
    }
}
