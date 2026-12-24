// Modified by Michael Tyson for Outpost.
// FILE: OutpostWidgetBundle.swift
// Purpose: Entry point for the Outpost widget extension. Bundles together the
//          Lock Screen accessory widget and the iOS 18 Control Center
//          quick-launch control, both branded with the Outpost outline mark.
// Layer: Widget Extension

import SwiftUI
import WidgetKit

@main
struct OutpostWidgetBundle: WidgetBundle {
    @WidgetBundleBuilder
    var body: some Widget {
        OutpostLockScreenWidget()
        OutpostDisplayIslandLiveActivity()
        if #available(iOS 18.0, *) {
            OutpostLaunchControl()
        }
    }
}
