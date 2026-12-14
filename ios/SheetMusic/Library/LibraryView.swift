import SwiftUI
import UniformTypeIdentifiers

/// The library: sheets still being recognised at the top, then every
/// saved score in the reader's own order.
struct LibraryView: View {
    @Environment(ScoreStore.self) private var store
    @Environment(UploadQueue.self) private var uploads

    @State private var picking = false
    @State private var showingSettings = false
    @State private var editMode: EditMode = .inactive
    @State private var deleteTarget: ScoreRecord?
    @State private var importError: String?

    var body: some View {
        NavigationStack {
            List {
                if !store.pendingUploads.isEmpty {
                    Section("Recognising") {
                        ForEach(store.pendingUploads) { upload in
                            PendingRow(upload: upload)
                        }
                    }
                }
                Section {
                    ForEach(store.scores) { score in
                        NavigationLink(value: score) {
                            ScoreRow(score: score)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button("Delete", systemImage: "trash", role: .destructive) { deleteTarget = score }
                        }
                    }
                    .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                }
            }
            .environment(\.editMode, $editMode)
            .safeAreaInset(edge: .bottom) {
                BottomBar(
                    editing: editMode.isEditing,
                    canEdit: !store.scores.isEmpty,
                    settings: { showingSettings = true },
                    toggleEditing: {
                        withAnimation { editMode = editMode.isEditing ? .inactive : .active }
                    },
                    upload: { picking = true }
                )
            }
            .onChange(of: store.scores.isEmpty) { _, empty in
                if empty { editMode = .inactive }
            }
            .overlay {
                if store.scores.isEmpty && store.pendingUploads.isEmpty {
                    ContentUnavailableView {
                        Label("No scores yet", systemImage: "music.note.list")
                    } description: {
                        Text("Tap Upload to add a PDF.")
                    }
                }
            }
            .navigationTitle("Scores")
            .navigationDestination(for: ScoreRecord.self) { score in
                ScoreViewerView(score: score, store: store)
            }
            .sheet(isPresented: $showingSettings) { SettingsView() }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.pdf]) { result in
                switch result {
                case .success(let url):
                    do {
                        try uploads.start(pickedPDF: url)
                    } catch {
                        importError = "Couldn't read that PDF: \(error.localizedDescription)"
                    }
                case .failure(let error):
                    importError = error.localizedDescription
                }
            }
            .confirmationDialog(
                "Delete score?",
                isPresented: Binding(get: { deleteTarget != nil }, set: { if !$0 { deleteTarget = nil } }),
                titleVisibility: .visible,
                presenting: deleteTarget
            ) { score in
                Button("Delete \(score.title)", role: .destructive) { store.delete(score) }
            } message: { score in
                Text("\"\(score.title)\" will be removed from this device. This can't be undone.")
            }
            .alert(
                "Upload failed",
                isPresented: Binding(get: { importError != nil }, set: { if !$0 { importError = nil } })
            ) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importError ?? "")
            }
        }
    }
}

private struct ScoreRow: View {
    let score: ScoreRecord
    @Environment(ScoreStore.self) private var store

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let first = score.pages.first {
                    PageImage(url: store.pageURL(score, first), size: CGSize(width: 44, height: 58))
                } else {
                    Color.secondary.opacity(0.2)
                }
            }
            .frame(width: 44, height: 58)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .overlay(RoundedRectangle(cornerRadius: 4).stroke(.quaternary))

            VStack(alignment: .leading, spacing: 2) {
                Text(score.title).font(.headline).lineLimit(2)
                Text("\(score.pages.count) page\(score.pages.count == 1 ? "" : "s")")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct PendingRow: View {
    let upload: PendingUploadRecord
    @Environment(UploadQueue.self) private var uploads

    var body: some View {
        let live = uploads.live[upload.id]
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                if upload.error == nil { ProgressView() }
                else { Image(systemName: "exclamationmark.triangle").foregroundStyle(.red) }
            }
            .frame(width: 44, height: 58)

            VStack(alignment: .leading, spacing: 4) {
                Text(upload.fileName).font(.headline).lineLimit(2)
                Text(uploads.statusLabel(for: upload))
                    .font(.subheadline)
                    .foregroundStyle(upload.error != nil || live?.warning != nil ? Color.red : Color.secondary)
                if upload.error == nil, live?.phase == .uploading {
                    ProgressView(value: live?.uploadProgress ?? 0)
                }
            }
            Spacer(minLength: 0)
            if upload.error != nil {
                Button("Retry", systemImage: "arrow.clockwise") { uploads.retry(upload.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
            Button(upload.error != nil ? "Dismiss" : "Cancel", systemImage: "xmark") { uploads.cancel(upload.id) }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
    }
}

/// Settings, reorder and upload, floating over the bottom of the list in
/// Liquid Glass (plain material before iOS 26).
private struct BottomBar: View {
    let editing: Bool
    let canEdit: Bool
    let settings: () -> Void
    let toggleEditing: () -> Void
    let upload: () -> Void

    var body: some View {
        GlassGroup {
            HStack(spacing: 12) {
                Button(action: settings) {
                    Image(systemName: "gearshape")
                        .frame(width: 50, height: 50)
                }
                .accessibilityLabel("Settings")
                .glassCircle()

                Spacer()

                Button(action: toggleEditing) {
                    Image(systemName: editing ? "checkmark" : "arrow.up.arrow.down")
                        .frame(width: 50, height: 50)
                }
                .accessibilityLabel(editing ? "Done" : "Reorder")
                .disabled(!canEdit && !editing)
                .glassCircle()

                Button(action: upload) {
                    Label("Upload", systemImage: "plus")
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .frame(height: 50)
                }
                .glassCapsule()
            }
            .font(.title3)
            .foregroundStyle(.primary)
            .padding(.horizontal, 20)
            .padding(.bottom, 4)
        }
    }
}
