import SwiftUI
import UIKit

extension UIColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }

    static func dynamic(light: UInt32, dark: UInt32) -> UIColor {
        UIColor { $0.userInterfaceStyle == .dark ? UIColor(hex: dark) : UIColor(hex: light) }
    }
}

extension Color {
    init(light: UInt32, dark: UInt32) {
        self.init(uiColor: .dynamic(light: light, dark: dark))
    }
}

enum Theme {
    static let paper = Color(light: 0xF4F0E6, dark: 0x14161B)
    static let card = Color(light: 0xFFFFFF, dark: 0x1F232B)
    static let ink = Color(light: 0x1B2433, dark: 0xECE8DF)
    static let subtle = Color(light: 0x6C7380, dark: 0x9AA1AD)
    static let accent = Color(light: 0x2B4C7E, dark: 0x8FB3E8)
    static let gold = Color(light: 0xB8892B, dark: 0xE0B65A)
    static let hairline = Color(light: 0xD9D3C4, dark: 0x2B303A)

    /// Background shown around the pages inside the reader.
    static let readerBackground = UIColor.dynamic(light: 0xE7E1D2, dark: 0x1B1E24)
    static let nightBackground = UIColor(hex: 0xEDE8DB)

    static func serif(_ style: Font.TextStyle, weight: Font.Weight = .semibold) -> Font {
        .system(style, design: .serif, weight: weight)
    }
}

enum HighlightColor: String, CaseIterable, Identifiable {
    case yellow, green, blue, pink, orange

    var id: String { rawValue }

    var uiColor: UIColor {
        switch self {
        case .yellow: UIColor(hex: 0xFFE14D)
        case .green: UIColor(hex: 0x7BE07F)
        case .blue: UIColor(hex: 0x7CC4FF)
        case .pink: UIColor(hex: 0xFF8FC0)
        case .orange: UIColor(hex: 0xFFAD4D)
        }
    }

    var color: Color { Color(uiColor: uiColor) }

    /// Closest palette entry for an annotation colour that came from another app.
    static func nearest(to ui: UIColor) -> HighlightColor {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        func distance(_ other: UIColor) -> CGFloat {
            var r2: CGFloat = 0, g2: CGFloat = 0, b2: CGFloat = 0, a2: CGFloat = 0
            other.getRed(&r2, green: &g2, blue: &b2, alpha: &a2)
            return (r - r2) * (r - r2) + (g - g2) * (g - g2) + (b - b2) * (b - b2)
        }
        return allCases.min { distance($0.uiColor) < distance($1.uiColor) } ?? .yellow
    }
}
