import SwiftUI

enum MuseTheme: String, CaseIterable {
    case sakura, ocean, matcha, sunset, midnight, vinyl

    static let key = "museTheme"

    var name: String { L10n.text("theme." + rawValue) }

    var scheme: ColorScheme {
        switch self {
        case .midnight, .vinyl: .dark
        default: .light
        }
    }

    var accent: Color {
        switch self {
        case .sakura: Color(red: 0.85, green: 0.19, blue: 0.28)
        case .ocean: Color(red: 0.26, green: 0.46, blue: 0.55)
        case .matcha: Color(red: 0.35, green: 0.46, blue: 0.29)
        case .sunset: Color(red: 0.80, green: 0.27, blue: 0.10)
        case .midnight: Color(red: 0.69, green: 0.71, blue: 1)
        case .vinyl: Color(red: 0.95, green: 0.79, blue: 0.52)
        }
    }

    var record: Color {
        switch self {
        case .sakura: Color(red: 0.91, green: 0.32, blue: 0.37)
        case .midnight: Color(red: 0.24, green: 0.22, blue: 0.52)
        case .vinyl: Color(red: 0.16, green: 0.15, blue: 0.14)
        default: accent
        }
    }

    var onAccent: Color { scheme == .dark ? .black : .white }
    var surface: Color { scheme == .dark ? .white.opacity(0.08) : .white.opacity(0.48) }
    var border: Color { .white.opacity(scheme == .dark ? 0.14 : 0.6) }
    var shadow: Color { .black.opacity(scheme == .dark ? 0.32 : 0.12) }
    var veil: Color { scheme == .dark ? .black.opacity(0.12) : .white.opacity(0.23) }

    var mesh: [Color] {
        switch self {
        case .sakura:
            return [
                Color(red: 1, green: 0.92, blue: 0.91), Color(red: 0.98, green: 0.84, blue: 0.86), .pink.opacity(0.38),
                .indigo.opacity(0.20), .purple.opacity(0.16), Color(red: 1, green: 0.84, blue: 0.84),
                .blue.opacity(0.22), Color(red: 0.96, green: 0.89, blue: 0.93), Color(red: 1, green: 0.93, blue: 0.92)
            ]
        case .ocean:
            return colors([0xdce9ed, 0xcddfe8, 0xb9d7df,
                           0xc4d7e6, 0xe1ecec, 0xc5dfd9,
                           0xc4dedb, 0xd4e3e8, 0xdce9eb])
        case .matcha:
            return colors([0xe7e8da, 0xdce4ce, 0xcadbc3,
                           0xd2dfcd, 0xe6eadb, 0xe7e0c9,
                           0xc6d9ce, 0xdae3d1, 0xe8e6d5])
        case .sunset:
            return colors([0xffeed1, 0xffd9a6, 0xffad93,
                           0xf8c8bf, 0xffe2cf, 0xffc5a9,
                           0xd9c6ef, 0xf7d4df, 0xffedc9])
        case .midnight:
            return colors([0x10172e, 0x202653, 0x40336b,
                           0x20244c, 0x151933, 0x292449,
                           0x183654, 0x141b36, 0x0c1123])
        case .vinyl:
            return colors([0x201e1b, 0x302a22, 0x4c3924,
                           0x232325, 0x19191b, 0x312920,
                           0x343337, 0x1b1b1c, 0x111113])
        }
    }

    private func colors(_ values: [Int]) -> [Color] {
        values.map {
            Color(red: Double($0 >> 16) / 255, green: Double(($0 >> 8) & 255) / 255, blue: Double($0 & 255) / 255)
        }
    }
}

extension EnvironmentValues {
    @Entry var museTheme = MuseTheme.sakura
}

struct MuseAppearance: ViewModifier {
    @AppStorage(MuseTheme.key) private var theme = MuseTheme.sakura

    func body(content: Content) -> some View {
        content.environment(\.museTheme, theme)
            .preferredColorScheme(theme.scheme)
            .accentColor(theme.accent)
            .tint(theme.accent)
    }
}

struct MuseBackdrop: View {
    @Environment(\.museTheme) private var theme

    var body: some View {
        MeshGradient(width: 3, height: 3, points: [
            [0, 0], [0.5, 0], [1, 0],
            [0, 0.5], [0.42, 0.52], [1, 0.5],
            [0, 1], [0.5, 1], [1, 1]
        ], colors: theme.mesh)
        .background(theme.scheme == .dark ? Color.black : Color.white)
        .ignoresSafeArea()
    }
}

struct MuseThemePicker: View {
    @AppStorage(MuseTheme.key) private var selection = MuseTheme.sakura

    var body: some View {
        let selected = selection
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: 3), spacing: 14) {
            ForEach(MuseTheme.allCases, id: \.self) { theme in
                Button { selection = theme } label: {
                    VStack(spacing: 6) {
                        ZStack(alignment: .bottomLeading) {
                            MuseBackdrop()
                                .environment(\.museTheme, theme)
                                .environment(\.colorScheme, theme.scheme)
                            Circle().fill(theme.record.gradient).frame(width: 76, height: 76)
                                .overlay { Circle().fill(theme.accent).frame(width: 28, height: 28) }
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                                .offset(x: 13, y: -15)
                            Image(systemName: "waveform").font(.title3.bold())
                                .foregroundStyle(theme.accent).padding(10)
                        }
                        .frame(height: 78)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay {
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(selected == theme ? Color.accentColor : Color.primary.opacity(0.15),
                                              lineWidth: selected == theme ? 3 : 1)
                        }
                        HStack(spacing: 4) {
                            if selected == theme {
                                Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                            }
                            Text(theme.name).font(.headline)
                        }
                    }.contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(theme.name)
                .accessibilityAddTraits(selected == theme ? .isSelected : [])
            }
        }
    }
}
