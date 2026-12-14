import SwiftUI

struct SettingsView: View {
    @Environment(ScoreStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("Scores", value: "\(store.scores.count)")
                    LabeledContent("Space used", value: ByteCountFormatter.string(fromByteCount: store.bytesUsed(), countStyle: .file))
                } header: {
                    Text("This device")
                } footer: {
                    Text("Every sheet lives only on this device. The server keeps nothing once a sheet is recognised, and never records your playing.")
                }

                Section("Version") {
                    LabeledContent("App", value: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "—")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
