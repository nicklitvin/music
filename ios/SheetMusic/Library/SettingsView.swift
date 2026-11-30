import SwiftUI

struct SettingsView: View {
    @Environment(ScoreStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @AppStorage(ServerConfig.storageKey) private var serverURL = ServerConfig.defaultBaseURL

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Server", text: $serverURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if serverURL != ServerConfig.defaultBaseURL {
                        Button("Use \(ServerConfig.defaultBaseURL)") { serverURL = ServerConfig.defaultBaseURL }
                    }
                } header: {
                    Text("Server")
                } footer: {
                    Text("Where sheets are recognised and playing is followed. Only change this to use your own backend, e.g. http://192.168.1.20:8000 on your network.")
                }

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
