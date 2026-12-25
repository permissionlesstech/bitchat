import BitFoundation
import Testing
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif
@testable import bitchat

private func makeTemporaryFileURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(name)
}

private func makeTemporaryDirectoryURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true)
}

private func writeSourcePNG(size: CGSize, to directory: URL) throws -> URL {
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let url = directory.appendingPathComponent("src_\(UUID().uuidString).png")
    let width = Int(size.width)
    let height = Int(size.height)
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let context = try #require(CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(red: 0.0, green: 0.5, blue: 0.6, alpha: 1.0))
    context.fill(CGRect(origin: .zero, size: size))
    let cgImage = try #require(context.makeImage())
    let destination = try #require(CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, cgImage, nil)
    #expect(CGImageDestinationFinalize(destination))
    return url
}

@Suite(.serialized)
struct ImageUtilsTests {
    @Test
    func processImage_rejectsOversizedSourceFile() throws {
        let url = makeTemporaryFileURL("image-too-large.bin")
        try Data(repeating: 0xFF, count: 10 * 1024 * 1024 + 1).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ImageUtilsError.self) {
            try ImageUtils.processImage(at: url)
        }
    }

    @Test
    func processImage_rejectsInvalidImageData() throws {
        let url = makeTemporaryFileURL("image-invalid.bin")
        try Data("not-an-image".utf8).write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }

        #expect(throws: ImageUtilsError.self) {
            try ImageUtils.processImage(at: url)
        }
    }

    @Test
    func processImage_writesCompressedJpeg() throws {
        let sourceDir = makeTemporaryDirectoryURL("image-src-\(UUID().uuidString)")
        let outputDirectory = makeTemporaryDirectoryURL("image-output-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: outputDirectory)
        }

        let sourceURL = try writeSourcePNG(size: CGSize(width: 1024, height: 768), to: sourceDir)
        let outputURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 256, outputDirectory: outputDirectory)

        let data = try Data(contentsOf: outputURL)

        #expect(outputURL.deletingLastPathComponent() == outputDirectory)
        #expect(outputURL.pathExtension.lowercased() == "jpg")
        #expect(data.starts(with: Data([0xFF, 0xD8])))
        #expect(data.count > 0)
    }

    @Test
    func processImage_usesUniqueOutputURLs() throws {
        let sourceDir = makeTemporaryDirectoryURL("image-src-\(UUID().uuidString)")
        let outputDirectory = makeTemporaryDirectoryURL("image-output-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: outputDirectory)
        }

        let sourceURL = try writeSourcePNG(size: CGSize(width: 64, height: 64), to: sourceDir)
        let firstURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 64, outputDirectory: outputDirectory)
        let secondURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 64, outputDirectory: outputDirectory)

        #expect(firstURL != secondURL)
        #expect(FileManager.default.fileExists(atPath: firstURL.path))
        #expect(FileManager.default.fileExists(atPath: secondURL.path))
    }

    @Test
    func processImageAtURL_downsamplesAndWritesJpeg() throws {
        let sourceDir = makeTemporaryDirectoryURL("image-src-\(UUID().uuidString)")
        let outputDir = makeTemporaryDirectoryURL("image-dst-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: outputDir)
        }

        let sourceURL = try writeSourcePNG(size: CGSize(width: 800, height: 600), to: sourceDir)
        let downsampledURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 200, outputDirectory: outputDir)

        let data = try Data(contentsOf: downsampledURL)
        #expect(data.starts(with: Data([0xFF, 0xD8])))
        let loaded = try #require(ImageDownsampler.loadDownsampledImage(from: downsampledURL, maxPixelSize: 1024))
        #expect(max(loaded.size.width, loaded.size.height) <= 200.5)
    }

    @Test
    func imageDownsampler_cachesAndClearsOnPanicReset() async throws {
        let sourceDir = makeTemporaryDirectoryURL("image-src-\(UUID().uuidString)")
        let dir = makeTemporaryDirectoryURL("image-cache-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: dir)
        }

        let cache = ImageDownsampler.DownsampledCache()
        let sourceURL = try writeSourcePNG(size: CGSize(width: 128, height: 128), to: sourceDir)
        let fileURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 128, outputDirectory: dir)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        let decoded = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        let cached = try #require(cache.cachedImage(for: fileURL, maxPixelSize: 64))
        #expect(decoded === cached)

        cache.reset()
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)

        // The reset empties the process-wide cache, so keep other suites out.
        try await SharedStateTestGate.shared.withExclusiveAccess {
            _ = try #require(ImageDownsampler.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
            ImageDownsampler.resetForPanic()
            #expect(ImageDownsampler.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        }
    }

    @Test
    func imageDownsampler_purgeRemovesAllSizesForURLWhilePreservingOtherURLs() throws {
        let dir = makeTemporaryDirectoryURL("image-purge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ImageDownsampler.DownsampledCache()
        let firstURL = try writeSourcePNG(size: CGSize(width: 256, height: 256), to: dir)
        let secondURL = try writeSourcePNG(size: CGSize(width: 256, height: 256), to: dir)

        let firstSmall = try #require(cache.loadDownsampledImage(from: firstURL, maxPixelSize: 64))
        let firstLarge = try #require(cache.loadDownsampledImage(from: firstURL, maxPixelSize: 256))
        let secondSmall = try #require(cache.loadDownsampledImage(from: secondURL, maxPixelSize: 64))

        #expect(cache.cachedImage(for: firstURL, maxPixelSize: 64) === firstSmall)
        #expect(cache.cachedImage(for: firstURL, maxPixelSize: 256) === firstLarge)
        #expect(cache.cachedImage(for: secondURL, maxPixelSize: 64) === secondSmall)

        let nonStandardFirstURL = dir
            .appendingPathComponent("nested", isDirectory: true)
            .appendingPathComponent("..")
            .appendingPathComponent(firstURL.lastPathComponent)
        cache.purge(url: nonStandardFirstURL)

        #expect(cache.cachedImage(for: firstURL, maxPixelSize: 64) == nil)
        #expect(cache.cachedImage(for: firstURL, maxPixelSize: 256) == nil)
        #expect(cache.cachedImage(for: secondURL, maxPixelSize: 64) === secondSmall)

        _ = try #require(ImageDownsampler.loadDownsampledImage(from: firstURL, maxPixelSize: 64))
        ImageDownsampler.purge(url: nonStandardFirstURL)
        #expect(ImageDownsampler.cachedImage(for: firstURL, maxPixelSize: 64) == nil)
    }

    @Test
    func imageDownsampler_modifyingFileInvalidatesStaleCacheAndDecodesUpdatedContent() throws {
        let dir = makeTemporaryDirectoryURL("image-modify-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cache = ImageDownsampler.DownsampledCache()
        let fileURL = dir.appendingPathComponent("mutable.png")
        let initialData = TestImageFixtures.makePNG(width: 120, height: 60)
        try initialData.write(to: fileURL, options: .atomic)
        let initialDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: initialDate], ofItemAtPath: fileURL.path)

        let firstLarge = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 256))
        let firstSmall = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        #expect(firstLarge.size.width > firstLarge.size.height)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) === firstLarge)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) === firstSmall)

        // Same byte length but newer modification date must also invalidate.
        let sameSizeDate = Date(timeIntervalSince1970: 1_700_000_010)
        try FileManager.default.setAttributes([.modificationDate: sameSizeDate], ofItemAtPath: fileURL.path)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) == nil)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)

        // Re-warm then overwrite with different dimensions.
        _ = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 256))
        _ = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        let updatedData = TestImageFixtures.makePNG(width: 60, height: 120)
        try updatedData.write(to: fileURL, options: .atomic)
        let updatedDate = Date(timeIntervalSince1970: 1_700_000_020)
        try FileManager.default.setAttributes([.modificationDate: updatedDate], ofItemAtPath: fileURL.path)

        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) == nil)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)

        let reloaded = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 256))
        #expect(reloaded.size.height > reloaded.size.width)
        #expect(reloaded !== firstLarge)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) === reloaded)
    }

    @Test
    func imageDownsampler_deletingFileInvalidatesCachedAndLoadedImage() throws {
        let dir = makeTemporaryDirectoryURL("image-delete-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ImageDownsampler.DownsampledCache()
        let fileURL = try writeSourcePNG(size: CGSize(width: 128, height: 128), to: dir)
        let small = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        let large = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 256))
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) === small)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) === large)

        try FileManager.default.removeItem(at: fileURL)

        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 256) == nil)
        #expect(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64) == nil)
    }

    @Test
    func imageDownsampler_purgeCanonicalizesSymlinksAndBlocksInFlightStore() throws {
        let dir = makeTemporaryDirectoryURL("image-purge-race-\(UUID().uuidString)")
        let aliasDir = makeTemporaryDirectoryURL("image-purge-alias-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: aliasDir)
        }
        try FileManager.default.createDirectory(at: aliasDir, withIntermediateDirectories: true)

        let cache = ImageDownsampler.DownsampledCache()
        let fileURL = try writeSourcePNG(size: CGSize(width: 128, height: 128), to: dir)
        let symlinkURL = aliasDir.appendingPathComponent(fileURL.lastPathComponent)
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: fileURL)

        let decoded = cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64) {
            cache.purge(url: symlinkURL)
        }
        #expect(decoded != nil)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        #expect(cache.cachedImage(for: symlinkURL, maxPixelSize: 64) == nil)
    }

    @Test
    func imageDownsampler_purgeViaSymlinkedParentAfterUnlinkEvictsAndBlocksInFlightStore() throws {
        let baseDir = makeTemporaryDirectoryURL("image-purge-parent-symlink-\(UUID().uuidString)")
        let realDir = baseDir.appendingPathComponent("real", isDirectory: true)
        let symlinkDir = baseDir.appendingPathComponent("alias", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

        let cache = ImageDownsampler.DownsampledCache()
        let imageBytes = TestImageFixtures.makePNG(width: 128, height: 128)
        let pinnedDate = Date(timeIntervalSince1970: 1_700_000_123)
        let fileURL = realDir.appendingPathComponent("target.png")
        let aliasURL = symlinkDir.appendingPathComponent("target.png")

        try imageBytes.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: fileURL.path)

        let warmed = try #require(cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) === warmed)
        #expect(cache._test_trackedKeyCount == 1)

        // Unlink first, then purge via the symlinked parent path.
        try FileManager.default.removeItem(at: fileURL)
        cache.purge(url: aliasURL)
        #expect(cache._test_trackedKeyCount == 0)

        // Re-create with identical size+mtime inside onDecodedBeforeStore after unlinking
        // and purging via aliasURL so only the bumped per-path generation blocks store().
        try imageBytes.write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: fileURL.path)

        let decoded = cache.loadDownsampledImage(from: fileURL, maxPixelSize: 64) {
            try? FileManager.default.removeItem(at: fileURL)
            cache.purge(url: aliasURL)
            try? imageBytes.write(to: fileURL, options: .atomic)
            try? FileManager.default.setAttributes([.modificationDate: pinnedDate], ofItemAtPath: fileURL.path)
        }
        #expect(decoded != nil)
        #expect(cache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        #expect(cache._test_trackedKeyCount == 0)

        _ = try #require(ImageDownsampler.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        try FileManager.default.removeItem(at: fileURL)
        ImageDownsampler.purge(url: aliasURL)
        #expect(ImageDownsampler.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
    }

    @Test
    func imageDownsampler_purgingOverCapUnrelatedPathsDoesNotBumpWipeGeneration() throws {
        let dir = makeTemporaryDirectoryURL("image-purge-cap-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ImageDownsampler.DownsampledCache()
        let targetURL = try writeSourcePNG(size: CGSize(width: 128, height: 128), to: dir)

        let decoded = cache.loadDownsampledImage(from: targetURL, maxPixelSize: 64) {
            for i in 0..<1_050 {
                cache.purge(url: dir.appendingPathComponent("unrelated-\(i).png"))
            }
        }
        let image = try #require(decoded)
        #expect(cache.cachedImage(for: targetURL, maxPixelSize: 64) === image)
        #expect(cache._test_trackedPathCount == 1)
    }

    @Test
    func imageDownsampler_evictionCleansUpTrackedKeysWithoutOrphans() throws {
        let dir = makeTemporaryDirectoryURL("image-evict-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cache = ImageDownsampler.DownsampledCache(countLimit: 2, totalCostLimit: 32 * 1024 * 1024)

        let urls = try (0..<4).map { _ in
            try writeSourcePNG(size: CGSize(width: 64, height: 64), to: dir)
        }
        for url in urls {
            _ = try #require(cache.loadDownsampledImage(from: url, maxPixelSize: 64))
        }

        #expect(cache._test_trackedPathCount <= 2)
        #expect(cache._test_trackedKeyCount <= 2)

        for url in urls {
            cache.purge(url: url)
        }
        #expect(cache._test_trackedPathCount == 0)
        #expect(cache._test_trackedKeyCount == 0)
    }

    @Test
    func imageDownsampler_concurrentLoadRacingResetForPanicLeavesZeroPreWipeEntries() throws {
        let dir = makeTemporaryDirectoryURL("image-panic-race-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fileURL = try writeSourcePNG(size: CGSize(width: 128, height: 128), to: dir)

        // Deterministic pre-wipe decode vs reset race: decode captures pre-wipe
        // generation, panic reset advances generation before store completes.
        let isolatedCache = ImageDownsampler.DownsampledCache()
        let decodeReachedStoreGate = DispatchSemaphore(value: 0)
        let allowStoreAfterPanic = DispatchSemaphore(value: 0)
        let decodeFinished = DispatchSemaphore(value: 0)

        DispatchQueue.global(qos: .userInitiated).async {
            _ = isolatedCache.loadDownsampledImage(from: fileURL, maxPixelSize: 64) {
                decodeReachedStoreGate.signal()
                allowStoreAfterPanic.wait()
            }
            decodeFinished.signal()
        }

        #expect(decodeReachedStoreGate.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        isolatedCache.reset()
        allowStoreAfterPanic.signal()
        #expect(decodeFinished.wait(timeout: .now() + TestConstants.settleTimeout) == .success)

        #expect(isolatedCache.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
        #expect(isolatedCache._test_trackedKeyCount == 0)

        // Concurrent contention on the shared ImageDownsampler static cache.
        let group = DispatchGroup()
        for _ in 0..<8 {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                defer { group.leave() }
                _ = ImageDownsampler.loadDownsampledImage(from: fileURL, maxPixelSize: 64)
            }
        }
        ImageDownsampler.resetForPanic()
        #expect(group.wait(timeout: .now() + TestConstants.settleTimeout) == .success)
        ImageDownsampler.resetForPanic()
        #expect(ImageDownsampler.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
    }

    @Test
    func processImageAtURL_acceptsHighResolution24MPPhotoAndDownsamples() throws {
        // 5712 x 4284 (~24.5 MP) exceeds the incoming BLE 4096 px / 16.7 MP cap
        // (ImageContainerValidator.maxDimensionPixels), matching modern iPhone
        // default photos. Outgoing ImageUtils must still accept and downsample it.
        let dir = makeTemporaryDirectoryURL("image-24mp-\(UUID().uuidString)")
        let outputDir = makeTemporaryDirectoryURL("image-24mp-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: outputDir)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let sourceURL = dir.appendingPathComponent("iphone-24mp.png")
        try TestImageFixtures.makePNG(width: 5_712, height: 4_284).write(to: sourceURL)

        let downsampledURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 448, outputDirectory: outputDir)
        let data = try Data(contentsOf: downsampledURL)
        #expect(data.starts(with: Data([0xFF, 0xD8])))
        let loaded = try #require(ImageDownsampler.loadDownsampledImage(from: downsampledURL, maxPixelSize: 1024))
        #expect(max(loaded.size.width, loaded.size.height) <= 448.5)
    }

    @Test
    func processImageAtURL_stillRejectsExtremeDecompressionBomb() throws {
        let dir = makeTemporaryDirectoryURL("image-bomb-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let bombURL = dir.appendingPathComponent("bomb.png")
        try TestImageFixtures.makePNGBomb(width: 20_000, height: 20_000).write(to: bombURL)

        #expect(throws: ImageUtilsError.self) {
            try ImageUtils.processImage(at: bombURL)
        }
    }

    @Test
    func validateImageSource_acceptsValidImageAndRejectsInvalidOrEmptyFiles() throws {
        let dir = makeTemporaryDirectoryURL("image-validate-source-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let validURL = try writeSourcePNG(size: CGSize(width: 32, height: 32), to: dir)
        try ImageUtils.validateImageSource(at: validURL)

        let emptyURL = dir.appendingPathComponent("empty.png")
        try Data().write(to: emptyURL, options: .atomic)
        #expect(throws: ImageUtilsError.invalidImage) {
            try ImageUtils.validateImageSource(at: emptyURL)
        }

        let invalidURL = dir.appendingPathComponent("invalid.jpg")
        try Data("not-an-image".utf8).write(to: invalidURL, options: .atomic)
        #expect(throws: ImageUtilsError.invalidImage) {
            try ImageUtils.validateImageSource(at: invalidURL)
        }
    }

    @Test
    func validateDimensions_enforcesDefaultAndCustomBounds() throws {
        let validData = TestImageFixtures.makePNG(width: 64, height: 32)
        let validSource = try #require(CGImageSourceCreateWithData(validData as CFData, nil))
        #expect(ImageUtils.validateDimensions(of: validSource) == nil)
        #expect(ImageUtils.validateDimensions(of: validSource, maxDimensionPixels: 32) != nil)

        let largeData = TestImageFixtures.makePNG(width: 4_200, height: 64)
        let largeSource = try #require(CGImageSourceCreateWithData(largeData as CFData, nil))
        #expect(ImageUtils.validateDimensions(of: largeSource) != nil)
        #expect(ImageUtils.validateDimensions(
            of: largeSource,
            maxDimensionPixels: ImageUtils.maxSourceDimensionPixels,
            maxTotalPixels: ImageUtils.maxSourceTotalPixels
        ) == nil)

        let bombData = TestImageFixtures.makePNGBomb(width: 20_000, height: 20_000)
        let bombSource = try #require(CGImageSourceCreateWithData(bombData as CFData, nil))
        #expect(ImageUtils.validateDimensions(
            of: bombSource,
            maxDimensionPixels: ImageUtils.maxSourceDimensionPixels,
            maxTotalPixels: ImageUtils.maxSourceTotalPixels
        ) != nil)
    }

    @Test
    func processImage_usesTimestampedFilenameFormatWithoutLockContention() throws {
        let sourceDir = makeTemporaryDirectoryURL("image-ts-src-\(UUID().uuidString)")
        let outputDir = makeTemporaryDirectoryURL("image-ts-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: outputDir)
        }

        let sourceURL = try writeSourcePNG(size: CGSize(width: 64, height: 64), to: sourceDir)
        let outputURL = try ImageUtils.processImage(at: sourceURL, maxDimension: 64, outputDirectory: outputDir)

        let pattern = #"^img_\d{8}_\d{6}_[0-9A-Fa-f-]+\.jpg$"#
        let matches = outputURL.lastPathComponent.range(of: pattern, options: .regularExpression) != nil
        #expect(matches)
    }

    @Test
    func outgoingMediaFilename_usesUTCGregorianCalendarWithPOSIXLocale() async throws {
        let winterDate = Date(timeIntervalSince1970: 1_796_256_309) // 2026-12-03T00:05:09Z
        let summerDate = Date(timeIntervalSince1970: 1_782_950_399) // 2026-07-01T23:59:59Z

        #expect(OutgoingMediaFilename.utcCalendar.identifier == .gregorian)
        #expect(OutgoingMediaFilename.utcCalendar.locale?.identifier == "en_US_POSIX")
        #expect(OutgoingMediaFilename.utcCalendar.timeZone.secondsFromGMT(for: winterDate) == 0)
        #expect(OutgoingMediaFilename.utcCalendar.timeZone.secondsFromGMT(for: summerDate) == 0)

        let vectors: [(TimeInterval, String)] = [
            (1_709_251_199, "20240229_235959"),
            (1_782_950_399, "20260701_235959"),
            (1_796_256_309, "20261203_000509"),
            (1_798_761_599, "20261231_235959"),
            (1_798_761_600, "20270101_000000")
        ]
        for (epoch, expectedStamp) in vectors {
            let date = Date(timeIntervalSince1970: epoch)
            #expect(OutgoingMediaFilename.utcTimestampString(from: date) == expectedStamp)
        }

        let fixedUUID = try #require(UUID(uuidString: "1CC2760D-76AA-40C3-8013-C7FAA6C2EF99"))
        #expect(
            OutgoingMediaFilename.imageFileName(date: winterDate, uuid: fixedUUID)
                == "img_20261203_000509_1CC2760D-76AA-40C3-8013-C7FAA6C2EF99.jpg"
        )
        #expect(
            OutgoingMediaFilename.voiceNoteFileName(date: winterDate, uuid: fixedUUID)
                == "voice_20261203_000509_1CC2760D-76AA-40C3-8013-C7FAA6C2EF99.m4a"
        )

        let concurrentResults = await withTaskGroup(of: String.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    OutgoingMediaFilename.utcTimestampString(from: winterDate)
                }
            }
            var collected: [String] = []
            for await result in group {
                collected.append(result)
            }
            return collected
        }
        #expect(concurrentResults == Array(repeating: "20261203_000509", count: 16))
    }

    @Test
    func processImage_usesUTCTimestampAndPreservesWireIdentity() throws {
        let sourceDir = makeTemporaryDirectoryURL("image-utc-src-\(UUID().uuidString)")
        let outputDir = makeTemporaryDirectoryURL("image-utc-out-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: sourceDir)
            try? FileManager.default.removeItem(at: outputDir)
        }

        let fixedDate = Date(timeIntervalSince1970: 1_796_256_309) // 2026-12-03T00:05:09Z
        let sourceURL = try writeSourcePNG(size: CGSize(width: 64, height: 64), to: sourceDir)
        let outputURL = try ImageUtils.processImage(
            at: sourceURL,
            maxDimension: 64,
            outputDirectory: outputDir,
            now: fixedDate
        )
        let fileName = outputURL.lastPathComponent

        let pattern = #"^img_20261203_000509_[0-9A-Fa-f-]+\.jpg$"#
        #expect(fileName.range(of: pattern, options: .regularExpression) != nil)
        let uuidToken = String(fileName.dropFirst("img_20261203_000509_".count).dropLast(".jpg".count))
        #expect(UUID(uuidString: uuidToken) != nil)
        #expect(BitchatMessage.isSafeMediaFilename(fileName))

        let prepared = try ChatMediaPreparation.prepareProcessedImagePacket(at: outputURL)
        let encoded = try #require(prepared.packet.encode())
        let decoded = try #require(BitchatFilePacket.decode(encoded))
        #expect(decoded.fileName == fileName)

        let stableID = PrivateMediaMessageIdentity.stableID(
            for: decoded,
            senderPeerID: PeerID(str: "0011223344556677"),
            recipientPeerID: PeerID(str: "8899aabbccddeeff")
        )
        #expect(stableID != nil)
    }

    @Test
    @MainActor
    func imageDownsampler_multiTierLookupPicksBestCachedVariantAndPurgesMissingFiles() throws {
        let dir = makeTemporaryDirectoryURL("image-multitier-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let cache = ImageDownsampler.DownsampledCache()
        let fileURL = try writeSourcePNG(size: CGSize(width: 1_200, height: 900), to: dir)

        let priorityOrder = [
            ImageDownsampler.fullScreenMaxPixelSize,
            ImageDownsampler.inlineMaxPixelSize,
            ImageDownsampler.contactThumbnailMaxPixelSize
        ]
        #expect(cache.cachedImage(for: fileURL, maxPixelSizes: priorityOrder) == nil)

        // Contact-detail Shared Media warms only the 200px thumbnail tier.
        let contactThumb = try #require(
            cache.loadDownsampledImage(from: fileURL, maxPixelSize: ImageDownsampler.contactThumbnailMaxPixelSize)
        )
        let seededFromThumb = try #require(cache.cachedImage(for: fileURL, maxPixelSizes: priorityOrder))
        #expect(seededFromThumb.image === contactThumb)
        #expect(seededFromThumb.maxPixelSize == ImageDownsampler.contactThumbnailMaxPixelSize)

        // Once full-screen decodes, the higher-resolution entry wins in one lookup.
        let fullRes = try #require(
            cache.loadDownsampledImage(from: fileURL, maxPixelSize: ImageDownsampler.fullScreenMaxPixelSize)
        )
        let upgraded = try #require(cache.cachedImage(for: fileURL, maxPixelSizes: priorityOrder))
        #expect(upgraded.image === fullRes)
        #expect(upgraded.maxPixelSize == ImageDownsampler.fullScreenMaxPixelSize)

        try FileManager.default.removeItem(at: fileURL)
        #expect(cache.cachedImage(for: fileURL, maxPixelSizes: priorityOrder) == nil)
        #expect(cache._test_trackedKeyCount == 0)

        // Reload failure must clear any lower-res seed and mark loadFailed so
        // Share/Save cannot remain enabled on a deleted file.
        let failedReload = ImagePreviewView.resolvedReloadState(decodedFullScreenImage: nil)
        #expect(failedReload.image == nil)
        #expect(failedReload.loadFailed)
    }

    @Test
    func imagePreviewZoomPolicy_tracksDownwardDismissSmoothlyAcrossLateralDriftAndChecksConeOnEnd() {
        // Upward or flat drags stay inactive so chrome and image position remain anchored.
        #expect(!ImagePreviewZoomPolicy.isActiveDismissDrag(translation: .zero))
        #expect(!ImagePreviewZoomPolicy.isActiveDismissDrag(translation: CGSize(width: 40, height: -12)))
        #expect(ImagePreviewZoomPolicy.activeDismissOffset(for: CGSize(width: 40, height: -12)) == .zero)

        // Downward pull continues tracking smoothly even when thumb drifts outside the 0.8 angle cone mid-gesture,
        // avoiding a discontinuous snap to .zero while @GestureState resets `state` before each `.updating` call.
        let driftedMidDrag = CGSize(width: 140, height: 95)
        #expect(ImagePreviewZoomPolicy.isActiveDismissDrag(translation: driftedMidDrag))
        let midOffset = ImagePreviewZoomPolicy.activeDismissOffset(for: driftedMidDrag)
        #expect(abs(midOffset.width - 49.0) < 0.001)
        #expect(midOffset.height == 95)

        // Release still enforces the vertical cone (`abs(height) >= abs(width) * 0.8`) and distance threshold.
        #expect(!ImagePreviewZoomPolicy.shouldDismiss(translation: driftedMidDrag, predictedEndTranslation: CGSize(width: 240, height: 180)))
        #expect(ImagePreviewZoomPolicy.shouldDismiss(translation: CGSize(width: 50, height: 120), predictedEndTranslation: CGSize(width: 60, height: 150)))
    }

    @Test
    func imagePreviewZoomPolicy_detectsSymlinkedAndHardlinkedSelfSaveDestinations() throws {
        let realDir = makeTemporaryDirectoryURL("image-selfsave-real-\(UUID().uuidString)")
        let symlinkParent = makeTemporaryDirectoryURL("image-selfsave-linkparent-\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: realDir)
            try? FileManager.default.removeItem(at: symlinkParent)
        }
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: symlinkParent, withIntermediateDirectories: true)

        let sourceURL = try writeSourcePNG(size: CGSize(width: 32, height: 32), to: realDir)
        let symlinkDir = symlinkParent.appendingPathComponent("alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: symlinkDir, withDestinationURL: realDir)

        let symlinkedSameFile = symlinkDir.appendingPathComponent(sourceURL.lastPathComponent)
        let hardlinkedSameFile = realDir.appendingPathComponent("hardlink_\(sourceURL.lastPathComponent)")
        try FileManager.default.linkItem(at: sourceURL, to: hardlinkedSameFile)
        let distinctCopyDestination = symlinkDir.appendingPathComponent("copy_\(sourceURL.lastPathComponent)")

        #expect(ImagePreviewZoomPolicy.isSameFile(sourceURL, as: sourceURL))
        #expect(ImagePreviewZoomPolicy.isSameFile(symlinkedSameFile, as: sourceURL))
        #expect(ImagePreviewZoomPolicy.isSameFile(hardlinkedSameFile, as: sourceURL))
        #expect(!ImagePreviewZoomPolicy.isSameFile(distinctCopyDestination, as: sourceURL))
    }

    #if os(iOS)
    @Test
    func processUIImage_usesUTCTimestampInOutgoingFilename() throws {
        let outputDir = makeTemporaryDirectoryURL("image-uiimage-utc-out-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outputDir) }

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64), format: format)
        let image = renderer.image { ctx in
            UIColor.systemTeal.setFill()
            ctx.fill(CGRect(origin: .zero, size: CGSize(width: 64, height: 64)))
        }

        let fixedDate = Date(timeIntervalSince1970: 1_796_256_309) // 2026-12-03T00:05:09Z
        let outputURL = try ImageUtils.processImage(
            image,
            maxDimension: 64,
            outputDirectory: outputDir,
            now: fixedDate
        )

        let pattern = #"^img_20261203_000509_[0-9A-Fa-f-]+\.jpg$"#
        #expect(outputURL.lastPathComponent.range(of: pattern, options: .regularExpression) != nil)
    }
    #endif
}
