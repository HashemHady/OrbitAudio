import SwiftUI

enum ConsoleColor {
    static let work = Color(white:0.085)
    static let side = Color(white:0.125)
    static let strip = Color(white:0.055)
    static let raised = Color(white:0.205)
    static let active = Color(white:0.96)
    static let mint = Color(.sRGB, red:121.0/255, green:215.0/255, blue:187.0/255)
    static let comparison = Color(white:0.72)
}

enum EQTheme {
    static let primaryTrace = ConsoleColor.active
    static let secondaryTrace = ConsoleColor.comparison
    static let text = Color.primary
    static let dim = Color.secondary
    static let outer = Color.primary.opacity(0.06)
    static let well = Color.primary.opacity(0.04)
    static let line = Color.primary.opacity(0.12)
}
