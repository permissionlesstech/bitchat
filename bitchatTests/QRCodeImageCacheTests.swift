import Testing
@testable import bitchat

struct QRCodeImageCacheTests {
    @Test func imageForTheSamePayloadIsRenderablePastTheCacheCap() {
        #expect(QRCodeImageCache.image(for: "bitchat", size: 64) != nil)
        for index in 0..<20 {
            #expect(QRCodeImageCache.image(for: "payload-\(index)", size: 64) != nil)
        }
        #expect(QRCodeImageCache.image(for: "payload-19", size: 64) != nil)
    }
}
