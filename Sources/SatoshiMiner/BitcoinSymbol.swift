import AppKit
import SwiftUI

/// The Bitcoin sign in its own orange (#F7931A). Drawn as a coloured image,
/// because the menu bar turns ordinary symbols monochrome.
enum BitcoinSymbol {
    static let orange = NSColor(srgbRed: 0xF7 / 255, green: 0x93 / 255, blue: 0x1A / 255, alpha: 1)

    /// Filled while mining, outlined while waiting.
    static func image(isMining: Bool, size: CGFloat) -> NSImage {
        let name = isMining ? "bitcoinsign.circle.fill" : "bitcoinsign.circle"
        let colors: [NSColor] = isMining ? [.white, orange] : [orange]
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: .medium)
            .applying(.init(paletteColors: colors))
        let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration) ?? NSImage()
        image.isTemplate = false
        return image
    }
}
