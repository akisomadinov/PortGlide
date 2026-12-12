import SwiftUI

struct ServiceListRow: View {
    let title: String
    let subtitle: String
    let systemImage: String
    let state: ConnectionState
    let primaryTitle: String
    let primaryAction: () -> Void
    var secondaryTitle: String?
    var secondaryAction: (() -> Void)?
    var primaryDisabled = false

    @Environment(\.narrowPortGlideLayout) private var narrow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                summary
                if !narrow { Spacer(minLength: 4); actions }
            }
            if narrow { HStack { actions }.padding(.leading, 40) }
        }
        .padding(.vertical, narrow ? 5 : 10)
        .contentShape(Rectangle())
    }

    @ViewBuilder private var summary: some View {
            Image(systemName: systemImage)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 30, height: 30)
                .background(Color.accentColor.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))

            VStack(alignment: .leading, spacing: 5) {
                Text(title).font(.headline)
                Text(subtitle).font(.caption).foregroundStyle(.secondary)
                StatusBadge(state: state)
            }

    }

    @ViewBuilder private var actions: some View {

            if let secondaryTitle, let secondaryAction {
                Button(secondaryTitle, action: secondaryAction)
                    .buttonStyle(.bordered)
            }
            if state.isActive {
                Button(primaryTitle, action: primaryAction)
                    .buttonStyle(.bordered)
                    .disabled(isWorking || primaryDisabled)
            } else {
                Button(primaryTitle, action: primaryAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(isWorking || primaryDisabled)
            }
    }

    private var isWorking: Bool {
        if case .working = state { return true }
        return false
    }
}
