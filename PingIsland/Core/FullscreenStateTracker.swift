import AppKit
import Combine
import SwiftUI

/// Tracks fullscreen-related presentation state for the notch island.
///
/// Extracted from `NotchViewModel` to isolate the four fullscreen flags and their
/// refresh logic.  Views that only need fullscreen state can subscribe to this
/// tracker directly instead of the entire `NotchViewModel`, avoiding unnecessary
/// re-renders when unrelated properties change.
@MainActor
final class FullscreenStateTracker: ObservableObject {
    @Published private(set) var isEdgeRevealActive = false
    @Published private(set) var isPhysicalNotchCompactActive = false
    @Published private(set) var isBrowserHiddenActive = false
    @Published private(set) var isIdleAutoHiddenActive = false

    private let fullscreenActivityProvider: @MainActor (CGRect) -> Bool
    private let fullscreenBrowserHiddenProvider: @MainActor (CGRect) -> Bool
    private let hideInFullscreenProvider: @MainActor () -> Bool
    private let autoHideWhenIdleProvider: @MainActor () -> Bool
    private let fullscreenStateSettleDelay: TimeInterval
    private var cancellables = Set<AnyCancellable>()
    private var physicalNotchCollapseWorkItem: DispatchWorkItem?

    init(
        fullscreenActivityProvider: @escaping @MainActor (CGRect) -> Bool,
        fullscreenBrowserHiddenProvider: @escaping @MainActor (CGRect) -> Bool,
        hideInFullscreenProvider: @escaping @MainActor () -> Bool,
        autoHideWhenIdleProvider: @escaping @MainActor () -> Bool,
        fullscreenStateSettleDelay: TimeInterval = 0.18
    ) {
        self.fullscreenActivityProvider = fullscreenActivityProvider
        self.fullscreenBrowserHiddenProvider = fullscreenBrowserHiddenProvider
        self.hideInFullscreenProvider = hideInFullscreenProvider
        self.autoHideWhenIdleProvider = autoHideWhenIdleProvider
        self.fullscreenStateSettleDelay = fullscreenStateSettleDelay
    }

    func observeEnvironment() {
        let workspaceCenter = NSWorkspace.shared.notificationCenter

        workspaceCenter.publisher(for: NSWorkspace.didActivateApplicationNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)

        workspaceCenter.publisher(for: NSWorkspace.activeSpaceDidChangeNotification)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)

        AppSettings.shared.$hideInFullscreen
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)

        AppSettings.shared.$autoHideWhenIdle
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.objectWillChange.send()
                }
            }
            .store(in: &cancellables)
    }

    /// Refresh all fullscreen flags.  Returns `true` if the notch should close
    /// due to edge-reveal or browser-hidden activation.
    func refresh(
        screenRect: CGRect,
        hasPhysicalNotch: Bool,
        status: NotchStatus
    ) -> Bool {
        let isFullscreenActive = fullscreenActivityProvider(screenRect)
        let shouldHideForBrowser = fullscreenBrowserHiddenProvider(screenRect)
        let shouldUseEdgeReveal = hideInFullscreenProvider()
            && !hasPhysicalNotch
            && isFullscreenActive
        let shouldUsePhysicalNotchCompact = hideInFullscreenProvider()
            && hasPhysicalNotch
            && isFullscreenActive
            && !isBrowserHiddenActive

        var shouldClose = false

        if shouldHideForBrowser != isBrowserHiddenActive {
            isBrowserHiddenActive = shouldHideForBrowser
            if shouldHideForBrowser { shouldClose = true }
        }

        applyPhysicalNotchCompact(shouldUsePhysicalNotchCompact, screenRect: screenRect)

        guard shouldUseEdgeReveal != isEdgeRevealActive else { return shouldClose }
        isEdgeRevealActive = shouldUseEdgeReveal

        if shouldUseEdgeReveal { shouldClose = true }
        return shouldClose
    }

    func updateIdleAutoHidden(hasVisibleSessionActivity: Bool) {
        let shouldHide = autoHideWhenIdleProvider() && !hasVisibleSessionActivity
        if shouldHide != isIdleAutoHiddenActive {
            isIdleAutoHiddenActive = shouldHide
        }
    }

    // MARK: - Private

    private func applyPhysicalNotchCompact(
        _ shouldUse: Bool,
        screenRect: CGRect
    ) {
        if shouldUse {
            physicalNotchCollapseWorkItem?.cancel()
            physicalNotchCollapseWorkItem = nil
            if !isPhysicalNotchCompactActive {
                isPhysicalNotchCompactActive = true
            }
            return
        }

        guard isPhysicalNotchCompactActive else { return }

        physicalNotchCollapseWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.physicalNotchCollapseWorkItem = nil
            let isFullscreenActive = self.fullscreenActivityProvider(screenRect)
            if self.hideInFullscreenProvider()
                && !self.isBrowserHiddenActive
                && isFullscreenActive {
                self.isPhysicalNotchCompactActive = true
            } else {
                self.isPhysicalNotchCompactActive = false
            }
        }
        physicalNotchCollapseWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + fullscreenStateSettleDelay,
            execute: workItem
        )
    }
}
