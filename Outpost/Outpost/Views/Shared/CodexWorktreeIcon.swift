// Modified by Michael Tyson for Outpost.
// FILE: CodexWorktreeIcon.swift
// Purpose: Shared fork + worktree icons so branching affordances stay visually aligned across the app.
// Layer: View Component
// Exports: CodexForkIcon, CodexWorktreeIcon, CodexWorktreeMenuLabelRow
// Depends on: SwiftUI, AppFont

import SwiftUI
import UIKit

struct CodexForkIcon: View {
    var pointSize: CGFloat = 13

    var body: some View {
        OutpostIcon.image(systemName: "outpost.fork", size: pointSize)
    }
}

struct CodexWorktreeIcon: View {
    var pointSize: CGFloat = 13
    var weight: Font.Weight = .regular

    var body: some View {
        OutpostIcon.image(
            systemName: "outpost.worktree",
            size: pointSize,
            weight: weight
        )
    }

    static func menuImage(pointSize: CGFloat = 13, weight _: UIImage.SymbolWeight = .regular) -> UIImage {
        guard let base = OutpostIcon.uiImage(systemName: "outpost.worktree") else {
            return UIImage()
        }
        let size = CGSize(width: pointSize, height: pointSize)
        let format = UIGraphicsImageRendererFormat.default()
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        let resized = renderer.image { _ in
            base.draw(in: CGRect(origin: .zero, size: size))
        }
        return resized.withRenderingMode(.alwaysTemplate)
    }

    // Matches the UIKit menu glyph metric used by `OutpostIcon.menuUIImage`.
    static func toolbarMenuUIImage() -> UIImage {
        menuImage(pointSize: AppMenuPresentation.glyphPointSize, weight: .regular)
    }
}

struct CodexWorktreeMenuLabelRow: View {
    let title: String
    var pointSize: CGFloat = 13
    var weight: UIImage.SymbolWeight = .regular

    var body: some View {
        HStack(spacing: 10) {
            Image(uiImage: CodexWorktreeIcon.menuImage(pointSize: pointSize, weight: weight))
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: pointSize, height: pointSize)
            Text(title)
        }
    }
}
