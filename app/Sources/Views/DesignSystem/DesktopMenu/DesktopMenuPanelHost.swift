import AppKit
import IELTSData
import SwiftUI

@MainActor
public final class DesktopMenuDebugBridge {
    public static let shared = DesktopMenuDebugBridge()
    public var debugOverlayOverride: Bool?
    private let envDebugOverlayEnabled: Bool
    private var triggers: [String: () -> Void] = [:]

    public var isDebugOverlayEnabled: Bool { debugOverlayOverride ?? envDebugOverlayEnabled }
    public var registeredDebugIds: [String] { triggers.keys.sorted() }

    private init() {
        let raw = ProcessInfo.processInfo.environment["IELTS_MENU_DEBUG"]?.dsTrimmed.lowercased()
        self.envDebugOverlayEnabled = raw == "1" || raw == "true" || raw == "yes"
    }

    internal func register(debugId: String?, openAction: @escaping () -> Void) { if let id = debugId?.dsNonEmpty { triggers[id] = openAction } }
    internal func unregister(debugId: String?) { if let id = debugId?.dsNonEmpty { triggers.removeValue(forKey: id) } }

    @discardableResult
    public func openMenu(
        debugId: String, expandFirstSubmenu: Bool = false, expandDepth: Int? = nil, showSampleSafeTriangle: Bool = false
    ) -> Bool {
        guard let openAction = triggers[debugId] else { return false }
        openAction()
        guard let session = DesktopMenuManager.shared.activeSession else { return false }
        session.expandProgrammatically(
            expandFirstSubmenu: expandFirstSubmenu, expandDepth: expandDepth, showSampleSafeTriangle: showSampleSafeTriangle
        )
        return true
    }

    public func closeActiveMenu() { DesktopMenuManager.shared.closeActiveMenu(animated: false) }
}

@MainActor
public final class DesktopMenuManager {
    public static let shared = DesktopMenuManager()
    internal private(set) var activeSession: DesktopMenuSession?
    private init() {}

    public func isMenuOpen(triggerId: UUID) -> Bool { activeSession?.triggerId == triggerId }
    public var activePanelWindows: [NSWindow] { activeSession?.allFloatingWindows ?? [] }

    public func openMenu(
        triggerId: UUID, nodes: [DesktopMenuNode], triggerView: NSView,
        alignment: DesktopMenuAlignment = .leading, anchorOutsets: NSEdgeInsets = NSEdgeInsetsZero,
        obsMenuId: String? = nil, obsSurface: String = "", obsEntityContext: [String: String] = [:],
        obsOpenTrigger: String = "click",
        onClosed: (() -> Void)? = nil
    ) {
        closeActiveMenu(animated: false, reason: "replaced")
        guard let hostWindow = triggerView.window else { return }
        let flattened = DesktopMenuBuilder.autoFlattened(nodes)
        guard !flattened.isEmpty else { return }
        let resolvedMenuId = obsMenuId?.dsNonEmpty ?? "menu"
        let session = DesktopMenuSession(
            triggerId: triggerId, hostWindow: hostWindow, triggerView: triggerView,
            alignment: alignment, anchorOutsets: anchorOutsets, rootNodes: flattened,
            obsMenuId: resolvedMenuId, obsSurface: obsSurface, obsEntityContext: obsEntityContext
        ) { [weak self] closedId in
            if self?.activeSession?.triggerId == closedId { self?.activeSession = nil }
            onClosed?()
        }
        activeSession = session
        session.presentRoot()
        session.recordMenuEvent(
            action: "open",
            extraMeta: [
                "trigger": obsOpenTrigger,
                "item_count": "\(flattened.count)",
            ]
        )
    }

    public func closeActiveMenu(animated: Bool = false, reason: String = "programmatic") {
        guard let current = activeSession else { return }
        activeSession = nil
        current.closeAll(animated: animated, reason: reason)
    }
}

@MainActor
internal final class DesktopMenuSession {
    private static let shadowPad: CGFloat = 28
    private enum TimerSlot: Hashable { case open(Int), close(Int), dwell(Int) }
    private enum ClosePhase { case open, closing, closed }
    private struct Level {
        let panel: BorderlessMenuPanel
        let state: DesktopMenuLevelViewState
        let logicalFrame: CGRect
        let parentRowId: String?
    }

    let triggerId: UUID
    private weak var hostWindow: NSWindow?
    private weak var triggerView: NSView?
    private let alignment: DesktopMenuAlignment
    private let anchorOutsets: NSEdgeInsets
    private let rootNodes: [DesktopMenuNode]
    private let obsMenuId: String
    private let obsSurface: String
    private let obsEntityContext: [String: String]
    private let onClosed: (UUID) -> Void

    private var levels: [Level] = []
    private var triangles: [Int: DesktopMenuSafeAimTriangle] = [:]
    private var lastPointer: [Int: (rowId: String, point: CGPoint)] = [:]
    private var pendingOpenRow: [Int: String] = [:]
    private var timers: [TimerSlot: Task<Void, Never>] = [:]
    private var closeFadeTask: Task<Void, Never>?
    private var eventMonitor: Any?
    private var resignObserver: NSObjectProtocol?
    private var debugOverlay: (panel: BorderlessMenuPanel, canvas: SafeAimDebugCanvasView)?
    private var phase: ClosePhase = .open
    private var didRecordSelection = false
    private var didRecordDismiss = false

    var allFloatingWindows: [NSWindow] { levels.map(\.panel) + (debugOverlay.map { [$0.panel] } ?? []) }
    private var reduceMotion: Bool { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion }

    init(
        triggerId: UUID, hostWindow: NSWindow, triggerView: NSView, alignment: DesktopMenuAlignment,
        anchorOutsets: NSEdgeInsets = NSEdgeInsetsZero, rootNodes: [DesktopMenuNode],
        obsMenuId: String = "menu", obsSurface: String = "", obsEntityContext: [String: String] = [:],
        onClosed: @escaping (UUID) -> Void
    ) {
        self.triggerId = triggerId
        self.hostWindow = hostWindow
        self.triggerView = triggerView
        self.alignment = alignment
        self.anchorOutsets = anchorOutsets
        self.rootNodes = rootNodes
        self.obsMenuId = obsMenuId
        self.obsSurface = obsSurface
        self.obsEntityContext = obsEntityContext
        self.onClosed = onClosed
    }

    func recordMenuEvent(action: String, extraMeta: [String: String] = [:]) {
        guard let recorder = ObservabilityLifecycleBridge.shared.recorder else { return }
        var meta = obsEntityContext
        meta["menu_id"] = obsMenuId
        meta["action"] = action
        for (k, v) in extraMeta { meta[k] = v }
        let (entityType, entityId) = ObsContextHelper.resolveEntity(from: obsEntityContext)
        recorder.recordClick(
            controlId: obsMenuId,
            surface: obsSurface,
            eventType: .menuAction,
            entityType: entityType ?? "menu",
            entityId: entityId ?? obsMenuId,
            meta: meta
        )
    }

    deinit {
        timers.values.forEach { $0.cancel() }
        closeFadeTask?.cancel()
        WindowKeyDownMonitor.removeMonitorSafely(eventMonitor)
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        let lingering: [NSWindow] = levels.map(\.panel).reversed() + (debugOverlay.map { [$0.panel] } ?? [])
        let host = hostWindow
        if !lingering.isEmpty { Task { @MainActor in Self.detachWindows(lingering, from: host) } }
    }

    private static func detachWindows(_ windows: [NSWindow], from host: NSWindow?) {
        for w in windows {
            host?.removeChildWindow(w)
            w.orderOut(nil)
        }
    }

    private func attachPanel(_ panel: NSWindow, to host: NSWindow) {
        host.addChildWindow(panel, ordered: .above)
        panel.orderFront(nil)
    }

    private func clearDebugOverlay() {
        guard let overlay = debugOverlay else { return }
        Self.detachWindows([overlay.panel], from: hostWindow)
        debugOverlay = nil
    }

    private func firstEnabledRowId(in model: DesktopMenuLevelModel) -> String? { model.flatRows.first { !$0.isDisabled }?.id }

    private func arm(_ slot: TimerSlot, delay: Duration, action: @escaping @MainActor (DesktopMenuSession) -> Void) {
        timers[slot]?.cancel()
        timers[slot] = Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay, clock: .suspending)
            guard !Task.isCancelled, let self, self.phase == .open else { return }
            self.timers[slot] = nil
            action(self)
        }
    }

    private func cancel(_ slot: TimerSlot) {
        timers.removeValue(forKey: slot)?.cancel()
        if case .open(let level) = slot { pendingOpenRow.removeValue(forKey: level) }
    }

    private func armCloseIfNeeded(_ levelIdx: Int) {
        guard timers[.close(levelIdx)] == nil else { return }
        arm(.close(levelIdx), delay: .milliseconds(300)) { $0.closeSubmenus(fromLevel: levelIdx) }
    }

    private func triggerScreenRect(_ tv: NSView, in win: NSWindow) -> CGRect {
        let b = win.convertToScreen(tv.convert(tv.bounds, to: nil))
        return CGRect(
            x: b.minX - anchorOutsets.left, y: b.minY - anchorOutsets.bottom,
            width: b.width + anchorOutsets.left + anchorOutsets.right,
            height: b.height + anchorOutsets.top + anchorOutsets.bottom
        )
    }

    func presentRoot() {
        guard phase == .open, let hostWindow, let triggerView else { return }
        let model = DesktopMenuLevelModel(nodes: rootNodes)
        let raw = DesktopMenuSafeAimGeometry.rootMenuFrame(
            triggerRectInScreen: triggerScreenRect(triggerView, in: hostWindow),
            menuSize: CGSize(width: model.width, height: model.panelHeight),
            visibleBounds: visibleBounds(for: hostWindow), alignment: alignment
        )
        let level = makeLevel(index: 0, model: model, rawFrame: raw, parentRowId: nil, hostWindow: hostWindow)
        levels = [level]
        attachPanel(level.panel, to: hostWindow)
        if reduceMotion { level.state.set(\.isVisible, to: true) }
        else { DispatchQueue.main.async { [weak state = level.state] in state?.set(\.isVisible, to: true) } }

        resignObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didResignKeyNotification, object: hostWindow, queue: .main
        ) { [weak self] _ in Task { @MainActor [weak self] in self?.closeAll(animated: false, reason: "window_resign") } }

        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDown, .rightMouseDown, .keyDown]) {
            [weak self] event in
            guard let self, self.phase == .open else { return event }
            switch event.type {
            case .mouseMoved:
                self.handlePointerMoved(NSEvent.mouseLocation)
                return event
            case .leftMouseDown, .rightMouseDown:
                let pt = NSEvent.mouseLocation
                guard !self.levels.contains(where: { $0.logicalFrame.contains(pt) }) else { return event }
                let inTrigger = self.triggerView.flatMap { tv in
                    self.hostWindow.map { self.triggerScreenRect(tv, in: $0).contains(pt) }
                } ?? false
                self.closeAll(animated: false, reason: inTrigger ? "trigger_click" : "outside_click")
                return inTrigger ? nil : event
            case .keyDown: return self.handleKeyDown(event) ? nil : event
            default: return event
            }
        }
    }

    func closeAll(animated: Bool, reason: String = "programmatic") {
        guard phase != .closed else { return }
        if !didRecordDismiss && !didRecordSelection {
            didRecordDismiss = true
            recordMenuEvent(action: "dismiss", extraMeta: ["reason": reason])
        }
        let wasClosing = phase == .closing
        phase = .closing
        timers.values.forEach { $0.cancel() }
        timers.removeAll()
        pendingOpenRow.removeAll()
        closeFadeTask?.cancel()
        closeFadeTask = nil
        if let m = eventMonitor { NSEvent.removeMonitor(m) }
        eventMonitor = nil
        if let o = resignObserver { NotificationCenter.default.removeObserver(o) }
        resignObserver = nil
        clearDebugOverlay()
        lastPointer.removeAll()

        let activeLevels = levels
        let host = hostWindow
        let finishClose: () -> Void = { [weak self] in
            guard let self, self.phase != .closed else { return }
            self.phase = .closed
            Self.detachWindows(activeLevels.reversed().map(\.panel), from: host)
            self.levels.removeAll()
            self.triangles.removeAll()
            if DesktopMenuManager.shared.activeSession == nil,
               let tv = self.triggerView, let hw = self.hostWindow { hw.makeFirstResponder(tv) }
            self.onClosed(self.triggerId)
        }
        guard animated && !reduceMotion && !wasClosing else { return finishClose() }
        activeLevels.forEach { $0.state.set(\.isVisible, to: false) }
        closeFadeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(100), clock: .suspending)
            guard !Task.isCancelled, self != nil else { return }
            finishClose()
        }
    }

    func expandProgrammatically(expandFirstSubmenu: Bool, expandDepth: Int?, showSampleSafeTriangle: Bool) {
        guard phase == .open else { return }
        let maxDepth = expandDepth.map { max(0, $0) } ?? (expandFirstSubmenu ? 2 : 0)
        for levelIdx in 0..<maxDepth where levelIdx < levels.count {
            let level = levels[levelIdx]
            let subs = expandFirstSubmenu ? level.state.model.flatRows.filter { $0.hasSubmenu && !$0.isDisabled } : []
            let deep = (maxDepth - levelIdx >= 2) ? subs.first { $0.submenuChildren.map(Self.hasNestedSubmenu) == true } : nil
            guard let row = deep ?? subs.first, let children = row.submenuChildren else { break }
            level.state.set(\.highlightedRowId, to: row.id)
            openSubmenuImmediately(parentLevel: levelIdx, row: row, children: children, focusFirstChild: false)
            if showSampleSafeTriangle, levelIdx + 1 < levels.count {
                let child = levels[levelIdx + 1]
                let rr = level.state.model.rowScreenRect(at: row.flatIndex, in: level.logicalFrame)
                let anchorX = child.logicalFrame.minX >= level.logicalFrame.maxX - 1 ? rr.minX + 48 : rr.maxX - 48
                triangles[levelIdx] = makeTriangle(levelIdx, row.id, CGPoint(x: anchorX, y: rr.midY), level, child)
            }
        }
        refreshDebugOverlay()
    }

    private func makeTriangle(
        _ levelIdx: Int, _ rowId: String, _ anchor: CGPoint, _ parent: Level, _ child: Level
    ) -> DesktopMenuSafeAimTriangle {
        DesktopMenuSafeAimTriangle(
            levelIndex: levelIdx, parentRowId: rowId, anchorPoint: anchor,
            parentMenuFrame: parent.logicalFrame, submenuFrame: child.logicalFrame,
            opensRight: child.logicalFrame.minX >= parent.logicalFrame.maxX - 1
        )
    }

    private static func hasNestedSubmenu(_ nodes: [DesktopMenuNode]) -> Bool {
        nodes.contains {
            if case .submenu = $0 { return true }
            if case .group(_, let items) = $0 { return hasNestedSubmenu(items) }
            return false
        }
    }

    private func activateTriangle(_ triangle: DesktopMenuSafeAimTriangle, at point: CGPoint) {
        let levelIdx = triangle.levelIndex
        triangles[levelIdx] = triangle.reanchored(to: point)
        cancel(.close(levelIdx + 1))
        arm(.dwell(levelIdx), delay: .milliseconds(400)) { s in
            s.triangles.removeValue(forKey: levelIdx)
            s.cancel(.dwell(levelIdx))
            s.handlePointerMoved(NSEvent.mouseLocation)
        }
        refreshDebugOverlay()
    }

    private func handlePointerMoved(_ pt: CGPoint) {
        guard !levels.isEmpty else { return }
        let frames = levels.map(\.logicalFrame)
        let deepest = DesktopMenuSafeAimGeometry.deepestLevelContaining(point: pt, levelFrames: frames)

        if let deepest {
            for k in 0...deepest { cancel(.close(k)) }
            if deepest > 0, let parentId = levels[deepest].parentRowId {
                levels[deepest - 1].state.set(\.highlightedRowId, to: parentId)
                levels[deepest - 1].state.set(\.expandedSubmenuRowId, to: parentId)
            }
        }

        if let triLevel = DesktopMenuSafeAimGeometry.activeTriangleLevelForPointer(
            point: pt, levelFrames: frames, trianglesByLevel: triangles
        ), let tri = triangles[triLevel] {
            guard DesktopMenuSafeAimGeometry.exceedsJitterDeadzone(from: tri.anchorPoint, to: pt) else { return }
            if tri.contains(pt) { return activateTriangle(tri, at: pt) }
            triangles.removeValue(forKey: triLevel)
            cancel(.dwell(triLevel))
        }

        guard let levelIdx = deepest else {
            for k in 1..<levels.count { armCloseIfNeeded(k) }
            return refreshDebugOverlay()
        }

        let level = levels[levelIdx]
        guard let rowIdx = level.state.model.rowIndex(
            atScreenPoint: pt, in: level.logicalFrame, scrollOffsetY: level.state.scrollOffsetY
        ) else { return }
        let row = level.state.model.flatRows[rowIdx]

        if levelIdx + 1 < levels.count, let expandedId = levels[levelIdx + 1].parentRowId {
            if row.id == expandedId {
                lastPointer[levelIdx] = (row.id, pt)
                level.state.set(\.highlightedRowId, to: row.id)
                cancel(.close(levelIdx + 1))
                cancel(.open(levelIdx))
                return refreshDebugOverlay()
            }
            if let prev = lastPointer[levelIdx], prev.rowId == expandedId {
                let candidate = makeTriangle(levelIdx, expandedId, prev.point, level, levels[levelIdx + 1])
                if candidate.isMovingTowardSubmenu(pt) && candidate.contains(pt) { return activateTriangle(candidate, at: pt) }
            }
            level.state.set(\.expandedSubmenuRowId, to: nil)
            armCloseIfNeeded(levelIdx + 1)
        }

        level.state.set(\.highlightedRowId, to: row.id)
        lastPointer[levelIdx] = (row.id, pt)
        guard let children = row.submenuChildren, !row.isDisabled else {
            cancel(.open(levelIdx))
            return refreshDebugOverlay()
        }
        if pendingOpenRow[levelIdx] != row.id || timers[.open(levelIdx)] == nil {
            cancel(.open(levelIdx))
            pendingOpenRow[levelIdx] = row.id
            arm(.open(levelIdx), delay: .milliseconds(150)) { s in
                s.pendingOpenRow.removeValue(forKey: levelIdx)
                guard levelIdx < s.levels.count, s.levels[levelIdx].state.highlightedRowId == row.id else { return }
                s.openSubmenuImmediately(parentLevel: levelIdx, row: row, children: children, focusFirstChild: false)
            }
        }
        refreshDebugOverlay()
    }

    private func openSubmenuImmediately(
        parentLevel: Int, row: DesktopMenuRowModel, children: [DesktopMenuNode], focusFirstChild: Bool
    ) {
        guard phase == .open, let hostWindow, parentLevel < levels.count else { return }
        cancel(.open(parentLevel))
        cancel(.close(parentLevel + 1))

        if parentLevel + 1 < levels.count, levels[parentLevel + 1].parentRowId == row.id {
            levels[parentLevel].state.set(\.expandedSubmenuRowId, to: row.id)
            if focusFirstChild {
                let child = levels[parentLevel + 1]
                child.state.set(\.highlightedRowId, to: firstEnabledRowId(in: child.state.model))
            }
            return
        }

        let parent = levels[parentLevel]
        let childModel = DesktopMenuLevelModel(nodes: children)
        guard !childModel.flatRows.isEmpty else { return }
        let parentRowRect = parent.state.model.rowScreenRect(
            at: row.flatIndex, in: parent.logicalFrame, scrollOffsetY: parent.state.scrollOffsetY
        )
        let rawChildFrame = DesktopMenuSafeAimGeometry.submenuFrame(
            parentMenuFrame: parent.logicalFrame, parentRowFrameInScreen: parentRowRect,
            submenuSize: CGSize(width: childModel.width, height: childModel.panelHeight),
            visibleBounds: visibleBounds(for: hostWindow)
        )
        let newChild = makeLevel(
            index: parentLevel + 1, model: childModel, rawFrame: rawChildFrame, parentRowId: row.id, hostWindow: hostWindow
        )
        newChild.state.set(\.isVisible, to: true)
        if focusFirstChild { newChild.state.set(\.highlightedRowId, to: firstEnabledRowId(in: childModel)) }

        attachPanel(newChild.panel, to: hostWindow)
        let obsolete = detachLevels(from: parentLevel + 1, deferDetach: true)
        levels.append(newChild)
        parent.state.set(\.expandedSubmenuRowId, to: row.id)
        Self.detachWindows(obsolete, from: hostWindow)
        refreshDebugOverlay()
    }

    private func closeSubmenus(fromLevel levelIdx: Int) {
        guard levelIdx > 0, levelIdx < levels.count else { return }
        let parent = levelIdx - 1
        if let parentId = levels[levelIdx].parentRowId, levels[parent].state.highlightedRowId == parentId,
           levels[parent].logicalFrame.contains(NSEvent.mouseLocation) { return }
        _ = detachLevels(from: levelIdx, deferDetach: false)
        levels[parent].state.set(\.expandedSubmenuRowId, to: nil)
        refreshDebugOverlay()
    }

    private func detachLevels(from startLevel: Int, deferDetach: Bool) -> [NSWindow] {
        let removedPanels: [NSWindow] = levels[startLevel...].reversed().map(\.panel)
        for k in startLevel..<levels.count {
            for slot in [TimerSlot.open(k), .close(k), .dwell(k)] { cancel(slot) }
            triangles.removeValue(forKey: k)
            lastPointer.removeValue(forKey: k)
        }
        triangles.removeValue(forKey: startLevel - 1)
        cancel(.dwell(startLevel - 1))
        levels.removeSubrange(startLevel..<levels.count)
        if !deferDetach { Self.detachWindows(removedPanels, from: hostWindow) }
        return removedPanels
    }

    private func handleKeyDown(_ event: NSEvent) -> Bool {
        guard !levels.isEmpty else { return false }
        let activeIdx = levels.count - 1
        let active = levels[activeIdx]
        let rows = active.state.model.flatRows
        let hiIdx = active.state.highlightedRowId.flatMap { id in rows.firstIndex { $0.id == id } }
        let highlighted = hiIdx.map { rows[$0] }

        switch event.keyCode {
        case 53: closeAll(animated: false, reason: "escape")
        case 126, 125:
            let enabled = rows.filter { !$0.isDisabled }
            guard !enabled.isEmpty else { return true }
            let delta = event.keyCode == 126 ? -1 : 1
            let idx = active.state.highlightedRowId.flatMap { cur in enabled.firstIndex { $0.id == cur } }
            let nextId = idx.map { enabled[($0 + delta + enabled.count) % enabled.count].id }
                ?? (delta >= 0 ? enabled.first?.id : enabled.last?.id)
            active.state.set(\.highlightedRowId, to: nextId)
        case 124:
            if let row = highlighted, let children = row.submenuChildren, !row.isDisabled {
                openSubmenuImmediately(parentLevel: activeIdx, row: row, children: children, focusFirstChild: true)
            }
        case 123:
            if activeIdx > 0 {
                let parentId = active.parentRowId
                closeSubmenus(fromLevel: activeIdx)
                if let parentId { levels[activeIdx - 1].state.set(\.highlightedRowId, to: parentId) }
            }
        case 36, 76, 49:
            if let row = highlighted, !row.isDisabled { handleRowActivation(row, inLevel: activeIdx, trigger: "keyboard") }
        default:
            guard let chars = event.charactersIgnoringModifiers?.dsTrimmed, chars.count == 1,
                  let target = chars.lowercased().first, !rows.isEmpty else { return false }
            let start = hiIdx.map { ($0 + 1) % rows.count } ?? 0
            guard let match = (0..<rows.count).lazy.map({ rows[(start + $0) % rows.count] })
                .first(where: { !$0.isDisabled && $0.title.lowercased().first == target }) else { return false }
            active.state.set(\.highlightedRowId, to: match.id)
        }
        return true
    }

    private func handleRowActivation(_ row: DesktopMenuRowModel, inLevel levelIdx: Int, trigger: String) {
        switch row.kind {
        case .action(let action):
            didRecordSelection = true
            recordMenuEvent(
                action: "select",
                extraMeta: [
                    "item_id": row.id,
                    "item_title": row.title,
                    "trigger": trigger,
                    "is_on": row.isChecked ? "1" : "0",
                    "level": "\(levelIdx)",
                ]
            )
            action()
            closeAll(animated: true, reason: "selected")
        case .submenu(let children):
            openSubmenuImmediately(parentLevel: levelIdx, row: row, children: children, focusFirstChild: true)
        }
    }

    private func makeLevel(
        index: Int, model: DesktopMenuLevelModel, rawFrame: CGRect, parentRowId: String?, hostWindow: NSWindow
    ) -> Level {
        let logicalFrame = CGRect(origin: CGPoint(x: rawFrame.minX.rounded(), y: rawFrame.minY.rounded()), size: rawFrame.size)
        let state = DesktopMenuLevelViewState(model: model)
        let panelFrame = logicalFrame.insetBy(dx: -Self.shadowPad, dy: -Self.shadowPad)
        let panel = BorderlessMenuPanel(contentRect: panelFrame, hostWindow: hostWindow, levelOffset: 1, ignoresMouse: false)
        let hostView = NSHostingView(rootView: DesktopMenuLevelView(
            state: state, shadowPadding: Self.shadowPad, reduceMotion: reduceMotion
        ) { [weak self] in self?.handleRowActivation($0, inLevel: index, trigger: "mouse") })
        hostView.frame = NSRect(origin: .zero, size: panelFrame.size)
        panel.contentView = hostView
        return Level(panel: panel, state: state, logicalFrame: logicalFrame, parentRowId: parentRowId)
    }

    private func visibleBounds(for hostWindow: NSWindow) -> CGRect {
        if let inter = (hostWindow.screen ?? NSScreen.main).map({ hostWindow.frame.intersection($0.visibleFrame) }),
           !inter.isNull && inter.width >= 320 && inter.height >= 240 { return inter }
        return hostWindow.frame
    }

    private func refreshDebugOverlay() {
        guard DesktopMenuDebugBridge.shared.isDebugOverlayEnabled, let hostWindow, !triangles.isEmpty else {
            return clearDebugOverlay()
        }
        let tris = Array(triangles.values)
        let overlayFrame = tris.reduce(tris[0].parentMenuFrame.union(tris[0].submenuFrame)) {
            $0.union($1.parentMenuFrame).union($1.submenuFrame).union(CGRect(origin: $1.anchorPoint, size: .zero))
        }.insetBy(dx: -12, dy: -12)
        let canvas: SafeAimDebugCanvasView
        if let existing = debugOverlay {
            existing.panel.setFrame(overlayFrame, display: true)
            canvas = existing.canvas
        } else {
            let panel = BorderlessMenuPanel(contentRect: overlayFrame, hostWindow: hostWindow, levelOffset: 2, ignoresMouse: true)
            canvas = SafeAimDebugCanvasView(frame: NSRect(origin: .zero, size: overlayFrame.size))
            canvas.autoresizingMask = [.width, .height]
            panel.contentView = canvas
            attachPanel(panel, to: hostWindow)
            debugOverlay = (panel, canvas)
        }
        canvas.triangles = tris
        canvas.overlayOrigin = overlayFrame.origin
        canvas.needsDisplay = true
    }
}

private final class BorderlessMenuPanel: NSPanel {
    init(contentRect: NSRect, hostWindow: NSWindow, levelOffset: Int, ignoresMouse: Bool) {
        super.init(contentRect: contentRect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        hasShadow = false
        appearance = hostWindow.effectiveAppearance
        level = NSWindow.Level(rawValue: hostWindow.level.rawValue + levelOffset)
        collectionBehavior = [.transient, .ignoresCycle]
        ignoresMouseEvents = ignoresMouse
        isMovable = false
        hidesOnDeactivate = !ignoresMouse
        acceptsMouseMovedEvents = !ignoresMouse
    }
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private final class SafeAimDebugCanvasView: NSView {
    var triangles: [DesktopMenuSafeAimTriangle] = []
    var overlayOrigin: CGPoint = .zero
    override var isOpaque: Bool { false }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.clear.setFill()
        dirtyRect.fill()
        guard let ctx = NSGraphicsContext.current?.cgContext else { return }
        ctx.saveGState()
        ctx.setStrokeColor(DS.Color.nsAccent.cgColor)
        ctx.setFillColor(DS.Color.nsAccent.withAlphaComponent(0.08).cgColor)
        ctx.setLineWidth(1.0)
        for tri in triangles {
            ctx.beginPath()
            ctx.addLines(between: [tri.anchorPoint, tri.nearTopCorner, tri.nearBottomCorner].map {
                CGPoint(x: $0.x - overlayOrigin.x, y: $0.y - overlayOrigin.y)
            })
            ctx.closePath()
            ctx.drawPath(using: .fillStroke)
        }
        ctx.restoreGState()
    }
}
