//
//  WarehouseTestApp.swift
//  WarehouseTest
//
//  Created by Арсений Соломанин on 04.12.2026.
//

import SwiftUI
import UserNotifications

final class WarehouseNotificationDelegate: NSObject, UIApplicationDelegate, UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}

@main
struct WarehouseTestApp: App {
    @UIApplicationDelegateAdaptor(WarehouseNotificationDelegate.self) private var notifications

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}
