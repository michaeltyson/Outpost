// Modified by Michael Tyson for Outpost.
// FILE: OutpostControlCenterWidget.swift
// Purpose: iOS 18 Control Center widget that adds an Outpost quick-launch
//          button to the Controls Gallery. Tapping the button triggers
//          `OutpostLaunchIntent`, which brings the Outpost app to the
//          foreground.
// Layer: Widget Extension

import AppIntents
import SwiftUI
import WidgetKit

@available(iOS 18.0, *)
struct OutpostLaunchControl: ControlWidget {
    static let kind = "org.outpost.local.widget.LaunchControl.v9"

    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OutpostLaunchIntent()) {
                // Control Center only accepts symbol images, so this routes
                // through the control-sized Outpost symbolset.
                Label("Outpost", image: "AppLogo")
            }
        }
        .displayName("Outpost")
        .description("Launch Outpost from Control Center.")
    }
}
