import CrossBarAccounts
import SwiftUI

struct AccountDetailView: View {
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(LimitsStore.self) private var limitsStore
    let cardID: String
    let reorderSpaceName: String
    @Binding var reorderLift: ReorderLift?
    let frameStore: ReorderFrameStore

    @State private var activeMetricID: String?
    @State private var isConfirmingRemoval = false
    @State private var removalError: String?
    @State private var keyAccountID: String?
    @State private var checkedAccountID: String?

    var body: some View {
        if let card = layout.card(id: cardID) {
            VStack(alignment: .leading, spacing: DashboardGrid.sectionSpacing) {
                let problem = limitsStore.problem(for: cardID)
                if card.isEnabled, let problem {
                    ProblemCard(message: problem)
                }
                let account = container.accounts.account(cardID: cardID)
                // A Vercel account on a key only replaces the key, so its sign-in waits for that to be known.
                if card.isEnabled, account?.authMethod == .oauth,
                   account?.kind != .vercel || (checkedAccountID == cardID && keyAccountID != cardID),
                   problem != nil || keyAccountID == cardID {
                    signInAgainRow
                }
                metricsCard
                enabledRow(card)
                if card.kind == .antigravity, !card.needsAntigravitySignIn {
                    infoRow(icon: card.icon, "Refreshes on open, Refresh, or ⌘R.")
                }
                if let domain = card.domain {
                    infoRow(icon: card.icon, "Signed in at \(domain)")
                }
                VStack(spacing: 0) {
                    if let account, let field = replacedField(account) {
                        ReplaceKeyRow(field: field) { try await container.signInReplacement.replaceKey($0, for: cardID) }
                    }
                    removeAccountRow(card)
                }
                .cardSurface()
                if let removalError {
                    ErrorText(removalError)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .task(id: cardID) {
                let usesKey = await container.signsInWithKey(cardID)
                guard !Task.isCancelled else { return }
                keyAccountID = usesKey ? cardID : nil
                checkedAccountID = cardID
            }
        }
    }

    private func enabledRow(_ card: AccountCard) -> some View {
        HStack(spacing: 10) {
            Text("Enabled")
            Spacer(minLength: 8)
            Toggle("Enabled", isOn: Binding(
                get: { layout.card(id: cardID)?.isEnabled ?? true },
                set: { enabled in
                    guard let account = container.accounts.account(cardID: cardID) else { return }
                    container.accounts.setEnabled(enabled, for: account.id)
                }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
        }
        .padding(.horizontal, DashboardGrid.cardPadding)
        .padding(.vertical, PanelMetrics.controlRowPadding)
        .cardSurface()
    }

    @ViewBuilder
    private var metricsCard: some View {
        let metrics = layout.orderedSupportedMetrics(for: cardID)
        if !metrics.isEmpty {
            VStack(spacing: 0) {
                ForEach(metrics, id: \.id) { metric in
                    metricRow(metric)
                }
            }
            .cardSurface()
        }
    }

    private func metricRow(_ metric: MetricDescriptor) -> some View {
        AccountMetricRow(
            title: metric.title,
            isShown: Binding(
                get: { layout.isMetricShown(metric.id) },
                set: { layout.setMetric(metric.id, shown: $0) }
            ),
            grip: { ReorderGrip().highPriorityGesture(metricDragGesture(for: metric)) }
        )
        .opacity(activeMetricID == metric.id ? 0 : 1)
        .reorderFrame(id: metric.id, in: .named(reorderSpaceName))
    }

    private func metricDragGesture(for metric: MetricDescriptor) -> some Gesture {
        reorderDragGesture(
            id: metric.id,
            coordinateSpaceName: reorderSpaceName,
            frameStore: frameStore,
            active: $activeMetricID,
            lift: $reorderLift,
            makeLift: { value in
                ReorderLift.make(
                    id: metric.id,
                    preview: AnyView(
                        AccountMetricRow(
                            title: metric.title,
                            isShown: .constant(layout.isMetricShown(metric.id))
                        ) { ReorderGrip() }
                            .liftedRowSurface()
                    ),
                    value: value,
                    frames: frameStore.frames
                )
            },
            orderedIDs: { layout.orderedSupportedMetrics(for: cardID).map(\.id) },
            reorder: { layout.reorderMetric(dragged: metric.id, target: $0, in: cardID) }
        )
    }

    private func replacedField(_ account: Account) -> String? {
        switch account.authMethod {
        case .apiKey: "API Key"
        case .organizationToken: "Token"
        case .oauth where keyAccountID == account.cardID: "API Key"
        case .oauth: nil
        }
    }

    /// A Copilot enterprise account names the GHE.com domain it signs in at.
    private func infoRow(icon: String, _ text: String) -> some View {
        HStack(spacing: 8) {
            ProviderIcon(id: icon, side: 16, inset: 0)
            Text(text)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, PanelMetrics.controlRowPadding)
        .cardSurface()
    }

    private var signInAgainRow: some View {
        Button {
            popover.accountSheet = .signInAgain(cardID: cardID)
        } label: {
            Text("Sign In Again…")
                .foregroundStyle(.tint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, PanelMetrics.controlRowPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .cardSurface()
    }

    private func removeAccountRow(_ card: AccountCard) -> some View {
        Button(role: .destructive) {
            isConfirmingRemoval = true
        } label: {
            Text("Remove Account…")
                .foregroundStyle(Color(nsColor: .systemRed))
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, PanelMetrics.controlRowPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(container.accounts.account(cardID: cardID).map { container.accounts.removing.contains($0.id) } == true)
        .confirmationDialog(
            "Remove \(card.fullName)?",
            isPresented: $isConfirmingRemoval,
            titleVisibility: .visible
        ) {
            Button("Remove Account", role: .destructive) { removeAccount() }
        } message: {
            Text("Its sign-in is deleted from this Mac. You can add the account again at any time.")
        }
    }

    /// The page closes once its account is gone.
    private func removeAccount() {
        guard let account = container.accounts.account(cardID: cardID) else { return }
        removalError = nil
        Task {
            do {
                try await container.accounts.remove(account.id)
            } catch {
                removalError = error.localizedDescription
            }
        }
    }
}

/// Why an account needs the user, at the top of its page.
struct ProblemCard: View {
    let message: String

    var body: some View {
        Label {
            Text(message)
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(Theme.notice)
        }
        .font(.system(size: 13))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .cardSurface()
    }
}

struct AccountMetricRow<Grip: View>: View {
    let title: String
    @Binding var isShown: Bool
    @ViewBuilder var grip: Grip

    var body: some View {
        HStack(spacing: 10) {
            grip
            Text(title)
            Spacer(minLength: 8)
            Toggle(title, isOn: $isShown)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, PanelMetrics.controlRowPadding)
    }
}

/// Replaces a key in place: the new key is kept only once `commit` accepts it.
struct ReplaceKeyRow: View {
    let field: String
    let commit: @MainActor (String) async throws -> Void
    @State private var isEditing = false
    @State private var key = ""
    @State private var isSaving = false
    @State private var errorMessage: String?
    @FocusState private var isFocused: Bool

    var body: some View {
        if isEditing { editor } else { replaceButton }
    }

    private var replaceButton: some View {
        Button {
            isEditing = true
        } label: {
            Text("Replace \(field)…")
                .foregroundStyle(.tint)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .padding(.vertical, PanelMetrics.controlRowPadding)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 8) {
            SecureField(field, text: $key, prompt: Text("New \(field)"))
                .textFieldStyle(.roundedBorder)
                .focused($isFocused)
                .onSubmit(save)
                .onExitCommand(perform: close)
                .onAppear { isFocused = true }
            if let errorMessage {
                ErrorText(errorMessage)
            }
            HStack {
                if isSaving {
                    MotionAwareProgressView()
                }
                Spacer()
                Button("Cancel", action: close)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!canSave)
            }
        }
        .disabled(isSaving)
        .padding(12)
    }

    private var canSave: Bool {
        !isSaving && !key.trimmed.isEmpty
    }

    private func save() {
        guard canSave else { return }
        isSaving = true
        errorMessage = nil
        Task {
            do {
                try await commit(key)
                close()
            } catch {
                errorMessage = error.localizedDescription
            }
            isSaving = false
        }
    }

    private func close() {
        isEditing = false
        key = ""
        errorMessage = nil
    }
}
