import Foundation
import Testing
@testable import bitchat

struct PlaceFeedSearchMatchTests {
    @Test func asciiSearchIsCaseInsensitive() {
        #expect(PlaceFeedOrganizer.containsIgnoringCase("Meet at Valencia", "valencia"))
        #expect(PlaceFeedOrganizer.containsIgnoringCase("CAROL", "carol"))
        #expect(!PlaceFeedOrganizer.containsIgnoringCase("Meet at Valencia", "madrid"))
    }

    @Test func nonASCIISearchKeepsLocalizedMatching() {
        #expect(PlaceFeedOrganizer.containsIgnoringCase("Café Central", "café"))
        #expect(PlaceFeedOrganizer.containsIgnoringCase("CAFÉ", "café"))
    }
}
