import SwiftUI

/// Stealth-only setting in the Danger Zone. Use wrapping rows so that long
/// translations and larger text sizes leave the full action visible.
struct PanicGesturePicker: View {
    @ThemedPalette private var palette
    @Binding var mode: PanicGestureMode
    @State private var pendingMode: PanicGestureMode?

    static let title = String(localized: "app_info.settings.danger.gesture_title", defaultValue: "Triple-tap the top bar")

    var body: some View {
        Text(Self.title)
            .bitchatFont(size: 12, weight: .semibold)
            .foregroundColor(palette.primary)

        VStack(spacing: 0) {
            ForEach(PanicGestureMode.allCases, id: \.self) { option in
                Button {
                    guard option != mode else { return }
                    if option == .confirm {
                        mode = .confirm
                    } else {
                        pendingMode = option
                    }
                } label: {
                    HStack {
                        Image(systemName: mode == option ? "checkmark.circle.fill" : "circle")
                            .foregroundColor(mode == option ? palette.accent : palette.secondary)
                            .accessibilityHidden(true)
                        Text(Self.label(for: option))
                            .bitchatFont(size: 12)
                            .foregroundColor(palette.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(mode == option ? .isSelected : [])
            }
        }
        .alert(
            Self.title,
            isPresented: Binding(
                get: { pendingMode != nil },
                set: { if !$0 { pendingMode = nil } }
            ),
            presenting: pendingMode
        ) { target in
            Button(String(localized: "save"), role: .destructive) { mode = target }
            Button(String(localized: "common.cancel"), role: .cancel) {}
        } message: { target in
            Text(target == .instant
                 ? String(localized: "app_info.settings.danger.gesture_arm", defaultValue: "Allow a triple-tap to erase everything without confirmation?")
                 : String(localized: "app_info.settings.danger.gesture_disable", defaultValue: "Disable triple-tap wipe? You can still wipe from Settings."))
        }

        Text(PanicGestureMode.resetNote)
            .bitchatFont(size: 11)
            .foregroundColor(palette.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }

    static func label(for option: PanicGestureMode) -> String {
        switch option {
        case .confirm: String(localized: "app_info.settings.danger.gesture_confirm", defaultValue: "Ask first")
        case .instant: String(localized: "app_info.settings.danger.gesture_instant", defaultValue: "Wipe without asking")
        case .off: String(localized: "common.toggle.off")
        }
    }
}
