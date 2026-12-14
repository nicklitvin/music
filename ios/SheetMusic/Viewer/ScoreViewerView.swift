import SwiftUI
import UIKit

/// The whole sheet as one continuous scroll that follows the reader.
struct ScoreViewerView: View {
    let score: ScoreRecord
    let store: ScoreStore

    @State private var model: ViewerModel?
    @State private var position = ScrollPosition(edge: .top)
    @State private var showingInfo = false
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        Group {
            if let model {
                sheet(model)
            } else {
                ProgressView()
            }
        }
        .navigationTitle(score.title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            // Built here rather than in init: SwiftUI re-creates this view
            // freely, and the notes are read from disk.
            if model == nil {
                model = ViewerModel(score: score, notes: store.boundingBoxes(for: score))
            }
            // A sheet on a music stand must not go dark mid-piece.
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            model?.tracking.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase) { _, phase in
            // The microphone stops in the background anyway; say so plainly.
            if phase == .background { model?.tracking.stop() }
        }
        .sheet(isPresented: $showingInfo) { ViewerInfo() }
    }

    private func sheet(_ model: ViewerModel) -> some View {
        GeometryReader { geometry in
            ScrollView {
                LazyVStack(spacing: ViewerModel.pageSpacing) {
                    ForEach(Array(score.pages.enumerated()), id: \.element.pageIndex) { index, page in
                        let size = CGSize(width: geometry.size.width, height: model.displayHeight(page))
                        PageImage(url: store.pageURL(score, page), size: size)
                            .frame(width: size.width, height: size.height)
                            .overlay(alignment: .top) { highlight(model, page: page, index: index) }
                            .contentShape(Rectangle())
                            .onTapGesture(coordinateSpace: .local) { location in
                                model.tapped(pageAt: index, y: location.y)
                            }
                            .accessibilityLabel("Page \(page.pageIndex + 1)")
                    }
                }
                // Room to bring the last lines up to the reading position.
                .padding(.bottom, geometry.size.height * 0.5)
            }
            .scrollPosition($position)
            .onScrollGeometryChange(for: ScrollMetrics.self) { scroll in
                ScrollMetrics(top: scroll.visibleRect.minY, height: scroll.visibleRect.height)
            } action: { _, metrics in
                model.metrics = metrics
            }
            .onScrollPhaseChange { _, phase in
                model.scrollPhaseChanged(to: phase)
            }
            .onChange(of: model.scrollRequest) { _, request in
                guard let request else { return }
                withAnimation(.easeInOut(duration: 0.45)) {
                    position.scrollTo(y: request.y)
                }
            }
            .onAppear { model.width = geometry.size.width }
            .onChange(of: geometry.size.width) { _, width in model.width = width }
        }
        .background(Color(.systemGroupedBackground))
        .safeAreaInset(edge: .top, spacing: 0) {
            if let error = model.tracking.error {
                Text(error)
                    .font(.callout)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity)
                    .background(.red.opacity(0.9))
                    .foregroundStyle(.white)
            }
        }
        .safeAreaInset(edge: .bottom) {
            GlassGroup {
                HStack(spacing: 12) {
                    Button { showingInfo = true } label: {
                        Image(systemName: "info")
                            .font(.title3)
                            .frame(width: 50, height: 50)
                    }
                    .accessibilityLabel("About this screen")
                    .glassCircle()

                    Spacer()

                    LevelMeter(level: model.tracking.level, active: model.tracking.isListening)
                        .padding(.horizontal, 16)
                        .frame(height: 50)
                        .glassPanel()

                    Button {
                        model.toggleListening()
                    } label: {
                        Label(
                            model.tracking.isListening ? "Stop" : "Record",
                            systemImage: model.tracking.isListening ? "stop.fill" : "mic.fill"
                        )
                        .font(.headline)
                        .padding(.horizontal, 20)
                        .frame(height: 50)
                    }
                    .glassCapsule(tint: model.tracking.isListening ? .red : .accentColor)
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 20)
                .padding(.bottom, 4)
            }
        }
    }

    @ViewBuilder
    private func highlight(_ model: ViewerModel, page: ScorePageInfo, index: Int) -> some View {
        if let band = model.highlight(onPageAt: index) {
            let scale = model.scale(page)
            Rectangle()
                .fill(Color.accentColor.opacity(0.22))
                .overlay(alignment: .leading) {
                    Rectangle().fill(Color.accentColor).frame(width: 4)
                }
                .frame(height: band.height * scale)
                .offset(y: band.top * scale)
                .allowsHitTesting(false)
                .animation(.easeInOut(duration: 0.2), value: band.top)
        }
    }
}

/// How loud the server says the playing is, on a log scale. A session that
/// can't hear you shows it here at once, rather than as a sheet that never
/// moves.
private struct LevelMeter: View {
    let level: Double
    let active: Bool

    var body: some View {
        // PCM16 RMS: ~30 is a quiet room, a few thousand is playing.
        let fraction = active ? min(1, max(0, log10(max(level, 1)) / 4)) : 0
        HStack(spacing: 6) {
            Image(systemName: "waveform")
                .foregroundStyle(active ? .primary : .secondary)
            Capsule()
                .fill(.quaternary)
                .frame(width: 56, height: 6)
                .overlay(alignment: .leading) {
                    Capsule()
                        .fill(fraction > 0.5 ? Color.green : Color.orange)
                        .frame(width: 56 * fraction, height: 6)
                }
        }
        .accessibilityElement()
        .accessibilityLabel(active ? "Input level" : "Not listening")
        .accessibilityValue("\(Int(fraction * 100)) percent")
    }
}

private struct ViewerInfo: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Text("The whole sheet is one continuous scroll. Tap Record and play — the sheet follows where it hears you.")
                Label("Tap a line to say where you are. The highlight moves there and the sheet follows on from it as you play.", systemImage: "hand.tap")
                Label("Scroll to look around any time. It doesn't change where you are, and the sheet waits a few seconds before following again.", systemImage: "scroll")
                Label("The meter by Record shows how loud the server hears you. If it barely moves, move the phone closer.", systemImage: "waveform")
                Label("Your playing is never recorded — audio is analysed as it arrives and discarded. The server keeps a log of the notes it heard and where it placed you, to debug tracking.", systemImage: "lock")
            }
            .navigationTitle("Following along")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}
