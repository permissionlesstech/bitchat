import Testing
import Foundation
import ImageIO
import BitFoundation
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
#if os(iOS)
private func makeNoisyPlatformImage(size: CGSize) -> UIImage {
    UIGraphicsImageRenderer(size: size).image { _ in
        for i in 0..<600 {
            UIColor(
                hue: CGFloat(i % 47) / 47,
                saturation: 1,
                brightness: CGFloat((i * 13) % 100) / 100,
                alpha: 1
            ).setStroke()
            let path = UIBezierPath()
            path.move(to: CGPoint(x: CGFloat(i * 3 % Int(size.width)), y: 0))
            path.addLine(to: CGPoint(x: 0, y: CGFloat(i * 5 % Int(size.height))))
            path.lineWidth = 2
            path.stroke()
        }
    }
}
#else
private func makePlatformImage(size: CGSize) -> NSImage {
    let image = NSImage(size: size)
    image.lockFocus()
    NSColor.systemTeal.setFill()
    NSBezierPath(rect: CGRect(origin: .zero, size: size)).fill()
    image.unlockFocus()
    return image
}

private func makeNoisyPlatformImage(size: CGSize) -> NSImage {
    let image = NSImage(size: size)
    image.lockFocus()
    for i in 0..<600 {
        NSColor(
            hue: CGFloat(i % 47) / 47,
            saturation: 1,
            brightness: CGFloat((i * 13) % 100) / 100,
            alpha: 1
        ).setStroke()
        let path = NSBezierPath()
        path.move(to: CGPoint(x: CGFloat(i * 3 % Int(size.width)), y: 0))
        path.line(to: CGPoint(x: 0, y: CGFloat(i * 5 % Int(size.height))))
        path.lineWidth = 2
        path.stroke()
    }
    image.unlockFocus()
    return image
}
#endif

private func jpegPixelSize(_ data: Data) -> CGSize {
    guard let source = CGImageSourceCreateWithData(data as CFData, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
          let width = props[kCGImagePropertyPixelWidth] as? Int,
          let height = props[kCGImagePropertyPixelHeight] as? Int else {
        return .zero
    }
    return CGSize(width: width, height: height)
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
    func processImage_usesThe512KiBBudgetInsteadOfCrushingTo45KB() throws {
        let image = makeNoisyPlatformImage(size: CGSize(width: 1600, height: 1200))
        let outputDirectory = makeTemporaryDirectoryURL("image-budget-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: outputDirectory) }

        let outputURL = try ImageUtils.processImage(image, byteBudget: FileTransferLimits.maxImageBytes, outputDirectory: outputDirectory)
        let data = try Data(contentsOf: outputURL)
        let pixelSize = jpegPixelSize(data)

        #expect(data.count > 45_000)
        #expect(data.count <= FileTransferLimits.maxImageBytes)
        #expect(pixelSize.width <= 512)
        #expect(pixelSize.height <= 512)
        #expect(max(pixelSize.width, pixelSize.height) == 512)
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
    func imageDownsampler_cachesAndClearsOnPanicReset() throws {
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

        // Exercise the static facade monotonically without positive cache-hit assertions
        // that could race against parallel panic-wipe suites.
        _ = try #require(ImageDownsampler.loadDownsampledImage(from: fileURL, maxPixelSize: 64))
        ImageDownsampler.resetForPanic()
        #expect(ImageDownsampler.cachedImage(for: fileURL, maxPixelSize: 64) == nil)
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
}
