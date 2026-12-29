import SwiftUI

struct DashboardView: View {
    /// Settings is expensive to mount because each menu picker creates an `NSPopUpButton`. Keep its
    /// view tree alive after the first visit so later screen switches don't rebuild those controls.
    @State private var hasVisitedSettings = false
    @Environment(AppContainer.self) private var container
    @Environment(LayoutStore.self) private var layout
    @Environment(PopoverState.self) private var popover
    @Environment(\.reduceAnimations) private var reduceAnimations
    @State private var reorderLift: ReorderLift?
    @State private var animatedHeight: CGFloat = 0
    @State private var didEstablishHeight = false
    @State private var measuredIdeal = MeasuredPanelHeights()
    /// Changed to have the page measured again.
    @State private var measurePass = 0
    @State private var isOpening = false
    @State private var openingTask: Task<Void, Never>?
    /// Set while a dashboard tab switch settles, so the panel eases to the new tab's height instead of
    /// taking it in one step.
    @State private var isSwitchingTab = false
    @State private var tabSwitchSettleTask: Task<Void, Never>?
    @State private var slideProgress: CGFloat = 1
    @State private var animatedSlideID = 0
    /// The `popover.screenSlideID` whose slide has ended. Until the store's id lands here the pager keeps
    /// both screens mounted, so the outgoing one slides away with its chrome. `slideProgress` can't
    /// tell: its model value is 1 from the moment the spring starts, so a pager keyed on it would drop
    /// the outgoing screen on the slide's first frame and leave it fading in place over the incoming one.
    @State private var settledSlideID = 0
    @State private var dashboardScrollPosition = ScrollPosition(edge: .top)
    private static let reorderSpace = "popoverReorderSpace"

    var body: some View {
        @Bindable var popover = popover
        return modeBody
            .frame(width: PanelMetrics.width)
            .frame(maxHeight: .infinity, alignment: .top)
            .background(Theme.panelBody)
            .modifier(PanelHeightModifier(height: animatedHeight))
            .overlay(alignment: .topLeading) {
                if let reorderLift {
                    ReorderLiftPreview(lift: reorderLift)
                }
            }
            .coordinateSpace(name: Self.reorderSpace)
            .coordinateSpace(.panel)
            .environment(\.concealsAccountNames, container.hideFromScreenShare.isConcealing)
            // By item, so the sheet keeps its content while it closes.
            .sheet(item: $popover.accountSheet) { sheet in
                AddAccountSheet(flow: AddAccountFlow(
                    store: container.accounts,
                    login: container.logins.login(for:method:organization:domain:),
                    replaceCredential: { credential, id in try await container.signInAgain(credential, for: id) },
                    claudeAppNeedsSignIn: { await container.seats.claudeAppNeedsSignIn(to: $0) },
                    openClaudeAppSignIn: { try await container.seats.openClaudeAppSignIn(for: $0, ending: $1) },
                    signingInAgainTo: {
                        guard case .signInAgain(let cardID) = sheet else { return nil }
                        return container.accounts.account(cardID: cardID)
                    }()
                ))
            }
            .background(
                PopoverKeyReader { key in
                    switch key {
                    case .escape:
                        return popover.back()
                    case .return:
                        popover.toggleAccounts()
                    case .settings:
                        popover.toggle(.settings)
                    case .undo:
                        if layout.canUndo { withAnimation(Motion.spring) { _ = layout.undo() } }
                    }
                    return true
                }
            )
            .onChange(of: popover.popoverShown) { _, shown in
                if shown {
                    setHeight(animated: false)
                    isOpening = true
                    openingTask = Task { @MainActor in
                        do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                        isOpening = false
                    }
                } else {
                    resetTransientState()
                }
            }
            // A screen or tab switch can tear the list down mid-drag, in which case the gesture's
            // `onEnded` never fires — clear the lift here or its overlay survives onto the new
            // screen.
            .onChange(of: popover.screen) { _, screen in
                reorderLift = nil
                if screen == .settings { hasVisitedSettings = true }
            }
            .onChange(of: popover.accountPageID) { reorderLift = nil }
            .onChange(of: popover.dashboardTab) { _, newTab in
                reorderLift = nil
                DashboardTab.recordLastOpened(newTab)
                guard popover.screen == .dashboard else { return }
                holdTabSwitch()
                fitHeight()
            }
            // Each screen switch: pin to the outgoing screen for one render (`slideProgress = 0`),
            // then spring to the incoming one on the next runloop tick. Deferring the animation one
            // tick is what makes it animate — setting 0 then 1 in the same closure collapses to a
            // no-op (SwiftUI animates from the last *committed* value). `slideProgress` drives the
            // page offset so the screens slide between modes on one spring.
            .onChange(of: popover.screenSlideID) { _, id in
                guard id != 0 else { return }
                if reduceAnimations {
                    animatedSlideID = id
                    settledSlideID = id
                    slideProgress = 1
                    setHeight(animated: false)
                    return
                }
                slideProgress = 0
                animatedSlideID = id
                let destination = popover.screen
                Task { @MainActor in
                    let coTarget: CGFloat? = heightTarget(for: destination)
                        ?? (animatedHeight > 0 ? animatedHeight : nil)
                    if coTarget != nil { didEstablishHeight = true }
                    withAnimation(Motion.navigation, completionCriteria: .removed) {
                        slideProgress = 1
                        if let coTarget { animatedHeight = coTarget }
                    } completion: {
                        if popover.screenSlideID == id { settledSlideID = id }
                        setHeight(animated: true)
                    }
                }
            }
            // A screen mounted by the slide can measure before its bars are inset (macOS 15 does), so the
            // slide's co-target may be short: follow the corrected height mid-slide, not after it.
            .onChange(of: measuredIdeal[popover.screen, popover.dashboardTab]) { _, _ in
                fitHeight()
            }
    }

    private func resetTransientState() {
        container.renaming.commit()
        popover.reset()
        // A mounted grouped Form leaks a SwiftUI observation on every refresh: https://github.com/robinebers/openusage/issues/1745
        hasVisitedSettings = false
        settledSlideID = popover.screenSlideID
        reorderLift = nil
        animatedHeight = 0
        didEstablishHeight = false
        openingTask?.cancel()
        isOpening = false
        tabSwitchSettleTask?.cancel()
        isSwitchingTab = false
        dashboardScrollPosition.scrollTo(edge: .top)
    }

    /// Why an offset and not a SwiftUI `.transition`: the cards' fill is translucent `.quaternary`
    /// glass. Any transition carrying `.opacity` composites a screen into a transparency layer where
    /// that material has no vibrant backdrop to sample and resolves to its opaque near-white base — a
    /// white flash across the grey cards, which no SwiftUI transition avoids.
    /// A pure offset never touches opacity, so the glass keeps sampling the live popover backdrop. The
    /// pages are a `ForEach` keyed by screen, so the incoming page keeps its identity (and scroll
    /// position) when the slide collapses back to one page. Settings lives in a sibling overlay after
    /// its first visit so its expensive native controls survive navigation; an empty pager slot keeps
    /// its slide geometry unchanged. `.animation(nil, value:)` stops the
    /// one-frame structural re-layout at the start of a switch from inheriting the footer buttons'
    /// mode-switch animation — only `slideProgress` animates the offset.
    private var modeBody: some View {
        let pages = slidePages
        let pagerOffset = slideOffset(pages)
        let keepSettings = isSettingsKeptAlive
        return ZStack(alignment: .topLeading) {
            HStack(alignment: .top, spacing: 0) {
                ForEach(pages, id: \.self) { screen in
                    pagerPage(screen, settingsKeptAlive: keepSettings)
                        .frame(width: PanelMetrics.width)
                        .frame(minHeight: screen == .dashboard ? minimumPageHeight : nil, maxHeight: .infinity, alignment: .top)
                        // Without this minimum, a page taller than the panel would be centered on it.
                        .frame(minHeight: 0, maxHeight: .infinity, alignment: .top)
                }
            }
            .frame(width: PanelMetrics.width, alignment: .leading)
            .offset(x: pagerOffset)

            if keepSettings {
                let index = pages.firstIndex(of: .settings)
                screenView(.settings, includeChrome: index != nil)
                    .frame(width: PanelMetrics.width)
                    .frame(maxHeight: .infinity, alignment: .top)
                    .offset(x: index.map { CGFloat($0) * PanelMetrics.width + pagerOffset } ?? PanelMetrics.width * 2)
                    .allowsHitTesting(popover.screen == .settings)
                    .accessibilityHidden(popover.screen != .settings)
            }
        }
        .frame(width: PanelMetrics.width, alignment: .leading)
        .animation(nil, value: popover.screenSlideID)
    }

    private var isSettingsKeptAlive: Bool {
        hasVisitedSettings || popover.screen == .settings
    }

    @ViewBuilder
    private func pagerPage(_ screen: PopoverScreen, settingsKeptAlive: Bool) -> some View {
        if screen == .settings, settingsKeptAlive {
            Color.clear
                .allowsHitTesting(false)
        } else {
            screenView(screen)
        }
    }

    private var isSliding: Bool {
        !reduceAnimations && popover.screenSlideID != 0 && popover.screenSlideID != settledSlideID
    }

    private var slidePages: [PopoverScreen] {
        guard isSliding else { return [popover.screen] }
        let from = popover.screenSlideFrom
        let to = popover.screen
        return from.slideRank < to.slideRank ? [from, to] : [to, from]
    }

    private func slideOffset(_ pages: [PopoverScreen]) -> CGFloat {
        guard isSliding, pages.count > 1 else { return 0 }
        let fromOffset = -CGFloat(pages.firstIndex(of: popover.screenSlideFrom) ?? 0) * PanelMetrics.width
        let toOffset = -CGFloat(pages.firstIndex(of: popover.screen) ?? 0) * PanelMetrics.width
        let progress = animatedSlideID == popover.screenSlideID ? slideProgress : 0
        return fromOffset + progress * (toOffset - fromOffset)
    }

    private func screenView(_ screen: PopoverScreen, includeChrome: Bool = true) -> some View {
        scrollBody(for: screen)
            .onScrollGeometryChange(for: MeasuredPage.self) { [measurePass] geometry in
                MeasuredPage(
                    height: geometry.contentSize.height + geometry.contentInsets.top + geometry.contentInsets.bottom, pass: measurePass
                )
            } action: { old, page in
                guard includeChrome, page.height > 0 else { return }
                if let minimumPageHeight, page.height != old.height {
                    // Lazy rows correct their estimated height several times in their first frame, and SwiftUI
                    // reports only some of those. A page that then stays as it is needs another look.
                    Task { @MainActor in measurePass += 1 }
                    // The panel waits for the last one, unless it gets its full height anyway.
                    if page.height < minimumPageHeight { return }
                }
                measuredIdeal[screen, popover.dashboardTab] = page.height
            }
            .panelBars(opaqueFooter: screen == .dashboard && popover.dashboardTab == .sessions) {
                if includeChrome {
                    PopoverTopBar(screen: screen)
                }
            } bottom: {
                if includeChrome {
                    PopoverFooter(screen: screen)
                }
            }
    }

    /// Outside a screen slide or a tab switch the panel takes its new size in one step, like a native window.
    private func fitHeight() {
        setHeight(animated: !isOpening && !reduceAnimations && (isSliding || isSwitchingTab))
    }

    private func setHeight(animated: Bool) {
        guard let target = heightTarget(for: popover.screen) else { return }
        guard animated, didEstablishHeight else {
            didEstablishHeight = true
            animatedHeight = target
            return
        }
        guard abs(target - animatedHeight) > 1 else { return }
        // A slow first layout starts the ease late.
        if isSwitchingTab { holdTabSwitch() }
        withAnimation(Motion.navigation) { animatedHeight = target }
    }

    /// Lasts longer than `Motion.navigation`.
    private func holdTabSwitch() {
        isSwitchingTab = true
        tabSwitchSettleTask?.cancel()
        tabSwitchSettleTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            isSwitchingTab = false
        }
    }

    /// The least height of the dashboard's page while the panel goes to the Sessions tab's height, or opens on that
    /// tab at the height it had before: the most the tab can have. Its rows are lazy, so a page that grew with the
    /// panel would lay them out again for each frame, and the height of rows without room is only an estimate. The
    /// panel shows the page's top.
    private var minimumPageHeight: CGFloat? {
        guard isOpening || isSwitchingTab, !isSliding, popover.dashboardTab == .sessions else { return nil }
        return MenuBarPopover.clampHeight?(.greatestFiniteMagnitude)
    }

    private func heightTarget(for screen: PopoverScreen) -> CGFloat? {
        measuredIdeal[screen, popover.dashboardTab].map { MenuBarPopover.clampHeight?($0) ?? $0 }
    }

    @ViewBuilder
    private func scrollBody(for screen: PopoverScreen) -> some View {
        switch screen {
        case .dashboard:
            DashboardContentView(
                reorderSpaceName: Self.reorderSpace,
                reorderLift: $reorderLift,
                scrollPosition: $dashboardScrollPosition
            )
        case .settings:
            SettingsScreen()
        }
    }
}

private struct MeasuredPage: Equatable {
    let height: CGFloat
    let pass: Int
}
