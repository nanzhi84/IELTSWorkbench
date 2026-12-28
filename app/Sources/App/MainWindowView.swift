import AppKit
import IELTSData
import IELTSViews
import IELTSWeb
import QuartzCore
import SwiftUI

struct MainWindowView: View {
    @ObservedObject var controller: WorkbenchController
    @State private var mountedTabs: Set<SidebarTab>
    @State private var captureCoordinator = WorkbenchCaptureCoordinator()
    @Namespace private var sidebarNamespace
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(controller: WorkbenchController) {
        self._controller = ObservedObject(wrappedValue: controller)
        self._mountedTabs = State(initialValue: [controller.selectedTab])
    }

    var body: some View {
        HStack(spacing: 0) {
            sidebarView.frame(width: DS.Space.sidebarWidth).frame(maxHeight: .infinity)
            detailSurface
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(DS.Color.canvas)
                .overlay(alignment: .top) {
                    WorkbenchRefreshHairlineOverlay(refreshingStore: controller.refreshingStore)
                }
                .overlay(alignment: .bottomTrailing) {
                    WorkbenchToastOverlay(toastStore: controller.toastStore) { controller.dismissNotice() }
                }
        }
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 1024, minHeight: 680)
        .background(DS.Color.canvas)
        .background { WindowChromeConfigurator(controller: controller, captureCoordinator: captureCoordinator) }
        .background { WorkbenchDiagnosticsSheetHost(sheetStore: controller.diagnosticsSheetStore, controller: controller) }
        .environment(\.observabilityRecorder, controller.observabilityRecorder)
        .onAppear {
            ObservabilityLifecycleBridge.shared.recorder = controller.observabilityRecorder
            controller.webController.isPracticeSurfaceVisible = (controller.selectedTab == .practice)
        }
        .onChange(of: controller.observabilityRecorder?.sessionId) { _, _ in
            ObservabilityLifecycleBridge.shared.recorder = controller.observabilityRecorder
        }
        .onChange(of: controller.selectedTab) { oldTab, newTab in
            if oldTab != newTab {
                DesktopMenuManager.shared.closeActiveMenu(animated: false)
                LocalDictionaryPopoverPresenter.shared.dismiss()
                if let window = NSApp.keyWindow ?? NSApp.mainWindow, window.firstResponder !== window { window.makeFirstResponder(nil) }
            }
            let isPractice = (newTab == .practice)
            controller.webController.isPracticeSurfaceVisible = isPractice
            mountedTabs.insert(newTab)
            if !isPractice, controller.webController.activeSelectionClip != nil { controller.webController.activeSelectionClip = nil }
        }
    }

    private var sidebarView: some View {
        VStack(alignment: .leading, spacing: DS.Space.s1) {
            ForEach(SidebarTab.primaryTabs) { tab in
                SidebarRowButton(
                    tab: tab, isSelected: controller.selectedTab == tab, indicatorNamespace: sidebarNamespace,
                    captureBadgeStore: tab == .practice ? controller.captureBadgeStore : nil,
                    action: { controller.selectedTab = tab }
                )
            }
            Spacer(minLength: 0)
            SidebarRowButton(
                tab: .settings, isSelected: controller.selectedTab == .settings, indicatorNamespace: sidebarNamespace,
                captureBadgeStore: nil,
                action: { controller.selectedTab = .settings }
            )
        }
        .padding(.horizontal, DS.Space.s3)
        .padding(.top, DS.Space.sidebarTopInset)
        .padding(.bottom, DS.Space.s3)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(DS.Color.surface)
        .obsScreen("shell.sidebar")
        .animation(DS.Motion.tabIndicatorAnimation(reduceMotion: reduceMotion), value: controller.selectedTab)
    }

    @ViewBuilder
    private var detailSurface: some View {
        if let errorDetail = controller.dbInitError, controller.databaseManager == nil {
            DatabaseInitErrorView(
                errorDetail: errorDetail,
                databasePath: controller.databasePath,
                isRetrying: controller.isDatabaseLoading,
                onRetry: { controller.retryDatabaseInitialization() },
                onRevealDirectory: { controller.revealDataDirectoryInFinder() },
                onCopyPath: {
                    controller.recordClick(controlId: "db_error_copy_path", surface: "shell.error")
                    controller.copyDatabasePathToPasteboard()
                },
                onToggleDetails: { expanded in
                    controller.recordClick(
                        controlId: "db_error_details_toggle",
                        surface: "shell.error",
                        meta: ["expanded": expanded ? "1" : "0"]
                    )
                }
            )
        } else {
            persistentTabsContainer
        }
    }

    private func isMounted(_ tab: SidebarTab) -> Bool { mountedTabs.contains(tab) || controller.selectedTab == tab }

    private var persistentTabsContainer: some View {
        let active = controller.selectedTab
        return ZStack {
            DashboardTabHost(dashboardStore: controller.dashboardStore, controller: controller)
                .tabSurface(isActive: active == .dashboard)
            if isMounted(.settings) {
                SettingsView(isActive: active == .settings)
                    .tabSurface(isActive: active == .settings)
            }
            if let db = controller.databaseManager {
                if isMounted(.practice) {
                    PracticeTabHost(
                        controller: controller, practiceStore: controller.practiceStore,
                        badgeStore: controller.captureBadgeStore, databaseManager: db, isActive: active == .practice
                    )
                    .tabSurface(isActive: active == .practice)
                }
                if isMounted(.review) {
                    ReviewTabHost(
                        controller: controller, reviewStore: controller.reviewStore, databaseManager: db, isActive: active == .review
                    )
                    .tabSurface(isActive: active == .review)
                }
                if isMounted(.clips) {
                    ClipsTabHost(controller: controller, clipsStore: controller.clipsStore, databaseManager: db, isActive: active == .clips)
                        .tabSurface(isActive: active == .clips)
                }
            } else if active != .dashboard && active != .settings {
                DSLoadingState("正在载入本地数据…").background(DS.Color.canvas).zIndex(1)
            }
        }
    }
}

private extension View {
    func tabSurface(isActive: Bool) -> some View {
        self.intentRevealActive(isActive)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(DS.Color.canvas)
            .opacity(isActive ? 1 : 0)
            .allowsHitTesting(isActive)
            .accessibilityHidden(!isActive)
            .zIndex(isActive ? 1 : 0)
    }
}

private struct WorkbenchDiagnosticsSheetHost: View {
    @ObservedObject var sheetStore: WorkbenchValueStore<Bool>
    let controller: WorkbenchController

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: sheetStore.binding) {
                DiagnosticsSheetView(controller: controller)
            }
    }
}

private struct WorkbenchRefreshHairlineOverlay: View {
    @ObservedObject var refreshingStore: WorkbenchValueStore<Bool>

    var body: some View {
        DSIndeterminateHairline(isActive: refreshingStore.value)
    }
}

private struct DatabaseInitErrorView: View {
    let errorDetail: String
    let databasePath: String
    let isRetrying: Bool
    let onRetry: () -> Void
    let onRevealDirectory: () -> Void
    let onCopyPath: () -> Void
    let onToggleDetails: (Bool) -> Void
    @State private var showErrorDetails = false

    var body: some View {
        VStack(spacing: DS.Space.s6) {
            Reicon(.warning, size: .standard, color: DS.Color.ink)
            VStack(spacing: DS.Space.s2) {
                Text("无法打开本地数据库").font(DS.Font.title).foregroundStyle(DS.Color.ink)
                Text("本地数据文件暂不可访问，已有练习记录不会被删除。可重试打开，或前往数据目录检查文件权限。")
                    .font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                    .lineSpacing(DS.Font.lineSpacingBodyMultiline).multilineTextAlignment(.center)
            }
            HStack(spacing: DS.Space.s3) {
                DSPrimaryButton(isRetrying ? "重试中…" : "重试", isDisabled: isRetrying, action: onRetry)
                    .obsControlId("db_error_retry")
                DSTextButton("打开数据目录", action: onRevealDirectory)
                    .obsControlId("db_error_reveal_dir")
            }
            DSInlineDisclosure("查看错误详情", isExpanded: $showErrorDetails) {
                VStack(alignment: .leading, spacing: DS.Space.s2) {
                    Text(errorDetail).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                        .lineSpacing(DS.Font.lineSpacingBodyMultiline).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    HStack(alignment: .center, spacing: DS.Space.s3) {
                        Text(databasePath).font(DS.Font.body).foregroundStyle(DS.Color.inkSecondary)
                            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        DSTextButton("复制路径", muted: true, flushRail: .trailing, slotHeight: DS.Font.lh20, action: onCopyPath)
                            .obsControlId("db_error_copy_path")
                            .obsSkipAutoClick(true)
                            .fixedSize()
                    }
                }
                .padding(.top, DS.Space.s1)
            }
            .obsControlId("db_error_details_toggle")
            .obsSkipAutoClick(true)
            .frame(maxWidth: 440, alignment: .leading)
            .onChange(of: showErrorDetails) { _, expanded in
                onToggleDetails(expanded)
            }
        }
        .frame(maxWidth: 480).padding(DS.Space.pageInset)
        .frame(maxWidth: .infinity, maxHeight: .infinity).background(DS.Color.canvas)
        .overlay(alignment: .top) { DSIndeterminateHairline(isActive: isRetrying) }
        .obsScreen("shell.error")
    }
}

private struct WorkbenchToastOverlay: View {
    @ObservedObject var toastStore: WorkbenchToastStore
    let onDismiss: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private static func toastKindName(_ kind: DSStatusPill.Kind) -> String {
        switch kind {
        case .info: "info"
        case .success: "success"
        case .error: "error"
        }
    }

    var body: some View {
        Group {
            if let toast = toastStore.activeToast {
                DSStatusPill(
                    message: toast.message, kind: toast.kind,
                    actionTitle: toast.actionTitle,
                    onAction: toast.onAction.map { handler in
                        {
                            onDismiss()
                            handler()
                        }
                    },
                    onDismiss: onDismiss
                )
                .obsScreen("shell.toast")
                .obsEntityContext([
                    "toast_kind": Self.toastKindName(toast.kind),
                    "has_action": toast.actionTitle != nil ? "1" : "0",
                ])
                .padding(.trailing, DS.Space.s6)
                .padding(.bottom, DS.Space.s6)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: toastStore.activeToast)
    }
}

private struct PracticeSidebarIndicatorDot: View {
    @ObservedObject var badgeStore: WorkbenchValueStore<Int>

    var body: some View {
        if badgeStore.value > 0 {
            HStack(spacing: DS.Space.s1) {
                if badgeStore.value > 1 {
                    Text("\(badgeStore.value)")
                        .font(DS.Font.bodyStrongTabular)
                        .foregroundStyle(DS.Color.accent)
                }
                Circle().fill(DS.Color.accent).frame(width: DS.Space.s2, height: DS.Space.s2)
            }
            .fixedSize()
            .help("有 \(badgeStore.value) 份练习待确认存入")
            .accessibilityLabel("有 \(badgeStore.value) 条待确认抓取")
        }
    }
}

private struct DashboardTabHost: View {
    @ObservedObject var dashboardStore: WorkbenchDashboardStore
    let controller: WorkbenchController

    var body: some View {
        DashboardView(
            snapshot: dashboardStore.snapshot, preparedModel: dashboardStore.preparedModel,
            isLoading: dashboardStore.isLoadingInitial,
            observabilityRecorder: controller.observabilityRecorder,
            onOpenPractice: { controller.openPracticeFromDashboard(skill: $0) },
            onOpenPendingReview: { controller.openPendingReviewItem($0) },
            onOpenPendingCaptures: { controller.openPracticePendingCaptures() },
            onOpenClips: { controller.openClipsFromDashboard() }
        )
    }
}

private struct PracticeTabHost: View {
    let controller: WorkbenchController
    @ObservedObject var practiceStore: WorkbenchValueStore<CaptureDraft?>
    @ObservedObject var badgeStore: WorkbenchValueStore<Int>
    let databaseManager: DatabaseManager
    let isActive: Bool

    var body: some View {
        PracticeStudioView(
            controller: controller.webController, databaseManager: databaseManager,
            observabilityRecorder: controller.observabilityRecorder,
            presentedDraft: practiceStore.binding, isActive: isActive, pendingAutoCaptureCount: badgeStore.binding,
            onCaptureSaved: { controller.notifyCaptureSaved(skill: $0, fingerprint: $1) },
            onClipSaved: { controller.notifyExternalClipSaved() },
            onClipRemoved: { controller.notifyExternalClipRemoved() },
            onShowNotice: { controller.showNotice($0, kind: $1, sourceModule: "practice") }
        )
    }
}

private struct ReviewTabHost: View {
    let controller: WorkbenchController
    @ObservedObject var reviewStore: WorkbenchReviewStore
    let databaseManager: DatabaseManager
    let isActive: Bool

    var body: some View {
        ReviewView(
            databaseManager: databaseManager,
            selectedSegment: Binding(
                get: { reviewStore.selectedSegment },
                set: {
                    reviewStore.setSelectedSegment($0)
                    controller.updateHangReviewSegment($0)
                }
            ),
            listeningErrorFilter: Binding(get: { reviewStore.listeningErrorFilter }, set: { reviewStore.setListeningErrorFilter($0) }),
            readingErrorFilter: Binding(get: { reviewStore.readingErrorFilter }, set: { reviewStore.setReadingErrorFilter($0) }),
            refreshToken: reviewStore.refreshVersion, isActive: isActive, navigationRequest: reviewStore.navigationRequest,
            observabilityRecorder: controller.observabilityRecorder,
            onDataMutated: { controller.notifyDomainMutated(affectsDashboard: true) },
            onClipSaved: { controller.notifyExternalClipSaved() },
            onClipRemoved: { controller.notifyExternalClipRemoved() },
            onShowNotice: { controller.showNotice($0, kind: $1, sourceModule: "review") }
        )
    }
}

private struct ClipsTabHost: View {
    let controller: WorkbenchController
    @ObservedObject var clipsStore: WorkbenchClipsStore
    let databaseManager: DatabaseManager
    let isActive: Bool

    var body: some View {
        VocabClipsView(
            databaseManager: databaseManager, refreshToken: clipsStore.refreshVersion, isActive: isActive,
            observabilityRecorder: controller.observabilityRecorder,
            onClipsMutated: { controller.notifyDomainMutated(affectsDashboard: $0) },
            onShowNotice: { controller.showNotice($0, kind: $1, sourceModule: "clips") }
        )
    }
}

private struct SidebarRowButton: View {
    let tab: SidebarTab
    let isSelected: Bool
    let indicatorNamespace: Namespace.ID
    let captureBadgeStore: WorkbenchValueStore<Int>?
    let action: () -> Void
    @State private var isHovered = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        DSPressableButton(action: action) { isPressed in
            let engaged = isSelected || isHovered || isPressed
            let shape = RoundedRectangle(cornerRadius: DS.Radius.r8, style: .continuous)
            let hoverFill = isPressed ? DS.Color.fillPressed : (isHovered ? DS.Color.fillHover : Color.clear)
            HStack(spacing: DS.Space.s3) {
                Reicon(tab.icon, color: engaged ? DS.Color.ink : DS.Color.inkSecondary)
                Text(tab.title).font(isSelected ? DS.Font.bodyStrong : DS.Font.body)
                    .foregroundStyle(engaged ? DS.Color.ink : DS.Color.inkSecondary)
                Spacer(minLength: 0)
                if let captureBadgeStore {
                    PracticeSidebarIndicatorDot(badgeStore: captureBadgeStore)
                }
            }
            .padding(.horizontal, DS.Space.s3)
            .frame(height: DS.Space.sidebarRowHeight)
            .background {
                ZStack {
                    if !isSelected {
                        shape.fill(hoverFill).animation(DS.Motion.hoverAnimation(reduceMotion: reduceMotion), value: isHovered)
                    } else {
                        shape.fill(DS.Color.fillSelected)
                            .matchedGeometryEffect(id: "sidebar-active-pill", in: indicatorNamespace)
                            .transition(.identity)
                    }
                }
            }
            .contentShape(shape)
        }
        .onHover { if isHovered != $0 { isHovered = $0 } }
        .obsControlId("sidebar_tab_\(tab.rawValue)")
        .obsEntityContext(["tab": tab.rawValue, "was_selected": isSelected ? "1" : "0"])
        .help(tab.title)
        .accessibilityLabel(tab.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

private struct WindowChromeConfigurator: NSViewRepresentable {
    let controller: WorkbenchController
    let captureCoordinator: WorkbenchCaptureCoordinator

    final class Coordinator {
        var configuredWindowNumber: Int?
        var hasScheduledFirstFrame = false
        private var observers: [NSObjectProtocol] = []
        private var lastReportedVisibility: Bool?
        deinit { removeObservers() }

        func removeObservers() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
        }

        private func observe(_ names: [Notification.Name], object: AnyObject?, handler: @escaping @MainActor () -> Void) {
            observers += names.map {
                NotificationCenter.default.addObserver(forName: $0, object: object, queue: .main) { _ in MainActor.assumeIsolated(handler) }
            }
        }

        @MainActor
        func observeVisibility(of window: NSWindow, controller: WorkbenchController) {
            removeObservers()
            let report: @MainActor () -> Void = { [weak self, weak window, weak controller] in
                guard let self, let window, let controller else { return }
                let visible = !NSApp.isHidden && !window.isMiniaturized
                guard self.lastReportedVisibility != visible else { return }
                self.lastReportedVisibility = visible
                controller.handleWindowVisibilityChanged(isVisible: visible)
            }
            observe([NSWindow.didMiniaturizeNotification, NSWindow.didDeminiaturizeNotification], object: window, handler: report)
            observe([NSApplication.didHideNotification, NSApplication.didUnhideNotification], object: NSApp, handler: report)
            observe([NSApplication.didBecomeActiveNotification], object: NSApp) { [weak controller] in
                controller?.handleAppDidBecomeActive()
            }
            controller.syncObservedAppActivity(NSApp.isActive)
            report()
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView {
        let view = NSView(frame: .zero)
        configureIfNeeded(for: view, coordinator: context.coordinator)
        return view
    }
    func updateNSView(_ nsView: NSView, context: Context) { configureIfNeeded(for: nsView, coordinator: context.coordinator) }

    private func configureIfNeeded(for view: NSView, coordinator: Coordinator) {
        if let window = view.window { applyOnce(to: window, coordinator: coordinator) }
        else {
            DispatchQueue.main.async { [weak view, weak coordinator] in
                if let window = view?.window, let coordinator { applyOnce(to: window, coordinator: coordinator) }
            }
        }
    }

    private func applyOnce(to window: NSWindow, coordinator: Coordinator) {
        if coordinator.configuredWindowNumber != window.windowNumber {
            coordinator.configuredWindowNumber = window.windowNumber
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.styleMask.insert(.fullSizeContentView)
            window.isMovableByWindowBackground = false
            coordinator.observeVisibility(of: window, controller: controller)
        }
        if !coordinator.hasScheduledFirstFrame {
            coordinator.hasScheduledFirstFrame = true
            let targetController = controller
            CATransaction.begin()
            CATransaction.setCompletionBlock { [weak targetController] in
                DispatchQueue.main.async { [weak targetController] in targetController?.notifyFirstFrameRendered() }
            }
            CATransaction.commit()
        }
        captureCoordinator.attach(window: window, controller: controller)
    }
}
