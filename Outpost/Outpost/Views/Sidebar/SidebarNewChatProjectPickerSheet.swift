// Modified by Michael Tyson for Outpost.
// FILE: SidebarNewChatProjectPickerSheet.swift
// Purpose: Minimal "Start new chat" sheet that lets the user choose a project or start without one.
// Layer: View
// Exports: SidebarNewChatProjectPickerSheet
// Depends on: SidebarProjectChoice, AppFont, CodexWorktreeIcon

import SwiftUI

struct SidebarNewChatProjectPickerSheet: View {
    let choices: [SidebarProjectChoice]
    var showsWithoutProjectOption = true
    let onSelectProject: (SidebarProjectChoice) -> Void
    let onSelectWithoutProject: () -> Void
    let onBrowseLocalFolder: () -> Void

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if showsWithoutProjectOption {
                    Section {
                        Button {
                            dismiss()
                            onSelectWithoutProject()
                        } label: {
                            projectRow(
                                icon: AnyView(
                                    OutpostIcon.image(systemName: "bubble.left.and.bubble.right")
                                        .font(AppFont.body(weight: .medium))
                                        .foregroundStyle(.secondary)
                                ),
                                title: "No Project",
                                subtitle: "Start a conversation in Chats."
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }

                if !choices.isEmpty {
                    Section("Local") {
                        ForEach(choices) { choice in
                            Button {
                                dismiss()
                                onSelectProject(choice)
                            } label: {
                                projectRow(
                                    icon: AnyView(
                                        Group {
                                            if choice.iconSystemName == "outpost.worktree" {
                                                CodexWorktreeIcon(pointSize: 16, weight: .medium)
                                            } else {
                                                OutpostIcon.image(systemName: choice.iconSystemName)
                                                    .font(AppFont.body(weight: .medium))
                                            }
                                        }
                                        .foregroundStyle(.secondary)
                                    ),
                                    title: choice.label,
                                    subtitle: nil
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                } else {
                    Section {
                        Text("No projects yet.")
                            .font(AppFont.body())
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("Local")
                    }
                }

                Section {
                    Button {
                        onBrowseLocalFolder()
                    } label: {
                        projectRow(
                            icon: AnyView(
                                OutpostIcon.image(systemName: "folder.badge.plus")
                                    .font(AppFont.body(weight: .medium))
                                    .foregroundStyle(.secondary)
                            ),
                            title: "Add Local Folder",
                            subtitle: "Browse or create a folder on your device."
                        )
                    }
                    .buttonStyle(.plain)
                } header: {
                    Text("Add")
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                        .textCase(nil)
                }
            }
            .listStyle(.insetGrouped)
            .scrollContentBackground(.hidden)
            .navigationTitle("Start new chat")
            .navigationBarTitleDisplayMode(.inline)
            .tint(.primary)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") {
                        dismiss()
                    }
                    .tint(.secondary)
                }
            }
        }
        .presentationDetents(choices.count > 4 ? [.fraction(0.75), .large] : [.fraction(0.75)])
        .presentationDragIndicator(.visible)
    }

    @ViewBuilder
    private func projectRow(icon: AnyView, title: String, subtitle: String?) -> some View {
        HStack(alignment: subtitle == nil ? .center : .top, spacing: 12) {
            icon
                .frame(width: 22, alignment: .center)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(AppFont.body(weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let subtitle {
                    Text(subtitle)
                        .font(AppFont.caption())
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            OutpostIcon.image(systemName: "chevron.right")
                .font(AppFont.caption(weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }
}

// MARK: - Previews

#if DEBUG
private enum SidebarNewChatProjectPickerSheetPreviewData {
    static let sampleChoices: [SidebarProjectChoice] = [
        SidebarProjectChoice(
            id: "dpcode-website",
            label: "dpcode-website",
            iconSystemName: "laptopcomputer",
            projectPath: "/Users/demo/Developer/dpcode-website",
            sortDate: Date()
        ),
        SidebarProjectChoice(
            id: "openusage",
            label: "openusage",
            iconSystemName: "laptopcomputer",
            projectPath: "/Users/demo/Developer/openusage",
            sortDate: Date()
        ),
        SidebarProjectChoice(
            id: "Outpost",
            label: "Outpost",
            iconSystemName: "laptopcomputer",
            projectPath: "/Users/demo/Developer/Outpost",
            sortDate: Date()
        )
    ]
}

#Preview("Light") {
    Color.gray.opacity(0.15).ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            SidebarNewChatProjectPickerSheet(
                choices: SidebarNewChatProjectPickerSheetPreviewData.sampleChoices,
                onSelectProject: { _ in },
                onSelectWithoutProject: {},
                onBrowseLocalFolder: {}
            )
        }
}

#Preview("Dark") {
    Color.gray.opacity(0.15).ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            SidebarNewChatProjectPickerSheet(
                choices: SidebarNewChatProjectPickerSheetPreviewData.sampleChoices,
                onSelectProject: { _ in },
                onSelectWithoutProject: {},
                onBrowseLocalFolder: {}
            )
        }
        .preferredColorScheme(.dark)
}

#Preview("Empty") {
    Color.gray.opacity(0.15).ignoresSafeArea()
        .sheet(isPresented: .constant(true)) {
            SidebarNewChatProjectPickerSheet(
                choices: [],
                onSelectProject: { _ in },
                onSelectWithoutProject: {},
                onBrowseLocalFolder: {}
            )
        }
}
#endif
