import SwiftUI
import UserNotifications

@main
struct DanRemsApp: App {
    @State private var reminderService = ReminderService()
    @State private var store = ItemStore()

    init() {
        // Set before launch finishes so a tap that launched the app is delivered.
        UNUserNotificationCenter.current().delegate = NotificationRouter.shared
    }

// todo Save inprogress in the note field and clear when the item is complete so it isn't set on the new recuring reminder.
    var body: some Scene {
        WindowGroup {
            // Home is DanRems' own store. The Apple Reminders screens (ContentView) are still
            // reachable from its More menu, for the backup and archive tools.
            HomeView()
                .environment(store)
                .environment(reminderService)
        }
    }
}
