// Modified by Michael Tyson for Outpost.
// FILE: OutpostIcon.swift
// Purpose: Resolves Outpost-specific icons to bundled custom assets with SF Symbol fallback.
// Layer: View Utility
// Exports: OutpostIcon
// Depends on: SwiftUI, UIKit

import SwiftUI
import UIKit

enum OutpostIcon {
    private static let customAssetsBySystemName: [String: String] = [
        "doc.on.doc": "copy",
        "outpost.changes": "changes",
        "outpost.github": "GitHub_Invertocat_Black",
        "outpost.git-branch": "git-branch",
    ]

    private static let symbols = [
        "outpost.agent": "person.crop.circle",
        "outpost.automation": "clock",
        "outpost.auto-review": "checkmark.shield",
        "outpost.branch": "arrow.triangle.branch",
        "outpost.plan-mode": "checklist",
        "outpost.skill": "puzzlepiece.extension",
        "outpost.worktree": "arrow.triangle.branch",
        "outpost.fork": "arrow.triangle.branch",
        "outpost.goal": "target",
    ]

    static func symbol(_ name: String) -> String {
        symbols[name] ?? name
    }

    static func assetName(for systemName: String) -> String? {
        customAssetsBySystemName[systemName]
    }

    static func image(
        systemName: String,
        size: CGFloat? = nil,
        weight: Font.Weight? = nil,
        relativeTo textStyle: Font.TextStyle = .body
    ) -> some View {
        OutpostIconView(
            systemName: systemName,
            explicitSize: size,
            explicitWeight: weight,
            scaleTextStyle: textStyle
        )
    }

    static func label(_ title: String, systemName: String) -> some View {
        Label {
            Text(title)
        } icon: {
            image(systemName: systemName)
        }
    }

    // SwiftUI Menu / contextMenu strip Label's `icon:` closure and only render
    // the title when given the closure-based initializer. The `Label(_, image:)`
    // and `Label(_, systemImage:)` initializers ARE respected, so this helper
    // routes through whichever one preserves the asset (or SF Symbol).
    // Use this whenever a Label is the direct child of a Menu / Picker / contextMenu.
    @ViewBuilder
    static func menuLabel(_ title: String, systemName: String) -> some View {
        if let assetName = assetName(for: systemName) {
            Label(title, image: assetName)
        } else {
            Label(title, systemImage: symbol(systemName))
        }
    }

    static func uiImage(systemName: String, withConfiguration configuration: UIImage.Configuration? = nil) -> UIImage? {
        guard let assetName = assetName(for: systemName) else {
            return UIImage(systemName: symbol(systemName), withConfiguration: configuration)
        }
        let image = UIImage(named: assetName)?.withRenderingMode(.alwaysTemplate)
        guard let configuration else {
            return image
        }
        return image?.withConfiguration(configuration)
    }

    /// Returns a UIImage suitable for `UIAction(image:)` / `UIMenu(image:)`
    /// rows so artwork visually matches the SF Symbol "menu glyph"
    /// metric that UIKit applies to native symbols inside menus.
    ///
    /// Why this exists:
    /// - SF Symbols rendered via `UIImage(systemName:)` get a built-in menu
    ///   glyph treatment from UIKit (~17pt body-equivalent, regular weight).
    /// - `UIImage(named:)` for our SVG assets does NOT get that
    ///   treatment: UIMenu draws them at their intrinsic asset size (24pt)
    ///   so they read visibly larger than the SF Symbols in the same row.
    /// - Pre-rendering the asset to `menuGlyphPointSize` × that size
    ///   as a template image makes the menu row draw it at the matching
    ///   metric, restoring visual parity row-to-row.
    ///
    /// Dynamic Type is honored via `UIFontMetrics`, mirroring how SF Symbols
    /// in menus scale with the user's preferred content size.
    static func menuUIImage(systemName: String) -> UIImage? {
        guard let assetName = assetName(for: systemName) else {
            return UIImage(systemName: symbol(systemName))
        }
        guard let base = UIImage(named: assetName) else { return nil }
        let pointSize = menuGlyphPointSize
        let size = CGSize(width: pointSize, height: pointSize)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let resized = renderer.image { _ in
            base.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.withRenderingMode(.alwaysTemplate)
    }

    // Keep custom menu artwork on the same compact metric as native symbols.
    private static var menuGlyphPointSize: CGFloat {
        AppMenuPresentation.glyphPointSize
    }
}

// SF Symbol used purely as a sizing anchor for custom assets. Picked because
// it is guaranteed-square at every weight / dynamic type setting, so the
// invisible bounding box matches the asset's 1:1 aspect ratio.
private let outpostIconSquareAnchorSymbol = "square"

private struct OutpostIconView: View {
    let systemName: String
    let explicitSize: CGFloat?
    let explicitWeight: Font.Weight?
    // Tracks Dynamic Type scaling for the explicit-size code path so icons
    // grow/shrink with the user's preferred content size category just like
    // SF Symbols do when sized via `.font(...)`.
    @ScaledMetric private var scaledExplicitSize: CGFloat

    init(
        systemName: String,
        explicitSize: CGFloat?,
        explicitWeight: Font.Weight?,
        scaleTextStyle: Font.TextStyle
    ) {
        self.systemName = systemName
        self.explicitSize = explicitSize
        self.explicitWeight = explicitWeight
        self._scaledExplicitSize = ScaledMetric(
            wrappedValue: explicitSize ?? 0,
            relativeTo: scaleTextStyle
        )
    }

    var body: some View {
        if let assetName = OutpostIcon.assetName(for: systemName) {
            customAsset(assetName)
        } else if explicitSize != nil {
            Image(systemName: OutpostIcon.symbol(systemName))
                .font(.system(size: scaledExplicitSize, weight: explicitWeight ?? .regular))
        } else if let explicitWeight {
            Image(systemName: OutpostIcon.symbol(systemName))
                .fontWeight(explicitWeight)
        } else {
            Image(systemName: OutpostIcon.symbol(systemName))
        }
    }

    @ViewBuilder
    private func customAsset(_ assetName: String) -> some View {
        let asset = Image(assetName)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()

        if explicitSize != nil {
            asset.frame(width: scaledExplicitSize, height: scaledExplicitSize)
        } else {
            // Anchor to a SQUARE SF Symbol bounding box (rather than the mapped
            // symbol's natural box) so custom assets render at their full 1:1
            // size regardless of how tall/narrow or wide/short the mapped
            // SF Symbol is. The anchor still scales with the ambient font and
            // Dynamic Type because `Image(systemName:)` size tracks the font.
            //
            // Background: the previous "use the mapped symbol as anchor"
            // approach caused custom assets (which are square) to be
            // squeezed by `scaledToFit` whenever the SF Symbol was non-square
            // (mic, folder, laptopcomputer, ...). Anchoring on a guaranteed-
            // square symbol fixes the whole class of issues in one place.
            Image(systemName: outpostIconSquareAnchorSymbol)
                .opacity(0)
                .accessibilityHidden(true)
                .overlay { asset }
        }
    }
}
