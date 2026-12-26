//
// BitchatClipApp.swift
// bitchatClip
//
// Entry point for the BitChat BLE-first App Clip (`chat.bitchat.Clip`).
//
// This is free and unencumbered software released into the public domain.
// For more information, see <https://unlicense.org>
//

import SwiftUI

@main
struct BitchatClipApp: App {
    @State private var engine = ClipBLEMeshEngine()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ClipRootView(engine: engine)
                .onContinueUserActivity(NSUserActivityTypeBrowsingWeb) { activity in
                    if let url = activity.webpageURL {
                        engine.applyInvocation(ClipInvocationContext.parse(url: url))
                    }
                }
                .onOpenURL { url in
                    engine.applyInvocation(ClipInvocationContext.parse(url: url))
                }
                .onChange(of: scenePhase) { _, newPhase in
                    engine.handleScenePhase(isActive: newPhase == .active)
                }
        }
    }
}
