import SwiftUI

public struct InstructionsView: View {
    private var setupSQL: String {
        guard let url = Bundle.main.url(forResource: "database_setup", withExtension: "sql"),
              let sql = try? String(contentsOf: url, encoding: .utf8) else {
            return "database_setup.sql could not be loaded from the app bundle."
        }
        return sql
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                Text("How to Set Up ClipSync")
                    .font(.title)
                    .fontWeight(.bold)

                Text("ClipSync uses Supabase as a real-time, end-to-end encrypted clipboard backend.")
                    .foregroundColor(.secondary)

                StepView(
                    number: 1,
                    title: "Create a Supabase Project",
                    description: "Create a new project at supabase.com and wait for the database to finish provisioning."
                )

                StepView(
                    number: 2,
                    title: "Run the Setup SQL",
                    description: "Quit old ClipSync clients, empty the clipboard-images bucket if this is an upgrade, then run this complete script in Supabase SQL Editor. It intentionally resets the incompatible cloud schema.",
                    code: setupSQL
                )

                StepView(
                    number: 3,
                    title: "Get your API Keys",
                    description: "Copy the project API URL and the anon/publishable key from Supabase Project Settings."
                )

                StepView(
                    number: 4,
                    title: "Choose an E2E Secret",
                    description: "Use the same strong secret on every device that should share this clipboard. Profiles, text, thumbnails, and images are encrypted before upload."
                )

                Text("Enter those values on Home, choose this device's published name, and connect.")
                    .font(.headline)
                    .padding(.top)
            }
            .padding(24)
        }
    }
}

struct StepView: View {
    let number: Int
    let title: String
    let description: String
    var code: String? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ZStack {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 32, height: 32)
                Text("\(number)")
                    .font(.headline)
                    .foregroundColor(.white)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(title)
                    .font(.headline)

                Text(description)
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if let code {
                    ZStack(alignment: .topTrailing) {
                        ScrollView(.horizontal) {
                            Text(code)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .padding()
                        }
                        .frame(maxWidth: .infinity, minHeight: 180, maxHeight: 320)
                        .background(Color.black.opacity(0.1))
                        .cornerRadius(8)

                        Button {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(code, forType: .string)
                        } label: {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 14))
                                .padding(8)
                                .background(Color(nsColor: .windowBackgroundColor))
                                .clipShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .help("Copy setup SQL")
                        .padding(8)
                    }
                }
            }
        }
    }
}
