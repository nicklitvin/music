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
                Section {
                    // Sheets still being recognised sit at the top, each
                    // showing its own state.
                    ForEach(store.pendingUploads) { upload in
                        PendingRow(upload: upload)
                            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                Button("Delete", systemImage: "trash", role: .destructive) { uploads.cancel(upload.id) }
                            }
                    }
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
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 4).fill(.quaternary)
                Image(systemName: upload.error == nil ? "music.note" : "exclamationmark.triangle")
                    .foregroundStyle(upload.error == nil ? Color.secondary : Color.red)
                    .symbolEffect(.pulse, isActive: upload.error == nil)
            }
            .frame(width: 44, height: 58)

            VStack(alignment: .leading, spacing: 6) {
                Text(upload.fileName).font(.headline).lineLimit(2)
                if upload.error == nil {
                    TimelineView(.periodic(from: .now, by: 0.5)) { context in
                        let progress = uploads.progress(for: upload, at: context.date)
                        VStack(alignment: .leading, spacing: 4) {
                            ProgressBar(value: progress)
                            HStack {
                                Text(uploads.statusLabel(for: upload, progress: progress))
                                Spacer()
                                Text("\(Int(progress * 100))%").monospacedDigit()
                            }
                            .font(.footnote)
                            .foregroundStyle(uploads.live[upload.id]?.warning != nil ? Color.red : Color.secondary)
                        }
                    }
                } else {
                    Text(uploads.statusLabel(for: upload, progress: 0))
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            }
            Spacer(minLength: 0)
            if upload.error != nil {
                Button("Retry", systemImage: "arrow.clockwise") { uploads.retry(upload.id) }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
            }
        }
        .padding(.vertical, 2)
    }
}

/// A rounded bar that glides between values, with a soft shine moving
/// across it so it reads as busy even while a slow page holds it still.
private struct ProgressBar: View {
    let value: Double

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width * min(max(value, 0.03), 1)
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(LinearGradient(
                        colors: [Color.accentColor.opacity(0.75), Color.accentColor],
                        startPoint: .leading,
                        endPoint: .trailing
                    ))
                    .frame(width: width)
                    .overlay {
                        TimelineView(.animation) { context in
                            let phase = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.6) / 1.6
                            LinearGradient(
                                colors: [.clear, .white.opacity(0.45), .clear],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                            .frame(width: 60)
                            .offset(x: -60 + (width + 60) * phase)
                        }
                        .frame(width: width, alignment: .leading)
                        .clipShape(Capsule())
                    }
                    .animation(.easeInOut(duration: 0.5), value: width)
            }
        }
        .frame(height: 8)
        .accessibilityElement()
        .accessibilityLabel("Progress")
        .accessibilityValue("\(Int(value * 100)) percent")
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

                // Only when there are scores to reorder: disabled, it looked
                // like a button that didn't work.
                if canEdit || editing {
                    Button(action: toggleEditing) {
                        Image(systemName: editing ? "checkmark" : "arrow.up.arrow.down")
                            .frame(width: 50, height: 50)
                    }
                    .accessibilityLabel(editing ? "Done" : "Reorder")
                    .glassCircle()
                }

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
