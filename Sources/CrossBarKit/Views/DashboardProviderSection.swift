import SwiftUI

struct DashboardProviderSection<Header: View, Account: View>: View {
    let family: DashboardFamily
    @ViewBuilder var header: (_ isHovered: Bool) -> Header
    @ViewBuilder var account: (DashboardAccount) -> Account

    @State private var isHovered = false
    @Environment(PopoverState.self) private var popover: PopoverState?

    init(
        family: DashboardFamily,
        @ViewBuilder header: @escaping (_ isHovered: Bool) -> Header,
        @ViewBuilder account: @escaping (DashboardAccount) -> Account
    ) {
        self.family = family
        self.header = header
        self.account = account
    }

    var body: some View {
        VStack(alignment: .leading, spacing: DashboardGrid.headerGap) {
            header(isHovered)
            VStack(alignment: .leading, spacing: DashboardGrid.accountSpacing) {
                ForEach(family.accounts) { account($0) }
            }
            .padding(.horizontal, DashboardGrid.cardPadding)
            .padding(.top, DashboardGrid.cardTopPadding)
            .padding(.bottom, DashboardGrid.cardBottomPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .cardSurface()
        }
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onChange(of: popover?.popoverShown) { _, shown in
            if shown == false { isHovered = false }
        }
    }
}

extension DashboardProviderSection where Header == DashboardProviderHeader {
    init(family: DashboardFamily, @ViewBuilder account: @escaping (DashboardAccount) -> Account) {
        self.init(family: family, header: { _ in DashboardProviderHeader(family: family) }, account: account)
    }
}

struct DashboardProviderHeader: View {
    let family: DashboardFamily

    @Environment(SessionSyncStore.self) private var sessionSync: SessionSyncStore?
    @Environment(SwitchStore.self) private var switching: SwitchStore?

    private var provider: Provider { family.provider }

    /// Session list sync is between Claude Desktop's accounts, whether or not CrossBar shows them, so it is
    /// marked once beside the Claude heading rather than on each account.
    private var sessionSyncState: SessionSyncStore.Overall? {
        guard provider.kind == .claude else { return nil }
        return sessionSync?.overall
    }

    var body: some View {
        HStack(spacing: 0) {
            Text(provider.displayName)
                .font(DashboardGrid.headerFont)
                .lineLimit(1)
            if let sessionSyncState {
                SessionSyncMark(state: sessionSyncState)
                    .padding(.leading, Theme.Spacing.s)
            }
            Spacer(minLength: DashboardGrid.columnGap)
            if provider.kind == .claude, let switching {
                AddClaudeAppAccountButton(switching: switching)
                    .padding(.trailing, Theme.Spacing.s)
            }
            ProviderIcon(id: provider.icon, side: DashboardGrid.iconSize, inset: 0.04)
                .accessibilityHidden(true)
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .frame(height: DashboardGrid.headerHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Reopens the Claude app on its sign-in screen without ending the current account's session, so the account
/// stays switchable. The app's own Log Out would end it.
private struct AddClaudeAppAccountButton: View {
    let switching: SwitchStore

    @State private var isConfirming = false

    var body: some View {
        HStack(spacing: Theme.Spacing.s) {
            if let failure = switching.signOutFailure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DashboardGrid.captionFont)
                    .foregroundStyle(.orange)
                    .help(failure)
                    .accessibilityLabel("Sign-out failed: \(failure)")
            }
            if switching.isSigningOutOfClaudeApp {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("Signing the Claude app out")
            } else if switching.isClaudeAppSignedIn {
                Button("Add to Claude App…") { isConfirming = true }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    .disabled(switching.isBusy)
                    .help("Sign the Claude app in to another account and keep this one switchable")
            }
        }
        .confirmationDialog(
            "Sign the Claude app in to another account?", isPresented: $isConfirming, titleVisibility: .visible
        ) {
            Button("Quit and Reopen Claude") {
                Task { await switching.signOutOfClaudeApp() }
            }
        } message: {
            Text("Claude reopens on its sign-in screen, and Code sessions running in it stop. The current account stays saved for Switch. Don't use Log Out in Claude: it ends the saved sign-in.")
        }
    }
}

struct DashboardAccountCaption: View {
    let account: DashboardAccount
    var plan: String?
    var status = AccountStatus()
    var hasSiblingAccounts = false

    @Environment(AccountRenameStore.self) private var renaming: AccountRenameStore?
    @Environment(SwitchStore.self) private var switching: SwitchStore?

    /// Claude Code, the Claude app or Codex on this Mac is signed in to this account.
    private var isSignedInHere: Bool { switching?.isActive(account.accountIDs) ?? false }
    /// The card a Switch button signs Claude Code and the Claude app, or Codex, in to.
    private var switchTarget: String? { switching?.switchTarget(account.accountIDs) }
    private var switchFailure: String? {
        guard let failure = switching?.failure, account.accountIDs.contains(failure.accountID) else { return nil }
        return failure.message
    }
    private var switchesSignIn: Bool { isSignedInHere || switchTarget != nil || switchFailure != nil }

    /// A sole default-named account sits under its provider's name. Siblings need separate drag handles. An
    /// account marked as signed in, or offering Switch, names itself beside the mark or button.
    private var showsName: Bool {
        hasSiblingAccounts || account.provider.labelBesideName != nil || renaming?.edit?.providerID == account.id
            || switchesSignIn
    }

    @ViewBuilder
    var body: some View {
        if showsName || account.provider.domain != nil || plan != nil || status.isShowing {
            caption.padding(.bottom, DashboardGrid.captionGap)
        }
    }

    private var signInAppName: String {
        account.provider.kind == .codex ? "Codex" : "Claude"
    }

    private var caption: some View {
        HStack(spacing: Theme.Spacing.s) {
            if isSignedInHere {
                Image(systemName: "laptopcomputer")
                    .font(DashboardGrid.captionFont)
                    .foregroundStyle(.secondary)
                    .help("\(signInAppName) on this Mac is signed in to this account")
                    .accessibilityLabel("Signed in to \(signInAppName) on this Mac")
            }
            if showsName {
                AccountNameLabel(account: account, font: DashboardGrid.captionFont)
                    .foregroundStyle(.secondary)
            }
            if let switchTarget, let switching {
                SwitchSignInButton(target: switchTarget, appName: signInAppName, switching: switching)
            }
            if let switchFailure {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(DashboardGrid.captionFont)
                    .foregroundStyle(.orange)
                    .help(switchFailure)
                    .accessibilityLabel("Switch failed: \(switchFailure)")
            }
            if let domain = account.provider.domain {
                Text(domain)
                    .font(DashboardGrid.captionFont)
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            status.glyph
            Spacer(minLength: DashboardGrid.columnGap)
            if let plan {
                PlanBadge(plan: plan)
            }
        }
        .frame(height: DashboardGrid.captionHeight)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Signs Claude Code and the Claude app, or Codex, on this Mac in to another account from their saved sign-ins.
private struct SwitchSignInButton: View {
    let target: String
    let appName: String
    let switching: SwitchStore

    var body: some View {
        if switching.switchingAccountID == target {
            ProgressView()
                .controlSize(.mini)
                .accessibilityLabel("Switching \(appName)")
        } else {
            Button("Switch") {
                Task { await switching.switchTo(target) }
            }
            .buttonStyle(.bordered)
            .controlSize(.mini)
            .disabled(switching.isBusy)
            .help("Sign \(appName) on this Mac in to this account")
        }
    }
}

private struct PlanBadge: View {
    let plan: String

    var body: some View {
        Text(plan)
            .font(DashboardGrid.planFont)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, DashboardGrid.planPadding)
            .frame(height: DashboardGrid.captionHeight)
            .background(Theme.controlFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
    }
}

/// An account's name.
struct AccountNameLabel: View {
    let account: DashboardAccount
    let font: Font

    var body: some View {
        AccountName(account: account, font: font)
    }
}

struct AccountName: View {
    let account: DashboardAccount
    let font: Font

    @Environment(AccountRenameStore.self) private var renaming: AccountRenameStore?

    var body: some View {
        if let renaming, let edit = renaming.edit, edit.providerID == account.id {
            InlineRenameField(renaming: renaming, edit: edit)
                .font(font)
                .fixedSize()
        } else {
            Text(account.name)
                .font(font)
                .lineLimit(1)
                .truncationMode(account.provider.isNamedByEmail ? .middle : .tail)
                .concealingAccountName(of: account.provider)
                .onTapGesture(count: 2) { renaming?.begin(account.id) }
        }
    }
}

struct AccountStatus {
    var refreshing = false
    var notice: String?
    var staleness: String?
    /// Opens the account's page.
    var onFix: (() -> Void)?

    var isShowing: Bool { refreshing || notice != nil || staleness != nil }

    @MainActor @ViewBuilder
    var glyph: some View {
        if refreshing {
            MotionAwareProgressView(controlSize: .mini)
                .accessibilityLabel("Refreshing")
        } else if let notice {
            Button { onFix?() } label: {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.notice)
            }
            .buttonStyle(.plain)
            .disabled(onFix == nil)
            .hoverTooltip(notice)
            .accessibilityLabel(notice)
        } else if let staleness {
            Image(systemName: "clock")
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(.tertiary)
                .hoverTooltip(staleness)
                .accessibilityLabel(staleness)
        }
    }
}

/// Beside the Claude heading: arrows that turn while sessions are copied between accounts, or a still clock
/// while Claude holds its open account and some changes wait.
struct SessionSyncMark: View {
    let state: SessionSyncStore.Overall

    @Environment(\.reduceAnimations) private var reduceAnimations

    var body: some View {
        icon
            .font(.system(size: 10, weight: .medium))
            .foregroundStyle(.secondary)
            .frame(width: 12, height: 12)
            .hoverTooltip(Self.tooltip(for: state))
            .accessibilityLabel(Self.tooltip(for: state))
    }

    @ViewBuilder
    private var icon: some View {
        switch state {
        case .syncing:
            Image(systemName: "arrow.triangle.2.circlepath")
                .symbolEffect(.rotate, options: .repeat(.continuous), isActive: !reduceAnimations)
        case .waiting:
            Image(systemName: "clock.arrow.2.circlepath")
        }
    }

    static func tooltip(for state: SessionSyncStore.Overall) -> String {
        switch state {
        case .syncing(let count, let accounts):
            "Syncing \(count) \(count == 1 ? "session" : "sessions") to \(accounts) Claude \(accounts == 1 ? "account" : "accounts")…"
        case .waiting(let count):
            "\(count) session \(count == 1 ? "change waits" : "changes wait") until you quit Claude or switch accounts."
        }
    }
}

struct DashboardAccountRows: View {
    let account: DashboardAccount
    var plan: String?
    var hasSiblingAccounts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            DashboardAccountCaption(account: account, plan: plan, hasSiblingAccounts: hasSiblingAccounts)
            DashboardLineStack(account: account) { line in
                DashboardMetricRow(model: line.data.dashboardRow())
            }
        }
    }
}
