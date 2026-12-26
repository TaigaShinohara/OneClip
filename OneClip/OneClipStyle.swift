import AppKit
import SwiftUI

/// Small presentation primitives shared by the product's windows. No interaction or capture state.
enum OneClipTone {
    case single, collection, neutral, warning

    func color(for scheme: ColorScheme) -> Color {
        switch self {
        case .single:
            return scheme == .dark
                ? Color(red: 0.62, green: 0.68, blue: 1)
                : Color(red: 0.32, green: 0.39, blue: 0.76)
        case .collection:
            return scheme == .dark
                ? Color(red: 0.46, green: 0.80, blue: 0.74)
                : Color(red: 0.13, green: 0.46, blue: 0.42)
        case .neutral:
            return .secondary
        case .warning:
            return scheme == .dark
                ? Color(red: 1, green: 0.73, blue: 0.40)
                : Color(red: 0.63, green: 0.36, blue: 0.08)
        }
    }
}

struct OneClipBadge: View {
    let systemName: String
    let tone: OneClipTone
    var size: CGFloat = 28
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Image(systemName: systemName)
            .font(.system(size: size * 0.72, weight: .medium))
            .foregroundStyle(tone.color(for: scheme))
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

struct OneClipHeading: View {
    let title: String
    var subtitle: String? = nil
    let systemName: String
    let tone: OneClipTone

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            OneClipBadge(systemName: systemName, tone: tone)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).oneClipTitle()
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(subtitle).font(.callout).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct OneClipCard: ViewModifier {
    let padding: CGFloat
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        content.padding(padding).frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(scheme == .dark ? Color.white.opacity(0.045) : Color(nsColor: .controlBackgroundColor))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(Color.primary.opacity(contrast == .increased ? 0.45 : 0.06))
                    .allowsHitTesting(false)
            }
    }
}

extension Text {
    func oneClipTitle() -> some View {
        self.font(.system(size: 20, weight: .semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

private struct OneClipActions: ViewModifier {
    let tone: OneClipTone
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content
            .controlSize(.large)
            .buttonBorderShape(.roundedRectangle(radius: 8))
            .tint(tone.color(for: scheme))
    }
}

extension View {
    func oneClipActions(_ tone: OneClipTone = .single) -> some View {
        modifier(OneClipActions(tone: tone))
    }

    func oneClipCard(padding: CGFloat = 16) -> some View {
        modifier(OneClipCard(padding: padding))
    }

    func oneClipWindow(padding: CGFloat = 24) -> some View {
        self.padding(padding).background(Color(nsColor: .windowBackgroundColor))
    }
}
