import Foundation
import BackgroundTasks
import UserNotifications

/// Wakes K in the background for the one thing that needs it: a send on hold (Kaspa Hub > Covenants) whose wait is over,
/// which nothing but K pushes on. iOS decides when, or whether; the reminder is there for when it doesn't. Messages come
/// by push.
@MainActor
final class BackgroundTaskManager {
    static let shared = BackgroundTaskManager()

    /// Background task identifier - must match Info.plist entry
    static let backgroundFetchTaskIdentifier = "com.kachat.app.messageFetch"

    private init() {}

    /// Register the background task handler - call once at app launch
    func registerBackgroundTasks() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: Self.backgroundFetchTaskIdentifier,
            using: nil
        ) { task in
            guard let refresh = task as? BGAppRefreshTask else {
                task.setTaskCompleted(success: false)
                return
            }
            Task { @MainActor in
                await self.handleBackgroundFetch(task: refresh)
            }
        }
        AppLog.log("%@", "[BackgroundTaskManager] Registered background fetch task")
    }

    /// Around when the next send on hold can leave; nothing with none.
    func scheduleBackgroundFetch() {
        guard let leavesAt = WaitingPeriodManager.shared.nextLeavesAt else { return }
        let request = BGAppRefreshTaskRequest(identifier: Self.backgroundFetchTaskIdentifier)
        request.earliestBeginDate = max(Date().addingTimeInterval(60), leavesAt.addingTimeInterval(75))
        do {
            try BGTaskScheduler.shared.submit(request)
        } catch {
            AppLog.log("%@", "[BackgroundTaskManager] Failed to schedule background fetch: \(error.localizedDescription)")
        }
    }

    /// Cancel any pending background fetch tasks
    func cancelBackgroundFetch() {
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundFetchTaskIdentifier)
        AppLog.log("%@", "[BackgroundTaskManager] Cancelled background fetch")
    }

    /// Handle the background fetch task.
    ///
    /// The work runs in its own `Task` so the expiration handler can cancel it: iOS grants a
    /// short window, and an app still working after that window closes is what gets it fewer
    /// windows later. The task is completed exactly once, whichever side gets there first.
    private func handleBackgroundFetch(task: BGAppRefreshTask) async {
        AppLog.log("%@", "[BackgroundTaskManager] Background fetch started")

        let completion = OnceCompletion(task: task)
        let work = Task { @MainActor in
            guard !Task.isCancelled else { return false }

            // launched by iOS for this: the account is a moment away
            for _ in 0..<20 where WalletManager.shared.currentWallet == nil && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
            await WaitingPeriodManager.shared.run()
            guard !Task.isCancelled else { return false }
            self.scheduleBackgroundFetch()
            AppLog.log("%@", "[BackgroundTaskManager] Background fetch completed successfully")
            return true
        }

        task.expirationHandler = {
            AppLog.log("%@", "[BackgroundTaskManager] Background fetch expired; stopping")
            work.cancel()
            Task { @MainActor in self.scheduleBackgroundFetch() }
            completion.complete(success: false)
        }

        let success = await work.value
        completion.complete(success: success)
    }

    /// `BGTask.setTaskCompleted` may be called once; the expiration handler and the finished
    /// work can race for it, from different threads.
    private final class OnceCompletion: @unchecked Sendable {
        private let task: BGAppRefreshTask
        private let lock = NSLock()
        private var done = false

        init(task: BGAppRefreshTask) { self.task = task }

        func complete(success: Bool) {
            lock.lock()
            let already = done
            done = true
            lock.unlock()
            guard !already else { return }
            task.setTaskCompleted(success: success)
        }
    }
}
