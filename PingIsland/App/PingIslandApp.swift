//
//  PingIslandApp.swift
//  PingIsland
//
//  Dynamic Island for monitoring AI coding sessions
//

import SwiftUI

@main
struct PingIslandApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @ObservedObject private var settings = AppSettings.shared

    var body: some Scene {
        Settings {
            SettingsWindowView()
                .environment(\.locale, settings.locale)
        }
        .defaultSize(
            width: SettingsWindowDefaults.defaultContentSize.width,
            height: SettingsWindowDefaults.defaultContentSize.height
        )
    }
}
