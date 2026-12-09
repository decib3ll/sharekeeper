import AppKit

/// ShareKeeper's design-system tokens: the only places allowed to state raw spacing, corner,
/// font, and icon metrics. Screens consume these names so a scale change is a one-line edit.
///
/// Sizes resolve through system text styles, so they track the user's selected content-size
/// category at creation; Settings redraws on appearance changes, which covers text-size edits.
enum Design {
    /// Layout ladder. The named steps mirror the values the app already shipped with, mapped
    /// to their role, on an 8-pt grid (4/2 cover dense rows and hairline gaps).
    enum Spacing {
        static let hairline: CGFloat = 1
        static let tight: CGFloat = 2
        static let inset: CGFloat = 4
        static let snug: CGFloat = 6
        static let standard: CGFloat = 8
        static let row: CGFloat = 10
        static let wide: CGFloat = 12
        static let gutter: CGFloat = 14
        static let card: CGFloat = 16
        static let group: CGFloat = 18
        static let section: CGFloat = 20
        static let page: CGFloat = 24
    }

    /// Continuous corner curves.
    enum Radius {
        static let badge: CGFloat = 6
        static let control: CGFloat = 8
        static let card: CGFloat = 10
    }

    /// Text styles resolved through `NSFont.preferredFont(forTextStyle:)` so sizes follow the
    /// system content-size category.
    enum Typography {
        /// Point size of a text style, so weights can be applied without losing Dynamic Type.
        static func size(for style: NSFont.TextStyle) -> CGFloat {
            NSFont.preferredFont(forTextStyle: style).pointSize
        }

        /// System font at the current size of `style` with an explicit weight.
        static func font(for style: NSFont.TextStyle, weight: NSFont.Weight = .regular) -> NSFont {
            NSFont.systemFont(ofSize: size(for: style), weight: weight)
        }

        /// Section headers on cards (13 semibold by default).
        static let sectionHeader = font(for: .body, weight: .semibold)
        /// Pane titles and row names (15 semibold by default).
        static let title = font(for: .title3, weight: .semibold)
        /// Row names that lead a list/candidate (14 semibold by default; tracks body sizing).
        static let rowTitle = NSFont.systemFont(ofSize: size(for: .body) + 1, weight: .semibold)
        /// Primary body text.
        static let body = font(for: .body)
        /// Row labels with medium emphasis.
        static let emphasizedBody = font(for: .body, weight: .medium)
        /// Secondary/caption text inside rows (11 by default).
        static let secondary = font(for: .subheadline)
        /// Secondary text with emphasis (metric values).
        static let secondaryEmphasized = font(for: .subheadline, weight: .semibold)
        /// Fine print: timestamps, validation, status codes (10 by default).
        static let caption = font(for: .footnote)
        /// The pill label inside `ProtocolBadgeView`; fixed to keep badge geometry stable.
        static let badge = roundedFont(pointSize: 9, weight: .semibold)

        /// Rounded design used by protocol pills, falling back to the regular design.
        static func roundedFont(pointSize: CGFloat, weight: NSFont.Weight) -> NSFont {
            let base = NSFont.systemFont(ofSize: pointSize, weight: weight)
            guard let descriptor = base.fontDescriptor.withDesign(.rounded),
                  let rounded = NSFont(descriptor: descriptor, size: pointSize) else {
                return base
            }
            return rounded
        }
    }

    /// SF Symbol metrics: point size for `makeSymbolImage` and the square frame the image
    /// view is pinned to, so rows keep a stable baseline.
    enum Icon {
        static let badge: CGFloat = 10.5
        static let detail: CGFloat = 11.5
        static let caption: CGFloat = 12
        static let row: CGFloat = 13
        static let title: CGFloat = 15
        static let hero: CGFloat = 32
        static let frameSmall: CGFloat = 12
        static let frameInline: CGFloat = 13
        static let frameRow: CGFloat = 14
        static let frameField: CGFloat = 16
        static let frameHero: CGFloat = 32
    }

    /// Controls that still need a preferred width (fields aligned into a column) reference
    /// these instead of repeating literals; the constraints stay low-priority with a minimum.
    enum FieldWidth {
        static let text: CGFloat = 250
        static let minimumText: CGFloat = 210
        static let port: CGFloat = 64
        static let sheet: CGFloat = 490
        static let passphrase: CGFloat = 260
    }
}
