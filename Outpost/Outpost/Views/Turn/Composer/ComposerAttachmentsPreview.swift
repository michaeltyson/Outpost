// Modified by Michael Tyson for Outpost.
// FILE: ComposerAttachmentsPreview.swift
// Purpose: Horizontal scrolling strip of image-attachment tiles.
// Layer: View Component
// Exports: ComposerAttachmentsPreview
// Depends on: SwiftUI, ComposerAttachmentTile

import SwiftUI

struct ComposerAttachmentsPreview: View {
    let attachments: [TurnComposerImageAttachment]
    var tileSide: CGFloat = TurnAttachmentThumbnailMetrics.side
    let onRemove: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(alignment: .top, spacing: 8) {
                ForEach(attachments) { attachment in
                    ComposerAttachmentTile(attachment: attachment, side: tileSide, onRemove: onRemove)
                }
            }
            .padding(.trailing, 8)
        }
        .frame(height: tileSide)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
