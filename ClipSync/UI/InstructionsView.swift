import AppKit
import SwiftUI

public struct InstructionsView: View {
    @State private var showsSQL = false
    @State private var pendingAction: SQLAction?

    private enum SQLAction {
        case copy
        case view
    }

    private var setupSQL: String {
        guard let url = Bundle.main.url(forResource: "database_setup", withExtension: "sql"),
              let sql = try? String(contentsOf: url, encoding: .utf8) else {
            return "database_setup.sql could not be loaded from the app bundle."
        }
        return sql
    }

    public var body: some View {
        SettingsPage(
            "Help & Setup",
            subtitle: "Set up a dedicated Supabase project or revisit the connection requirements."
        ) {
            SettingsSection("Setup") {
                SetupStep(
                    number: 1,
                    title: "Create a Supabase project",
                    detail: "Create a dedicated project and wait for database provisioning to finish."
                )
                SetupStep(
                    number: 2,
                    title: "Run the setup SQL",
                    detail: "Quit older clients and run the bundled script in Supabase SQL Editor. On a project ClipSync already uses, this permanently deletes everything ClipSync has stored there."
                )
                SetupStep(
                    number: 3,
                    title: "Collect the project credentials",
                    detail: "Copy the project URL and anon or publishable key from Supabase Project Settings."
                )
                SetupStep(
                    number: 4,
                    title: "Connect every trusted device",
                    detail: "Enter the same generated E2E secret on each device that should share this clipboard."
                )
            }

            Divider()

            SettingsSection(
                "Database Script",
                detail: "For a new project only. Running it again permanently deletes all ClipSync cloud items and devices in that project."
            ) {
                HStack {
                    Button {
                        pendingAction = .copy
                    } label: {
                        Label("Copy Setup SQL", systemImage: "doc.on.doc")
                    }

                    Button(showsSQL ? "Hide SQL" : "View SQL") {
                        if showsSQL { toggleSQL() } else { pendingAction = .view }
                    }
                }

                if showsSQL {
                    ScrollView([.horizontal, .vertical]) {
                        Text(setupSQL)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(12)
                    }
                    .frame(height: 260)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay {
                        RoundedRectangle(cornerRadius: 6)
                            .stroke(Color(nsColor: .separatorColor), lineWidth: 1)
                    }
                }
            }
        }
        .confirmationDialog(
            "This script deletes existing cloud data",
            isPresented: Binding(get: { pendingAction != nil }, set: { if !$0 { pendingAction = nil } }),
            titleVisibility: .visible,
            presenting: pendingAction
        ) { action in
            Button(action == .copy ? "Copy SQL" : "Show SQL", role: .destructive) {
                if action == .copy { copySQL() } else { toggleSQL() }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Running it on a project ClipSync already uses permanently deletes every ClipSync item and device stored there, for all your devices. Run it only on a new project. Clipboard history saved on this Mac is not affected.")
        }
    }

    private func toggleSQL() {
        withAnimation(.easeInOut(duration: 0.15)) { showsSQL.toggle() }
    }

    private func copySQL() {
        AppDependencies.shared.syncEngine.copySensitiveTextToClipboard(setupSQL)
    }
}

private struct SetupStep: View {
    let number: Int
    let title: String
    let detail: String

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(number)")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 22, height: 22)
                .background(Color.accentColor)
                .clipShape(Circle())
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title).fontWeight(.medium)
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 3)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Step \(number), \(title). \(detail)")
    }
}
