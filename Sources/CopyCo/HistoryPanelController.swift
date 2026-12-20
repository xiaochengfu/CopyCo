import AppKit
import CopyCoCore
import SwiftUI

struct HistoryPanelPresentationGate {
    private var pendingSequence: Int?

    mutating func begin(requestSequence: Int?) -> Bool {
        pendingSequence = requestSequence
        return requestSequence == nil
    }

    mutating func handle(sequence: Int) -> Bool {
        guard let pending = pendingSequence, sequence >= pending else { return false }
        pendingSequence = nil
        return true
    }
}

/// Why the two-phase paste flow was started (or restarted).
enum PendingPasteReason: Equatable {
    case noTextCursor
    case noDestination
}

/// Preflight action chosen when the user initiates a paste from the history panel.
enum PastePreflightAction: Equatable {
    case copyOnlyNeedsAccessibility
    case beginPendingPaste
    case directPaste
}

struct PendingPasteSession {
    enum Phase: Equatable {
        case idle
        case copying
        case restoring
        case armed
        case submitting
    }

    private(set) var phase: Phase = .idle
    private(set) var item: ClipboardItem?
    private(set) var generation = 0

    var consumesHotKey: Bool { phase != .idle }

    mutating func beginCopying(item: ClipboardItem) -> Int {
        generation &+= 1
        self.item = item
        phase = .copying
        return generation
    }

    @discardableResult
    mutating func beginRestoring(generation: Int) -> Bool {
        guard self.generation == generation, phase == .copying, item != nil else {
            return false
        }
        phase = .restoring
        return true
    }

    @discardableResult
    mutating func arm(generation: Int) -> Bool {
        guard self.generation == generation, phase == .restoring, item != nil else {
            return false
        }
        phase = .armed
        return true
    }

    mutating func beginSubmission(
        using snapshot: DestinationFocusSnapshot
    ) -> (item: ClipboardItem, application: NSRunningApplication, generation: Int)? {
        guard phase == .armed,
              let item,
              let application = snapshot.validatedApplication else {
            return nil
        }
        phase = .submitting
        return (item, application, generation)
    }

    @discardableResult
    mutating func finishSubmission(_ result: PasteResult, generation: Int) -> Bool {
        guard self.generation == generation, phase == .submitting else {
            return false
        }
        if case .pasted = result {
            self.generation &+= 1
            item = nil
            phase = .idle
        } else {
            phase = .armed
        }
        return true
    }

    func shouldExpire(generation: Int) -> Bool {
        self.generation == generation && phase == .armed && item != nil
    }

    mutating func cancel() {
        generation &+= 1
        item = nil
        phase = .idle
    }
}

@MainActor
final class HistoryPanelController: NSObject, NSWindowDelegate {
    /// Keep the non-activating history panel visible across app activation
    /// boundaries. On macOS 14.4+, forced `NSApp.activate(ignoringOtherApps:)`
    /// is rejected while the foreground app holds Secure Event Input (for
    /// example, a browser password field); `hidesOnDeactivate = true` caused
    /// AppKit to immediately hide the panel off-screen even though the global
    /// hot key fired. Click-away and focus-loss dismissal are handled
    /// explicitly via `windowDidResignKey`, outside-click monitoring, and
    /// workspace app activation notifications.
    static let hidesOnDeactivate = false
    static let panelLevel: NSWindow.Level = .popUpMenu
    /// How long an armed two-phase paste waits for the user to place the
    /// cursor before it cancels itself.
    static let pendingPasteTimeout: Duration = .seconds(60)
    private static let guidanceBannerDuration: Duration = .seconds(8)

    private let appState: AppState
    private let keyboardRouter = HistoryKeyboardRouter()
    private var panel: NSPanel?
    private var localKeyMonitor: Any?
    private var outsideClickMonitor: Any?
    private var workspaceActivationObserver: NSObjectProtocol?
    private weak var previouslyFrontmostApplication: NSRunningApplication?
    private var isPasting = false
    private var restorePreviousApplicationOnClose = true
    private var isSearchFieldFocused = false
    private var presentationGate = HistoryPanelPresentationGate()
    private var pendingPasteSession = PendingPasteSession()
    private var pendingPasteTask: Task<Void, Never>?
    private var pendingRestoreTask: Task<Void, Never>?
    private var activePasteTask: Task<Void, Never>?
    private var pasteOperationGeneration = 0
    private var guidanceBanner: NSPanel?
    private var guidanceBannerTask: Task<Void, Never>?
    /// Called right before the history panel is presented, so the app can
    /// clear the way (e.g. hide the settings window) and keep the panel as the
    /// only visible window.
    var onPanelWillPresent: (() -> Void)?
    /// Called when the history panel closes.
    var onPanelDidClose: (() -> Void)?
    /// Workspace and Accessibility identity observed immediately before the
    /// panel was shown. Keeping the values together prevents mixing focus from
    /// one application with a later Workspace frontmost result.
    private var pasteTargetFocusSnapshot: DestinationFocusSnapshot?

    init(appState: AppState) { self.appState = appState }

    func show() {
        cancelPendingPaste(clearingStatus: true)
        appState.refreshAccessibilityTrust()
        let wasVisible = panel?.isVisible == true
        if !wasVisible {
            let focusSnapshot = appState.destinationFocusSnapshot()
            pasteTargetFocusSnapshot = focusSnapshot
            previouslyFrontmostApplication = focusSnapshot.workspaceApplication
        }
        appState.pasteDestination = previouslyFrontmostApplication
        let panel = panel ?? makePanel()
        let revealImmediately: Bool
        if wasVisible {
            // Every invocation defaults the selection to the first item,
            // matching a fresh open. The in-progress search text is preserved:
            // prepareForPresentation does not touch it, only the selection.
            keyboardRouter.prepareForPresentation(items: appState.filteredItems)
            revealImmediately = true
            _ = presentationGate.begin(requestSequence: nil)
        } else {
            appState.resetHistorySearch()
            keyboardRouter.prepareForPresentation(items: appState.filteredItems)
            revealImmediately = presentationGate.begin(requestSequence: keyboardRouter.scrollRequest?.sequence)
        }
        panel.alphaValue = revealImmediately ? 1 : 0
        installKeyMonitorIfNeeded()
        onPanelWillPresent?()
        present(panel)
    }

    func dismiss(restorePreviousApplication: Bool = true) {
        cancelPendingPaste(clearingStatus: true)
        removeOutsideDismissMonitors()
        _ = presentationGate.begin(requestSequence: nil)
        panel?.alphaValue = 1
        restorePreviousApplicationOnClose = restorePreviousApplication
        panel?.orderOut(nil)
        panel?.close()
    }

    func beginPaste(item: ClipboardItem) {
        guard !isPasting else { return }
        appState.refreshAccessibilityTrust()
        let destination = appState.pasteDestination
        let action = Self.pastePreflightAction(
            accessibilityTrusted: appState.accessibilityTrusted,
            destinationPID: destination?.processIdentifier,
            isDestinationTerminated: destination?.isTerminated ?? true,
            ownPID: ProcessInfo.processInfo.processIdentifier,
            focusSnapshot: pasteTargetFocusSnapshot
        )
        switch action {
        case .copyOnlyNeedsAccessibility:
            beginCopyOnlyForMissingAccessibility(item: item)
            return
        case .beginPendingPaste:
            beginPendingPaste(item: item)
            return
        case .directPaste:
            break
        }
        guard let destination else {
            beginPendingPaste(item: item)
            return
        }
        isPasting = true
        removeOutsideDismissMonitors()
        panel?.orderOut(nil)
        let operationGeneration = beginPasteOperation()
        activePasteTask = appState.paste(item: item, to: destination) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self,
                      self.pasteOperationGeneration == operationGeneration else { return }
                self.activePasteTask = nil
                self.isPasting = false
                if Self.shouldRestorePanel(after: result) {
                    // Refresh the failure message when the panel comes back so
                    // the reason is visible for its full duration (activation
                    // can take up to a second before the failure is known).
                    if case let .failed(message) = result {
                        self.appState.showNotice(message)
                    }
                    if let panel = self.panel {
                        self.present(panel)
                    }
                } else {
                    self.dismiss(restorePreviousApplication: Self.shouldRestorePreviousApplication(after: result))
                    if case .copiedOnly = result {
                        self.showAccessibilityCopiedOnlyNotice()
                    }
                }
            }
        }
    }

    /// Handles a global-hot-key press while a two-phase paste is armed.
    /// Returns `true` when the pending state consumed the press; `false` when
    /// the caller should show the history panel as usual.
    func handlePendingPasteHotKey() -> Bool {
        guard pendingPasteSession.consumesHotKey else { return false }
        guard pendingPasteSession.phase == .armed else { return true }

        appState.refreshAccessibilityTrust()
        guard appState.accessibilityTrusted else {
            cancelPendingPaste(clearingStatus: true)
            showAccessibilityCopiedOnlyNotice()
            return true
        }

        // Read Workspace and AX exactly once. The validated application comes
        // from that same snapshot, so there is no AX(A)/Workspace(B) split.
        let snapshot = appState.destinationFocusSnapshot()
        guard let submission = pendingPasteSession.beginSubmission(using: snapshot) else {
            showPendingPasteGuidance(reason: .noTextCursor)
            return true
        }
        pendingPasteTask?.cancel()
        pendingPasteTask = nil
        isPasting = true
        let operationGeneration = beginPasteOperation()
        activePasteTask = appState.paste(item: submission.item, to: submission.application) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self,
                      self.pasteOperationGeneration == operationGeneration,
                      self.pendingPasteSession.finishSubmission(
                        result,
                        generation: submission.generation
                      ) else { return }
                self.activePasteTask = nil
                self.isPasting = false
                switch result {
                case .pasted:
                    self.cancelPendingPaste(clearingStatus: true)
                case .copiedOnly:
                    self.cancelPendingPaste(clearingStatus: true)
                    self.showAccessibilityCopiedOnlyNotice()
                case .failed:
                    self.showPendingPasteGuidance(reason: .noTextCursor)
                }
            }
        }
        return true
    }

    func cancelPendingPaste(clearingStatus: Bool = true) {
        cancelActivePasteOperation()
        pendingRestoreTask?.cancel()
        pendingRestoreTask = nil
        pendingPasteTask?.cancel()
        pendingPasteTask = nil
        pendingPasteSession.cancel()
        hideGuidanceBanner()
        if clearingStatus {
            appState.showPersistentStatus(nil)
        }
    }

    /// The preflight decision: enter the two-phase flow when the destination
    /// has no text-input focus or is missing entirely.
    static func shouldBeginPendingPaste(acceptsTextInput: Bool?, hasLiveDestination: Bool) -> Bool {
        acceptsTextInput == false || !hasLiveDestination
    }

    /// Full preflight decision combining Accessibility permission, destination
    /// liveness, and the focus snapshot captured when the panel opened.
    ///
    /// - Missing Accessibility permission never enters the two-phase pending
    ///   paste loop (which would ask the user to click and press the hot key
    ///   again even though automatic paste is impossible without permission).
    /// - Transient AX ownership by CopyCo itself (e.g. menu bar launch) or a
    ///   missing AX PID while the destination is live defers strict Workspace +
    ///   AX focus verification to `PasteCoordinator.paste` after the panel
    ///   closes.
    static func pastePreflightAction(
        accessibilityTrusted: Bool,
        destinationPID: pid_t?,
        isDestinationTerminated: Bool,
        ownPID: pid_t,
        focusSnapshot: DestinationFocusSnapshot?
    ) -> PastePreflightAction {
        guard accessibilityTrusted else {
            return .copyOnlyNeedsAccessibility
        }
        guard let destinationPID,
              destinationPID > 0,
              destinationPID != ownPID,
              !isDestinationTerminated else {
            return .beginPendingPaste
        }
        if let focusSnapshot {
            if focusSnapshot.acceptsTextInput == false {
                return .beginPendingPaste
            }
            if let axPID = focusSnapshot.axPID,
               axPID != destinationPID,
               axPID != ownPID {
                return .beginPendingPaste
            }
            if let workspacePID = focusSnapshot.workspacePID,
               workspacePID != destinationPID {
                return .beginPendingPaste
            }
        }
        return .directPaste
    }

    static func pendingPasteReason(hasLiveDestination: Bool, acceptsTextInput: Bool?) -> PendingPasteReason {
        hasLiveDestination ? .noTextCursor : .noDestination
    }

    static func shouldRestorePanel(after result: PasteResult) -> Bool {
        if case .failed = result { return true }
        return false
    }

    static func shouldRestorePreviousApplication(after result: PasteResult) -> Bool {
        if case .pasted = result { return false }
        return true
    }

    static func shouldDismissOnResignKey(isPasting: Bool, isVisible: Bool) -> Bool {
        !isPasting && isVisible
    }

    static func shouldDismissOnOutsideClick(
        location: NSPoint,
        panelFrame: NSRect,
        isPasting: Bool,
        isVisible: Bool
    ) -> Bool {
        !isPasting && isVisible && !panelFrame.contains(location)
    }

    func updateLanguage() {
        panel?.title = CopyCoCopy(language: appState.language).historyTitle
    }

    func windowDidResignKey(_ notification: Notification) {
        guard Self.shouldDismissOnResignKey(
            isPasting: isPasting,
            isVisible: panel?.isVisible == true
        ) else {
            return
        }
        dismiss(restorePreviousApplication: false)
    }

    func windowWillClose(_ notification: Notification) {
        let application = restorePreviousApplicationOnClose ? previouslyFrontmostApplication : nil
        cancelPendingPaste(clearingStatus: true)
        removeOutsideDismissMonitors()
        restorePreviousApplicationOnClose = true
        previouslyFrontmostApplication = nil
        appState.pasteDestination = nil
        pasteTargetFocusSnapshot = nil
        if let application, application.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            application.activate(options: [])
        }
        onPanelDidClose?()
    }

    private func beginCopyOnlyForMissingAccessibility(item: ClipboardItem) {
        guard !isPasting else { return }
        isPasting = true
        let operationGeneration = beginPasteOperation()
        activePasteTask = appState.copy(item: item) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self,
                      self.pasteOperationGeneration == operationGeneration else { return }
                self.activePasteTask = nil
                self.isPasting = false
                switch result {
                case .copiedOnly, .pasted:
                    self.dismiss(restorePreviousApplication: true)
                    self.showAccessibilityCopiedOnlyNotice()
                case let .failed(message):
                    self.appState.showNotice(message)
                }
            }
        }
    }

    private func showAccessibilityCopiedOnlyNotice() {
        let message = CopyCoCopy(language: appState.language).copiedOnly
        showGuidanceBanner(message)
        appState.showNotice(message)
    }

    private func beginPendingPaste(item: ClipboardItem) {
        guard !isPasting else { return }
        isPasting = true
        let pendingGeneration = pendingPasteSession.beginCopying(item: item)
        let operationGeneration = beginPasteOperation()
        activePasteTask = appState.copy(item: item) { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self,
                      self.pasteOperationGeneration == operationGeneration,
                      self.pendingPasteSession.generation == pendingGeneration,
                      self.pendingPasteSession.phase == .copying else { return }
                self.activePasteTask = nil
                self.isPasting = false
                switch result {
                case .copiedOnly:
                    // The panel may have been dismissed while the clipboard
                    // write was in flight; the content is already on the
                    // pasteboard, so do not arm a flow the user abandoned.
                    guard self.panel?.isVisible == true,
                          self.pendingPasteSession.beginRestoring(
                            generation: pendingGeneration
                          ) else {
                        self.pendingPasteSession.cancel()
                        return
                    }
                    self.panel?.orderOut(nil)
                    self.beginPendingRestore(generation: pendingGeneration)
                case let .failed(message):
                    self.pendingPasteSession.cancel()
                    self.appState.showNotice(message)
                case .pasted:
                    self.pendingPasteSession.cancel()
                }
            }
        }
    }

    private func refreshPendingPasteTimeout() {
        guard pendingPasteSession.phase == .armed else { return }
        let generation = pendingPasteSession.generation
        pendingPasteTask?.cancel()
        pendingPasteTask = Task { [weak self] in
            try? await Task.sleep(for: Self.pendingPasteTimeout)
            guard !Task.isCancelled else { return }
            guard let self,
                  self.pendingPasteSession.shouldExpire(generation: generation) else { return }
            self.cancelPendingPaste()
        }
    }

    private func showPendingPasteGuidance(reason: PendingPasteReason) {
        guard pendingPasteSession.item != nil else { return }
        // Every guidance pass extends the window, so the flow stays alive
        // while the user is actively trying to place the cursor.
        refreshPendingPasteTimeout()
        let copy = CopyCoCopy(language: appState.language)
        let hotKey = appState.hotKeyConfiguration.displayName
        let message: String
        if reason == .noDestination {
            message = copy.pendingPasteNoDestinationHint(hotKey: hotKey)
        } else {
            message = copy.pendingPasteReadyHint(hotKey: hotKey)
        }
        showGuidanceBanner(message)
        appState.showPersistentStatus(message)
    }

    /// Re-evaluates pending-paste guidance after Secure Event Input changes,
    /// for example when the user leaves a password field.
    func refreshPendingPasteGuidanceForSecureInputChange() {
        guard pendingPasteSession.phase == .armed, pendingPasteSession.item != nil else { return }
        showPendingPasteGuidance(reason: .noTextCursor)
    }

    private func beginPendingRestore(generation: Int) {
        pendingRestoreTask?.cancel()
        guard let destination = appState.pasteDestination, !destination.isTerminated else {
            finishPendingRestore(generation: generation, restored: false)
            return
        }

        pendingRestoreTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = await self.appState.activatePasteDestination(destination)
            guard !Task.isCancelled else { return }
            self.finishPendingRestore(generation: generation, restored: restored)
        }
    }

    private func finishPendingRestore(generation: Int, restored: Bool) {
        guard pendingPasteSession.arm(generation: generation) else { return }
        pendingRestoreTask = nil
        showPendingPasteGuidance(reason: restored ? .noTextCursor : .noDestination)
    }

    private func beginPasteOperation() -> Int {
        activePasteTask?.cancel()
        pasteOperationGeneration &+= 1
        return pasteOperationGeneration
    }

    private func cancelActivePasteOperation() {
        pasteOperationGeneration &+= 1
        activePasteTask?.cancel()
        activePasteTask = nil
        isPasting = false
    }

    private func showGuidanceBanner(_ message: String) {
        hideGuidanceBanner()
        let banner = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 64),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        banner.level = .floating
        banner.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        banner.isOpaque = false
        banner.backgroundColor = .clear
        banner.hidesOnDeactivate = false
        // Click-through so the user can immediately click the paste position
        // in the target app underneath the banner.
        banner.ignoresMouseEvents = true
        let hostingView = NSHostingView(rootView: GuidanceBannerView(message: message))
        hostingView.frame = banner.contentView?.bounds ?? .zero
        hostingView.autoresizingMask = [.width, .height]
        banner.contentView?.addSubview(hostingView)
        positionGuidanceBanner(banner)
        banner.orderFrontRegardless()
        guidanceBanner = banner
        guidanceBannerTask = Task { [weak self] in
            try? await Task.sleep(for: Self.guidanceBannerDuration)
            guard !Task.isCancelled else { return }
            self?.hideGuidanceBanner()
        }
    }

    private func hideGuidanceBanner() {
        guidanceBannerTask?.cancel()
        guidanceBannerTask = nil
        guidanceBanner?.orderOut(nil)
        guidanceBanner = nil
    }

    private func positionGuidanceBanner(_ banner: NSPanel) {
        let frame = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        banner.setFrameOrigin(NSPoint(x: frame.midX - banner.frame.width / 2, y: frame.minY + 16))
    }

    private func makePanel() -> NSPanel {
        let panel = HistoryPanel(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: HistoryPanelSizing.minimumHeight),
            styleMask: [.nonactivatingPanel, .borderless],
            backing: .buffered,
            defer: false
        )
        panel.title = CopyCoCopy(language: appState.language).historyTitle
        panel.level = Self.panelLevel
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.hidesOnDeactivate = Self.hidesOnDeactivate
        panel.isReleasedWhenClosed = false
        panel.delegate = self
        panel.contentViewController = NSHostingController(rootView: HistoryPanelView(
            appState: appState,
            keyboardRouter: keyboardRouter,
            onPaste: { [weak self] item in self?.beginPaste(item: item) },
            onHeightChange: { [weak self] count in self?.updatePanelHeight(for: count) },
            onSearchFocusChange: { [weak self] focused in self?.isSearchFieldFocused = focused },
            onScrollRequestHandled: { [weak self] sequence in self?.revealPanel(afterHandling: sequence) }
        ))
        self.panel = panel
        return panel
    }

    private func updatePanelHeight(for itemCount: Int) {
        guard let panel else { return }
        let height = HistoryPanelSizing.height(
            itemCount: itemCount,
            rowHeight: 56,
            rowSpacing: 6,
            listVerticalPadding: 4,
            headerHeight: 64,
            footerHeight: 32,
            maxHeight: 420
        )
        panel.setContentSize(NSSize(width: 600, height: height))
        position(panel)
    }

    private func position(_ panel: NSPanel) {
        let frame = NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame ?? .zero
        let y = max(frame.minY + 12, frame.midY + 90 - panel.frame.height / 2)
        panel.setFrameOrigin(NSPoint(x: frame.midX - panel.frame.width / 2, y: y))
    }

    private func present(_ panel: NSPanel) {
        position(panel)
        // Present as a true non-activating floating panel without forcing
        // `NSApp.activate(ignoringOtherApps: true)`: macOS rejects activation
        // steals while the frontmost app holds Secure Event Input (e.g. a
        // browser password field), while a non-activating panel can still
        // order front and become key cleanly.
        panel.orderFrontRegardless()
        panel.makeKey()
        installOutsideDismissMonitorsIfNeeded()
    }

    private func installOutsideDismissMonitorsIfNeeded() {
        if outsideClickMonitor == nil {
            outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self,
                          let panel = self.panel,
                          Self.shouldDismissOnOutsideClick(
                            location: NSEvent.mouseLocation,
                            panelFrame: panel.frame,
                            isPasting: self.isPasting,
                            isVisible: panel.isVisible
                          ) else {
                        return
                    }
                    self.dismiss(restorePreviousApplication: false)
                }
            }
        }
        if workspaceActivationObserver == nil {
            workspaceActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: .main
            ) { [weak self] notification in
                let activatedPID = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
                Task { @MainActor [weak self] in
                    guard let self,
                          activatedPID != ProcessInfo.processInfo.processIdentifier,
                          Self.shouldDismissOnResignKey(
                            isPasting: self.isPasting,
                            isVisible: self.panel?.isVisible == true
                          ) else {
                        return
                    }
                    self.dismiss(restorePreviousApplication: false)
                }
            }
        }
    }

    private func removeOutsideDismissMonitors() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let workspaceActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(workspaceActivationObserver)
            self.workspaceActivationObserver = nil
        }
    }

    private func revealPanel(afterHandling sequence: Int) {
        guard presentationGate.handle(sequence: sequence), let panel else { return }
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.displayIfNeeded()
        panel.alphaValue = 1
    }

    private func installKeyMonitorIfNeeded() {
        guard localKeyMonitor == nil else { return }
        localKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.panel?.isKeyWindow == true else { return event }
            if let command = HistoryKeyboardRouter.command(for: event.keyCode) {
                if !HistoryKeyboardRouter.shouldRoute(command: command, searchFieldFocused: self.isSearchFieldFocused) {
                    return event
                }
                return self.keyboardRouter.route(event) ? nil : event
            }
            // List mode (search field not focused, e.g. after Up/Down): a plain
            // printable key returns typing to the search field. The field is
            // made first responder synchronously so THIS keystroke lands in it
            // (no lost characters, IME composition works normally).
            if !self.isSearchFieldFocused, Self.shouldReturnTypingToSearch(event) {
                self.returnTypingToSearch()
            }
            return event
        }
        keyboardRouter.onPaste = { [weak self] item in self?.beginPaste(item: item) }
        keyboardRouter.onTogglePin = { [weak self] item in self?.appState.togglePin(item: item) }
        keyboardRouter.onDismiss = { [weak self] in self?.dismiss() }
    }

    /// A key that should return typing focus to the search field: a printable
    /// character without command/option/control modifiers (shift is allowed).
    static func shouldReturnTypingToSearch(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
              let characters = event.characters,
              !characters.isEmpty else {
            return false
        }
        return characters.unicodeScalars.contains { !CharacterSet.controlCharacters.contains($0) }
    }

    private func returnTypingToSearch() {
        // Keep SwiftUI's focus state in sync…
        keyboardRouter.refocusSearch()
        // …and make the search field first responder synchronously so the
        // event being dispatched right now reaches the text field.
        guard let panel, let textField = Self.searchTextField(in: panel.contentView) else { return }
        panel.makeFirstResponder(textField)
    }

    /// Finds the search field inside the SwiftUI hierarchy: the editable text
    /// field in the top region of the panel (row labels are non-editable and
    /// sit below it).
    private static func searchTextField(in view: NSView?) -> NSTextField? {
        guard let view else { return nil }
        if let textField = view as? NSTextField,
           textField.isEditable,
           textField.frame.minY < 80 {
            return textField
        }
        for subview in view.subviews {
            if let found = searchTextField(in: subview) {
                return found
            }
        }
        return nil
    }
}

private final class HistoryPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    override func cancelOperation(_ sender: Any?) {
        close()
    }
}

/// Transient click-through banner used by the two-phase paste flow to tell the
/// user where to place the cursor and which key completes the paste.
private struct GuidanceBannerView: View {
    let message: String

    var body: some View {
        Text(message)
            .font(.callout.weight(.medium))
            .multilineTextAlignment(.center)
            .lineLimit(2)
            .minimumScaleFactor(0.9)
            .padding(.horizontal, 20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.white.opacity(0.12), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
    }
}
