import AppKit
import SwiftUI

extension Color {
    /// Accent used for anything that was bleeped.
    static let bleep = Color(red: 1.0, green: 0.42, blue: 0.34)
}

/// ToneDown's mark as a SwiftUI view, in full colour, for headers and onboarding.
/// The shape is `QuoteGlyph`, the same one the menu bar shows. Off looks the way it
/// does there: no bleep bar, and the quotation marks dimmed.
struct GlyphView: View {
    var active = true

    var body: some View {
        Canvas { context, size in
            context.withCGContext { cg in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: cg, flipped: false)
                QuoteGlyph.draw(in: CGRect(origin: .zero, size: size),
                                markColor: NSColor.labelColor.withAlphaComponent(active ? 1 : 0.5),
                                barColor: NSColor(Color.bleep),
                                bar: active)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        .aspectRatio(QuoteGlyph.size.width / QuoteGlyph.size.height, contentMode: .fit)
        .accessibilityHidden(true)
    }
}
