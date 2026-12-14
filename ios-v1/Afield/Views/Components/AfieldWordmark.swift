import SwiftUI

/// The product wordmark, "Afield".
///
/// A vector asset (`afield-WordmarkAfield`, 67 × 18 pt) outlined from Anthropic
/// Serif Text Medium (opsz 18) at the same scale as the official Claude iOS
/// sidebar wordmark, so its x-height, cap height and 18 pt frame match the
/// official asset. The font is not shipped for this; only the outlines are.
/// The 'e' is the official wordmark's own slanted-crossbar e, lifted
/// unscaled from the official asset at the same baseline (17.4375).
///
/// Template-rendered: it takes the caller's foreground style, like the text
/// wordmark it replaces. `height` is the frame height; the width follows the
/// asset's aspect ratio.
struct AfieldWordmark: View {
    /// Official sidebar wordmark frame height.
    static let sidebarHeight: CGFloat = 18

    var height: CGFloat = AfieldWordmark.sidebarHeight

    var body: some View {
        Image("afield-WordmarkAfield")
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .frame(height: height)
            .accessibilityLabel(Text(verbatim: "Afield"))
    }
}
