import Foundation

/// A cancellable delayed work item that replaces the repeated
/// "cancel previous → create new → schedule" pattern found across the codebase.
///
/// Usage:
/// ```swift
/// private let activationDebounce = DebouncedWorkItem()
///
/// func activate() {
///     activationDebounce.schedule(delay: 0.12) { [weak self] in
///         self?.doActivation()
///     }
/// }
/// ```
@MainActor
final class DebouncedWorkItem {
    private var workItem: DispatchWorkItem?

    /// Cancel any pending work and schedule a new block after `delay` seconds.
    func schedule(delay: TimeInterval, execute block: @escaping () -> Void) {
        cancel()
        let item = DispatchWorkItem(block: block)
        workItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    /// Cancel any pending work without scheduling new work.
    func cancel() {
        workItem?.cancel()
        workItem = nil
    }

    deinit {
        workItem?.cancel()
    }
}
