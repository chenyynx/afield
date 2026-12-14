import CoreText
import Foundation
import QuartzCore
import UIKit

@MainActor
enum AppFontRegistry {
    private static var registered = false

    /// The official Code page's faces, extracted from the official IPA's
    /// `ClaudeFonts_ClaudeFonts.bundle`. A missing optional face is not fatal:
    /// `MarkdownFontFactory` falls back to the system face, so a partial
    /// bundle still runs.
    private static let optionalFonts = [
        "AnthropicSansMobileVariable-TextRegular",
        "AnthropicSansMobileVariable-TextRegularItalic",
        "AnthropicSerifMobileVariable-TextRegular",
        "AnthropicSerifMobileVariable-TextRegularItalic",
        "JetBrainsMono-Regular",
    ]

    /// Registers the bundled fonts with Core Text for the current process.
    static func registerBundledFonts() {
        guard !registered else { return }
        for name in optionalFonts {
            guard let fontURL = Bundle.main.url(
                forResource: name,
                withExtension: "ttf"
            ) else { continue }
            register(fontURL)
        }
        registered = true
        warmBundledFontsIfEnabled()
    }

    /// Core Text parses a bundled variable face on its first line: b2199's
    /// `app.hang` (2026-12-08 06:27:05, 2783 ms) is one SwiftUI `Text` size
    /// pass stuck in `CTLineCreateWithAttributedString` →
    /// `libFontParser`/`FPFontCopyCharacterSet`, i.e. the first use of the
    /// Sans face on the main thread. Parse the faces once here on a utility
    /// queue so the first transcript row or notice card never pays it while
    /// the reader is looking at the screen.
    ///
    /// The work is the same parse Core Text would do later; moving it off the
    /// main thread only removes the stall, it does not repeat work (the font
    /// memo and Core Text's process font cache keep the result).
    /// `AppFontWarmup.enabled = NO` restores the old first-use behaviour.
    static var warmupEnabled: Bool {
        UserDefaults.standard.object(forKey: "AppFontWarmup.enabled") as? Bool ?? true
    }

    private static func warmBundledFontsIfEnabled() {
        guard warmupEnabled else { return }
        let names = optionalFonts
        // The sizes the Code page, the step rows and the notice cards draw at
        // the reader's current Dynamic Type step. A variable face parses per
        // face, but line creation also seeds the size instances Core Text
        // keeps, so warm the resolved set rather than fixed points.
        let traits = UITraitCollection(
            preferredContentSizeCategory: UIApplication.shared.preferredContentSizeCategory)
        let bodyMetrics = UIFontMetrics(forTextStyle: .body)
        let title3 = UIFontMetrics(forTextStyle: .title3)
        let headline = UIFontMetrics(forTextStyle: .headline)
        let footnote = UIFontMetrics(forTextStyle: .footnote)
        var points: [CGFloat] = [13, 15, 17, 20, 24]
        points.append(bodyMetrics.scaledValue(
            for: CodePageTheme.markdownBodySize, compatibleWith: traits))
        points.append(title3.scaledValue(
            for: CodePageTheme.markdownHeadings[0], compatibleWith: traits))
        points.append(headline.scaledValue(
            for: CodePageTheme.markdownHeadings[1], compatibleWith: traits))
        points.append(bodyMetrics.scaledValue(
            for: CodePageTheme.markdownHeadings[2], compatibleWith: traits))
        points.append(footnote.scaledValue(
            for: CodePageTheme.markdownInlineCodeSize, compatibleWith: traits))
        points.append(footnote.scaledValue(
            for: CodePageTheme.markdownCodeBlockSize, compatibleWith: traits))
        points.append(bodyMetrics.scaledValue(
            for: CodePageTheme.toolRowFontSize, compatibleWith: traits))
        points.append(UIFontMetrics(forTextStyle: .caption1)
            .scaledValue(for: 13, compatibleWith: traits))
        let sizes = Array(Set(points)).sorted()
        DispatchQueue.global(qos: .utility).async {
            let startedAt = CACurrentMediaTime()
            let sample = "Afield 你好。"
            var created = 0
            for name in names {
                for size in sizes {
                    let font = warmFont(name: name, size: size, weight: 400)
                    let attributed = NSAttributedString(
                        string: sample, attributes: [.font: font])
                    let line = CTLineCreateWithAttributedString(
                        attributed as CFAttributedString)
                    _ = CTLineGetTypographicBounds(line, nil, nil, nil)
                    created += 1
                }
            }
            ClientDiagnosticsLog.shared.record(
                kind: "font.warm",
                detail: ["ms": String(format: "%.1f",
                                      (CACurrentMediaTime() - startedAt) * 1000),
                         "faces": String(created)],
                dedupe: false)
        }
    }

    /// The same face + `wght` instance `MarkdownFontFactory` builds, without
    /// that main-actor factory: this runs on the warm-up queue.
    private nonisolated static func warmFont(name: String, size: CGFloat,
                                             weight: CGFloat) -> UIFont {
        guard let base = UIFont(name: name, size: size) else {
            return UIFont.systemFont(ofSize: size)
        }
        let axis = NSNumber(value: 0x77676874) // 'wght'
        let variation: [NSNumber: NSNumber] = [axis: NSNumber(value: weight)]
        let attributes: [UIFontDescriptor.AttributeName: Any] = [
            UIFontDescriptor.AttributeName(
                rawValue: kCTFontVariationAttribute as String): variation,
        ]
        return UIFont(descriptor: base.fontDescriptor.addingAttributes(attributes),
                      size: size)
    }

    private static func register(_ fontURL: URL) {
        // Optional faces only: a failed registration (including an
        // already-registered face) leaves the system fallback in place.
        _ = CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
    }
}
