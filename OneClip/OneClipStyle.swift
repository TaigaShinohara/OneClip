import AppKit
import SwiftUI

extension ColorScheme {
    var yohaku: YohakuColors { self == .dark ? .dark : .light }
}

struct OneClipSecondary: ShapeStyle {
    func resolve(in environment: EnvironmentValues) -> Color {
        let colors = environment.colorScheme.yohaku
        return environment.colorSchemeContrast == .increased ? colors.ink : colors.textSecondary
    }
}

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
            .foregroundStyle(scheme.yohaku.ink)
            .frame(width: size, height: size)
            .overlay(alignment: .bottomTrailing) {
                if tone != .neutral {
                    Circle().fill(tone.color(for: scheme))
                        .frame(width: YohakuDimens.dot, height: YohakuDimens.dot)
                }
            }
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
                    Text(subtitle).font(.callout).foregroundStyle(OneClipSecondary())
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
        }
    }
}

private struct OneClipSurface: ViewModifier {
    let row: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast

    func body(content: Content) -> some View {
        let colors = scheme.yohaku
        let shape = RoundedRectangle(cornerRadius: row ? YohakuDimens.rowRadius : YohakuDimens.cardRadius,
                                     style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                shape.fill(colors.surface)
                    .shadow(color: .black.opacity(row ? 0 : colors.shadowAlpha),
                            radius: YohakuDimens.shadowBlur, y: YohakuDimens.shadowY)
            }
            .overlay {
                if contrast == .increased || scheme == .dark {
                    shape.strokeBorder(contrast == .increased ? colors.controlBorder : colors.hairline)
                        .allowsHitTesting(false)
                }
            }
    }
}

extension Text {
    func oneClipTitle() -> some View {
        self.font(.largeTitle.weight(.semibold))
            .accessibilityAddTraits(.isHeader)
    }
}

private struct OneClipGround: ViewModifier {
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        content.tint(scheme.yohaku.accent).background(scheme.yohaku.ground)
    }
}

struct OneClipPrimary: ButtonStyle {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        let colors = scheme.yohaku
        configuration.label
            .font(.body.weight(.semibold))
            .foregroundStyle(colors.onAccent)
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .frame(minHeight: 36)
            .background(colors.accent, in: Capsule())
            .contentShape(Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.76 : 1) : 0.42)
    }
}

extension View {
    func oneClipActions() -> some View {
        controlSize(.large).buttonBorderShape(.capsule)
    }

    func oneClipCard() -> some View {
        padding(YohakuDimens.cardPadding).modifier(OneClipSurface(row: false))
    }

    func oneClipRow() -> some View {
        padding(.horizontal, YohakuDimens.cardPadding)
            .padding(.vertical, YohakuDimens.rowPadY)
            .frame(minHeight: 50)
            .modifier(OneClipSurface(row: true))
    }

    func oneClipGround() -> some View {
        modifier(OneClipGround())
    }

    func oneClipWindow() -> some View {
        padding(.horizontal, YohakuDimens.screenX)
            .padding(.vertical, YohakuDimens.sectionGap)
            .oneClipGround()
    }
}
