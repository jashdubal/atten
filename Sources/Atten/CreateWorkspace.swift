import SwiftUI

/// Create, full-window, over whichever place it was opened from.
struct CreateWorkspace: View {
    @Bindable var model: AppModel
    let backTitle: String
    let leave: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                AttenBackButton(title: backTitle, action: leave)
                Spacer()
                Label("Studio", systemImage: "waveform")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .textCase(.uppercase)
                    .tracking(1.2)
                    .foregroundStyle(AttenColor.text2)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.horizontal, 24).padding(.vertical, 12)
            .opacity(model.createFlow.isDropTargeted ? 0.4 : 1)
            Rectangle().fill(AttenColor.hairline).frame(height: 1)
            CreateView(model: model)
        }
        .background(AttenColor.bg)
    }
}
