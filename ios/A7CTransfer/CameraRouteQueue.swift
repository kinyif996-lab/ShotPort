import Foundation

/// Debounce cable events and keep just the most recent one while a transfer is busy.
/// A handoff owns no timer, so it cannot cancel itself by clearing pending work.
@MainActor
final class CameraRouteQueue {
    enum Route { case wired, wireless }
    private var timer: Task<Void, Never>?
    private var waiting: Route?
    private let blocked: @MainActor () -> Bool
    private let change: @MainActor (Route) async -> Void

    init(blocked: @escaping @MainActor () -> Bool, change: @escaping @MainActor (Route) async -> Void) {
        self.blocked = blocked
        self.change = change
    }

    func cancel() {
        timer?.cancel()
        timer = nil
        waiting = nil
    }

    func request(_ route: Route, after delay: Duration) {
        cancel()
        waiting = route
        schedule(after: delay)
    }

    func resumeIfReady() {
        guard waiting != nil, timer == nil, !blocked() else { return }
        schedule(after: .zero)
    }

    private func schedule(after delay: Duration) {
        timer = Task { @MainActor [weak self] in
            if delay > .zero {
                do { try await Task.sleep(for: delay) } catch { return }
            }
            guard let self, !Task.isCancelled else { return }
            self.timer = nil
            guard let route = self.waiting, !self.blocked() else { return }
            self.waiting = nil
            await self.change(route)
        }
    }
}
