import SwiftUI
import Testing
@testable import bitchat

@Suite("Font+Bitchat Dynamic Type Mapping")
struct FontBitchatTests {
    @Test("Maps every size threshold to the expected Dynamic Type text style")
    func preferredTextStyleMappingCoversAllBuckets() {
        #expect(Font.bitchatSystem(size: 10) == Font.system(.caption2, design: .default))
        #expect(Font.bitchatSystem(size: 12) == Font.system(.caption, design: .default))
        #expect(Font.bitchatSystem(size: 13.5) == Font.system(.footnote, design: .default))
        #expect(Font.bitchatSystem(size: 15) == Font.system(.subheadline, design: .default))
        #expect(Font.bitchatSystem(size: 16) == Font.system(.callout, design: .default))
        #expect(Font.bitchatSystem(size: 18) == Font.system(.body, design: .default))
        #expect(Font.bitchatSystem(size: 20) == Font.system(.title3, design: .default))
        #expect(Font.bitchatSystem(size: 26) == Font.system(.title2, design: .default))
        #expect(Font.bitchatSystem(size: 32) == Font.system(.title, design: .default))
        #expect(Font.bitchatSystem(size: 40) == Font.system(.largeTitle, design: .default))
    }

    @Test("Preserves requested weight and font design")
    func weightAndDesignArePreserved() {
        let monospacedBold = Font.bitchatSystem(size: 13, weight: .bold, design: .monospaced)
        #expect(monospacedBold == Font.system(.footnote, design: .monospaced).weight(.bold))

        let roundedSemibold = Font.bitchatSystem(size: 18, weight: .semibold, design: .rounded)
        #expect(roundedSemibold == Font.system(.body, design: .rounded).weight(.semibold))

        let regularDefault = Font.bitchatSystem(size: 18, weight: .regular, design: .default)
        #expect(regularDefault == Font.system(.body, design: .default))
    }
}
