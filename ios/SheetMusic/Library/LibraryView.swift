import SwiftUI
import UniformTypeIdentifiers

/// The library: sheets still being recognised at the top, then every
/// saved score in the reader's own order.
struct LibraryView: View {
    @Environment(ScoreStore.self) private var store
    @Environment(UploadQueue.self) private var uploads

    @State private var picking = false
    @State private var showingUploadInfo = false
    @State private var showingSettings = false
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
            .overlay {
                if store.scores.isEmpty && store.pendingUploads.isEmpty {
                    ContentUnavailableView {
                        Label("No scores yet", systemImage: "music.note.list")
                    } description: {
                        Text("Upload a PDF of piano sheet music to add your first one.")
                    } actions: {
                        Button("Upload a PDF") { showingUploadInfo = true }
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
            .navigationTitle("Scores")
            .navigationDestination(for: ScoreRecord.self) { score in
                ScoreViewerView(score: score, store: store)
            }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Settings", systemImage: "gearshape") { showingSettings = true }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    EditButton()
                        .disabled(store.scores.isEmpty)
                }
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        showingUploadInfo = true
                    } label: {
                        Label("Upload", systemImage: "square.and.arrow.up")
                            .labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .sheet(isPresented: $showingUploadInfo) {
                UploadInfo {
                    showingUploadInfo = false
                    picking = true
                }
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

private struct UploadInfo: View {
    let choose: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Choose a PDF of piano sheet music. It's read into notes and page images that are kept only on this device.")
                Text("Recognition takes about 3–4 minutes, however long the sheet: every page is read at the same time. You'll see an estimate in your library while it works, and you can carry on using the app — or close it and come back later.")
                    .foregroundStyle(.secondary)
                Spacer()
                Button(action: choose) {
                    Label("Choose a PDF", systemImage: "doc.badge.plus")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding()
            .navigationTitle("Upload sheet music")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}
