import AttenCore
import SwiftUI

/// The two ways into an empty Library. No sample records are added to the shelf.
struct FirstLibrary: View {
    let importing: Bool
    let chooseFiles: () -> Void
    let write: () -> Void

    var body: some View {
        VStack(spacing: AttenSpacing.lg) {
            FirstLibraryArtwork()
                .accessibilityHidden(true)
                .allowsHitTesting(false)
            VStack(spacing: AttenSpacing.xs) {
                Text("What would you like to hear?")
                    .attenText(.title1)
                    .foregroundStyle(AttenColor.text1)
                    .accessibilityAddTraits(.isHeader)
                Text("Drop a book or document here")
                    .attenText(.body)
                    .foregroundStyle(AttenColor.text2)
            }
            .multilineTextAlignment(.center)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: AttenSpacing.sm) { actions }
                VStack(spacing: AttenSpacing.xs) { actions }
            }
            Text("EPUB, PDF, Word, Markdown and more")
                .attenText(.callout)
                .foregroundStyle(AttenColor.text2)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, AttenSpacing.lg)
    }

    @ViewBuilder private var actions: some View {
        Button(action: chooseFiles) {
            Label(importing ? "Importing…" : "Choose Files…", systemImage: "folder")
        }
        .buttonStyle(AttenPrimaryButtonStyle())
        .fixedSize()
        .disabled(importing)
        .help("Add to Library (⌘O)")
        Button(action: write) {
            Label("Write or Paste Text", systemImage: "square.and.pencil")
        }
        .buttonStyle(AttenSecondaryButtonStyle())
        .fixedSize()
    }
}

/// A paper jacket framing a sunset. The reflection follows the bars of a
/// waveform, but stays still and unlit until there is real audio to play.
private struct FirstLibraryArtwork: View {
    private let sea = OKLCHColor(lightness: 0.38, chroma: 0.07, hue: 194)
    private let paper = AttenColor.cover(OKLCHColor(lightness: 0.95, chroma: 0.06, hue: 85))

    var body: some View {
        ZStack {
            jacket(hue: 229, angle: -17, x: -65)
            jacket(hue: 48, angle: 17, x: 65)
            ZStack {
                LinearGradient(
                    colors: [AttenColor.cover(sea), paper, AttenColor.cover(sea)],
                    startPoint: .top, endPoint: .bottom
                )
                Circle().fill(paper).frame(width: 42, height: 42).offset(y: -10)
                VStack(spacing: 0) {
                    Spacer()
                    ZStack(alignment: .top) {
                        LinearGradient(
                            colors: [AttenColor.cover(sea), AttenColor.cover(.init(lightness: 0.22, chroma: 0.04, hue: 217))],
                            startPoint: .top, endPoint: .bottom
                        )
                        HStack(alignment: .top, spacing: 3) {
                            let lengths: [CGFloat] = [3, 6, 4, 9, 17, 12, 26, 37, 22, 14, 20, 8, 5, 8, 3]
                            ForEach(lengths.indices, id: \.self) { index in
                                Capsule().fill(paper).frame(width: 2, height: lengths[index])
                            }
                        }
                        .padding(.top, AttenSpacing.xs)
                    }
                    .frame(height: 66)
                }
            }
            .frame(width: 106, height: 150)
            .overlay(alignment: .leading) { binding }
            .attenCoverFrame(tint: sea)
        }
        .frame(width: 246, height: 170)
    }

    private var binding: some View {
        Rectangle().fill(AttenColor.shadow.opacity(0.18)).frame(width: 2).padding(.leading, 7)
    }

    private func jacket(hue: Double, angle: Double, x: CGFloat) -> some View {
        let tint = OKLCHColor(lightness: 0.64, chroma: 0.10, hue: hue)
        return LinearGradient(
            colors: [AttenColor.cover(tint), AttenColor.cover(.init(lightness: 0.4, chroma: 0.09, hue: hue))],
            startPoint: .topLeading, endPoint: .bottomTrailing
        )
        .frame(width: 90, height: 128)
        .overlay {
            ZStack {
                ForEach(0..<6, id: \.self) { ring in
                    Circle()
                        .stroke(paper.opacity(0.35), lineWidth: 0.75)
                        .frame(width: CGFloat(48 + ring * 12))
                }
            }
            .offset(x: x < 0 ? 20 : -20, y: x < 0 ? 28 : -28)
        }
        .overlay(alignment: .leading) { binding }
        .attenCoverFrame(tint: tint)
        .rotationEffect(.degrees(angle))
        .offset(x: x, y: 5)
    }
}
