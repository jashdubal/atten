import AppKit
import AttenCore
import SwiftUI

/// Create's states: an empty stage, the editor with its inspector, the same
/// editor read-only while it is queued or narrated, and the finished cover.
struct CreateView: View {
    @Bindable var model: AppModel
    @Environment(\.attenReduceMotion) private var reduceMotion

    private var flow: CreateFlowModel { model.createFlow }

    var body: some View {
        @Bindable var flow = flow
        ZStack {
            switch flow.state {
            case .empty:
                CreateEmptyStage(flow: flow)
                    .transition(.opacity)
            case .editing, .generating, .queued:
                editor
                    .transition(.opacity)
            case .done:
                CreateDoneStage(model: model, flow: flow, book: flow.finishedBookID.flatMap(model.bookshelf.book(id:)))
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(AttenMotion.transitionAnimation(AttenMotion.state, reduceMotion: reduceMotion), value: flow.state)
        .dropDestination(for: URL.self) { urls, _ in
            guard let url = urls.first, flow.state == .empty || flow.state == .editing else { return false }
            flow.importDocument(from: url)
            return true
        } isTargeted: { targeted in
            withAnimation(AttenMotion.animation(AttenMotion.state, reduceMotion: reduceMotion)) {
                flow.isDropTargeted = targeted
            }
        }
        .sheet(isPresented: $flow.isCasting) {
            CastingSheet(model: model)
        }
        // Text handed over by a route into Create that is not typing — a
        // duplicated project — becomes a draft on the shelf like any other.
        .onAppear { if !flow.text.isEmpty { flow.scheduleSave() } }
    }

    private var editor: some View {
        HStack(spacing: 0) {
            CreateEditorColumn(model: model, flow: flow)
                .opacity(flow.isDropTargeted ? 0.5 : 1)
            Rectangle()
                .fill(AttenColor.hairline)
                .frame(width: 1)
            CreateInspector(model: model, flow: flow)
                .frame(width: 320)
        }
    }
}

// MARK: - Empty

private struct CreateEmptyStage: View {
    @Bindable var flow: CreateFlowModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        VStack(alignment: .leading, spacing: AttenSpacing.lg) {
            dropTarget
            HStack(spacing: AttenSpacing.sm) {
                actions
                Spacer()
                sample
            }
            .disabled(flow.importingName != nil)
            .opacity(flow.isDropTargeted ? 0.4 : 1)
            if let failure = flow.errorMessage, flow.importingName == nil {
                Text(failure)
                    .attenText(.callout)
                    .foregroundStyle(AttenColor.destructive)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: 840)
        .padding(AttenSpacing.xl)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder private var actions: some View {
        Button("Import file", systemImage: "arrow.down.doc", action: flow.openImportPanel)
            .buttonStyle(AttenPrimaryButtonStyle(monochrome: true))
            .keyboardShortcut("i")
        Button("Paste", systemImage: "doc.on.clipboard", action: flow.paste)
            .buttonStyle(AttenSecondaryButtonStyle())
        Button("Start writing", systemImage: "pencil", action: flow.startWriting)
            .buttonStyle(AttenSecondaryButtonStyle())
    }

    private var sample: some View {
        Button("Try a sample", action: flow.loadSample)
            .buttonStyle(AttenTertiaryButtonStyle())
    }

    private var dropTarget: some View {
        let shape = RoundedRectangle(cornerRadius: AttenRadius.panel, style: .continuous)
        let paper = scheme == .dark ? AttenColor.printInk : AttenColor.printPaper
        return VStack(alignment: .leading, spacing: AttenSpacing.md) {
            Label("New narration", systemImage: "waveform")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .textCase(.uppercase)
                .tracking(1)
                .foregroundStyle(AttenColor.text2)
            Text(flow.importingName != nil ? "Importing…" : flow.isDropTargeted ? "Release to import" : "Drop a document")
                .font(.system(size: 46, weight: .medium))
                .tracking(-1.6)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .foregroundStyle(AttenColor.text1)
            if let name = flow.importingName {
                HStack(spacing: AttenSpacing.xs) {
                    ProgressView().controlSize(.small)
                    Text(name).lineLimit(1).truncationMode(.middle)
                }
            } else {
                Text(CreateFlowModel.formats)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(AttenColor.text2)
            }
        }
        .padding(AttenSpacing.xl)
        .frame(maxWidth: .infinity, minHeight: 276, alignment: .leading)
        .background {
            LibraryPrint(plate: scheme == .dark ? .panorama : .daylight)
                .overlay {
                    LinearGradient(stops: [
                        .init(color: paper, location: 0.25),
                        .init(color: paper.opacity(0.82), location: 0.54),
                        .init(color: paper.opacity(0), location: 0.78)
                    ], startPoint: .leading, endPoint: .trailing)
                }
        }
        .clipShape(shape)
        .overlay {
            shape.strokeBorder(flow.isDropTargeted ? AttenColor.text1 : AttenColor.hairline,
                               lineWidth: flow.isDropTargeted ? 2 : 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

// MARK: - Editor

private struct CreateEditorColumn: View {
    @Bindable var model: AppModel
    @Bindable var flow: CreateFlowModel

    var body: some View {
        let extent = flow.spokenExtent
        let isGenerating = flow.state == .generating
        let isLocked = isGenerating || flow.state == .queued
        VStack(spacing: 0) {
            TextField("Title", text: $flow.title, prompt: Text(flow.resolvedTitle.isEmpty ? "Untitled" : flow.resolvedTitle).foregroundStyle(AttenColor.text3))
                .textFieldStyle(.plain)
                .font(.system(size: 34, weight: .medium))
                .tracking(-0.9)
                .foregroundStyle(AttenColor.text1)
                .disabled(isLocked)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(maxWidth: AlignedTextEditor.columnWidth, alignment: .leading)
                .padding(.horizontal, AttenSpacing.lg)
                .padding(.top, AttenSpacing.xl)
                .accessibilityLabel("Title")

            AlignedTextEditor(
                text: $flow.text,
                accessibilityLabel: "Text to narrate",
                spokenLength: isLocked ? (extent?.utf16Offset ?? 0) : nil,
                playingRange: isGenerating ? flow.playingSentenceRange.map { NSRange(location: $0.location, length: $0.length) } : nil,
                focusesOnAppear: flow.text.isEmpty
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            CreateStatusFooter(flow: flow, playerTitle: model.playerTitle)
        }
    }
}

/// The word count, listen estimate and save state below the editor, in the
/// same units the inspector uses (#101).
struct CreateStatusFooter: View {
    let flow: CreateFlowModel
    var playerTitle: String?

    var body: some View {
        Text(status)
            .attenText(.label)
            .foregroundStyle(AttenColor.text2)
            .frame(maxWidth: AlignedTextEditor.columnWidth, alignment: .leading)
            .padding(.horizontal, AttenSpacing.lg)
            .padding(.vertical, AttenSpacing.sm)
            // Clear of the player's ring, which floats at the bottom.
            .padding(.bottom, playerTitle == nil ? 0 : AttenMetrics.playerHeight)
            .accessibilityLabel(status.lowercased())
    }

    var status: String {
        let words = flow.wordCount
        var parts = [words == 1 ? "1 WORD" : ListenEstimator.wordsLabel(words)]
        if words > 0 { parts.append(ListenEstimator.listenLabel(flow.listenDuration)) }
        if flow.isSaved { parts.append("SAVED") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Done

private struct CreateDoneStage: View {
    let model: AppModel
    let flow: CreateFlowModel
    let book: BookRecord?
    @Environment(\.attenReduceMotion) private var reduceMotion
    @State private var hasLanded = false

    var body: some View {
        VStack {
            if let book {
                Group {
                    if let cover = model.bookshelf.covers.cover(for: book.id) {
                        Image(nsImage: cover).resizable().scaledToFill()
                    } else {
                        LibraryJacket(title: book.title, seed: AttenCore.LibraryItem.book(book).coverSeedKey,
                                      source: book.author ?? book.format.displayName, isPlaying: false)
                    }
                }
                    .frame(width: 220, height: 220 / AttenMetrics.coverAspectRatio)
                    .clipShape(RoundedRectangle(cornerRadius: AttenRadius.cover))
                    .task(id: book.id) { await model.bookshelf.covers.load(book) }
                    .attenMatchedCover(book.id)
                    .shadow(color: AttenColor.shadow.opacity(0.3), radius: 30, y: 16)
                    .scaleEffect(hasLanded || reduceMotion ? 1 : 0.92)
                    .opacity(hasLanded || reduceMotion ? 1 : 0)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            withAnimation(AttenMotion.animation(.large, reduceMotion: reduceMotion)) { hasLanded = true }
            try? await Task.sleep(for: .milliseconds(1400))
            guard !Task.isCancelled else { return }
            withAnimation(AttenMotion.animation(.large, reduceMotion: reduceMotion)) {
                flow.leaveForLibrary()
            }
        }
    }
}
