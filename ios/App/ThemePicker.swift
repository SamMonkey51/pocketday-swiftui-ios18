import SwiftUI

struct ThemePicker: View {
    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 245, maximum: 440), spacing: 16)], spacing: 16) {
                ForEach(Appearance.allCases) { choice in
                    let selected = choice == VDTheme.current
                    Button {
                        ThemeSelection.shared.current = choice
                    } label: {
                        VStack(spacing: 0) {
                            ThemePreview(choice: choice)
                            HStack {
                                Text(choice.title).font(.headline)
                                Spacer()
                                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selected ? VDTheme.mint : VDTheme.textSecondary)
                                    .accessibilityHidden(true)
                            }
                            .padding(14)
                            .foregroundStyle(VDTheme.textPrimary)
                            .background(VDTheme.cardElevated)
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay {
                            RoundedRectangle(cornerRadius: 18)
                                .strokeBorder(selected ? VDTheme.mint : VDTheme.border, lineWidth: selected ? 2 : 1)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(16)
        }
        .background(ThemeBackdrop())
        .navigationTitle("界面主题")
        .navigationBarTitleDisplayMode(.inline)
    }
}

private struct ThemePreview: View {
    let choice: Appearance
    private var colors: Palette { choice.palette }

    var body: some View {
        colors.bg
            .aspectRatio(2.5, contentMode: .fit)
            .overlay {
                if let art = choice.artwork {
                    Image(art + "-card").resizable().scaledToFill()
                } else {
                    HStack(spacing: 12) {
                        VStack(spacing: 8) {
                            ForEach(0..<3) { index in
                                Circle().fill(index == 0 ? colors.action : colors.secondary.opacity(0.3))
                                    .frame(width: 22, height: 22)
                            }
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Capsule().fill(colors.primary).frame(width: 86, height: 7)
                            Capsule().fill(colors.secondary.opacity(0.5)).frame(height: 6)
                            HStack {
                                Image(systemName: "waveform").foregroundStyle(colors.action)
                                Spacer()
                                Capsule().fill(colors.accent).frame(width: 42, height: 16)
                            }
                        }
                        .padding(14).background(colors.card, in: RoundedRectangle(cornerRadius: 12))
                    }.padding(.horizontal, 24)
                }
            }
            .clipped()
            .accessibilityHidden(true)
    }
}
