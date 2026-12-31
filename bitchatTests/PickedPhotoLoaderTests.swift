//
// PickedPhotoLoaderTests.swift
// bitchatTests
//
// A picked photo can load late, fail, or be cancelled. Each case must end in
// a visible state, and only the photo of the last pick may reach the caller.
//

#if os(iOS)

import Foundation
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import bitchat

@MainActor
struct PickedPhotoLoaderTests {
    /// A provider whose photo arrives only when the test calls `finish`.
    private final class SlowPhoto: @unchecked Sendable {
        private let lock = NSLock()
        private var handler: (@Sendable (Data?, (any Error)?) -> Void)?
        let progress = Progress(totalUnitCount: 1)
        let provider = NSItemProvider()

        init() {
            provider.registerDataRepresentation(
                forTypeIdentifier: UTType.png.identifier,
                visibility: .all
            ) { [weak self] handler in
                guard let self else { return nil }
                self.lock.withLock { self.handler = handler }
                return self.progress
            }
        }

        var isRequested: Bool {
            lock.withLock { handler != nil }
        }

        func finish(_ data: Data?, error: (any Error)? = nil) {
            lock.withLock { handler }?(data, error)
        }
    }

    private func png(width: CGFloat) throws -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let image = UIGraphicsImageRenderer(size: CGSize(width: width, height: 1), format: format).image { context in
            context.fill(CGRect(x: 0, y: 0, width: width, height: 1))
        }
        return try #require(image.pngData())
    }

    private func waitUntil(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<500 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    /// Time for a wrong late result to arrive.
    private func settle() async {
        try? await Task.sleep(for: .milliseconds(200))
    }

    @Test("The picker shows that a slow photo loads, then hands it over once")
    func slowPhotoIsHandedOver() async throws {
        let loader = PickedPhotoLoader()
        let photo = SlowPhoto()
        var widths: [CGFloat] = []

        #expect(loader.phase == .picking)
        loader.load(from: photo.provider, panicToken: { 0 }, onLoaded: { widths.append($0.size.width) })
        #expect(loader.phase == .loading)
        #expect(await waitUntil { photo.isRequested })
        #expect(widths.isEmpty)

        photo.finish(try png(width: 3))

        #expect(await waitUntil { !widths.isEmpty })
        #expect(widths == [3])
        // The picker must not come back while its sheet closes.
        #expect(loader.phase == .loading)
    }

    @Test("A photo that cannot be loaded ends in a visible failure")
    func failedPhotoIsShown() async throws {
        let failing = SlowPhoto()
        let notAnImage = SlowPhoto()
        let text = NSItemProvider(object: "text" as NSString)

        for provider in [failing.provider, notAnImage.provider, text] {
            let loader = PickedPhotoLoader()
            var didLoad = false
            loader.load(from: provider, panicToken: { 0 }, onLoaded: { _ in didLoad = true })
            if provider === failing.provider {
                #expect(await waitUntil { failing.isRequested })
                failing.finish(nil, error: CocoaError(.fileReadNoSuchFile))
            } else if provider === notAnImage.provider {
                #expect(await waitUntil { notAnImage.isRequested })
                notAnImage.finish(Data("not an image".utf8))
            }

            #expect(await waitUntil { loader.phase == .failed })
            #expect(!didLoad)
        }
    }

    @Test("A cancelled photo stops loading and never arrives")
    func cancelledPhotoNeverArrives() async throws {
        let loader = PickedPhotoLoader()
        let photo = SlowPhoto()
        var didLoad = false
        loader.load(from: photo.provider, panicToken: { 0 }, onLoaded: { _ in didLoad = true })
        #expect(await waitUntil { photo.isRequested })

        loader.cancel()
        #expect(await waitUntil { photo.progress.isCancelled })

        photo.finish(try png(width: 3))
        await settle()
        #expect(!didLoad)
        // The picker must not come back while its sheet closes.
        #expect(loader.phase == .loading)
    }

    @Test("The last pick wins over an older one that loads late")
    func lastPickWins() async throws {
        let loader = PickedPhotoLoader()
        let first = SlowPhoto()
        let second = SlowPhoto()
        var widths: [CGFloat] = []

        loader.load(from: first.provider, panicToken: { 0 }, onLoaded: { widths.append($0.size.width) })
        #expect(await waitUntil { first.isRequested })
        loader.load(from: second.provider, panicToken: { 0 }, onLoaded: { widths.append($0.size.width) })
        #expect(await waitUntil { second.isRequested })

        first.finish(try png(width: 3))
        await settle()
        #expect(widths.isEmpty)
        #expect(loader.phase == .loading)

        second.finish(try png(width: 5))
        #expect(await waitUntil { !widths.isEmpty })
        #expect(widths == [5])
    }

    @Test("After a failure, the user can pick again")
    func pickAgainAfterFailure() async throws {
        let loader = PickedPhotoLoader()
        let failing = SlowPhoto()
        loader.load(from: failing.provider, panicToken: { 0 }, onLoaded: { _ in })
        #expect(await waitUntil { failing.isRequested })
        failing.finish(nil, error: CocoaError(.fileReadNoSuchFile))
        #expect(await waitUntil { loader.phase == .failed })

        loader.pickAgain()
        #expect(loader.phase == .picking)

        let photo = SlowPhoto()
        var widths: [CGFloat] = []
        loader.load(from: photo.provider, panicToken: { 0 }, onLoaded: { widths.append($0.size.width) })
        #expect(await waitUntil { photo.isRequested })
        photo.finish(try png(width: 3))
        #expect(await waitUntil { widths == [3] })
    }

    @Test("A photo that was picked before a panic wipe does not go out after it")
    func panicWipeDropsTheLoad() async throws {
        @MainActor final class Chrome {
            var token: UInt = 1
        }
        let chrome = Chrome()
        let loader = PickedPhotoLoader()
        let photo = SlowPhoto()
        var didLoad = false
        loader.load(from: photo.provider, panicToken: { chrome.token }, onLoaded: { _ in didLoad = true })
        #expect(await waitUntil { photo.isRequested })

        chrome.token = 2
        photo.finish(try png(width: 3))
        await settle()

        #expect(!didLoad)
    }
}

#endif
