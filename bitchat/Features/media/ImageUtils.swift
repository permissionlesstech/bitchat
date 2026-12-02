import BitFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers
#if os(iOS)
import UIKit
#else
import AppKit
#endif

enum ImageUtilsError: Error {
    case invalidImage
    case encodingFailed
}

enum ImageUtils {
    private static let compressionQuality: CGFloat = 0.82
    /// Encode against the protocol image budget, not a second magic squeeze.
    /// Voice notes already travel at 512 KiB; photos should too. Android
    /// encodes at 512px / q=85 with no 45 KB crush, so matching that budget
    /// is what keeps a photo readable on the same radio.
    /// Peers that have not negotiated a higher fragment ceiling reject a
    /// directed transfer above 256 chunks. At the default chunk size that is
    /// about 120 KB including framing, so the ordinary encode stays under it.
    /// Callers that already know the peer can take the full image budget pass
    /// that larger limit in.
    private static let legacyFragmentSafeImageBytes: Int = 120 * 1024
    private static let maxSourceImageBytes: Int = 10 * 1024 * 1024
    /// Generous local-source bounds for outgoing photos before ImageIO
    /// downsamples them to `maxDimension` (448 px). Supports 12–48 MP iPhone
    /// photos, panoramas, and 5K screenshots while still blocking absurd
    /// crafted local image headers.
    static let maxSourceDimensionPixels: Int = 16_384
    static let maxSourceTotalPixels: Int = 100_000_000
    static let defaultMaxDimensionPixels: Int = 4_096
    static let defaultMaxTotalPixels: Int = 16_777_216 // 4096 x 4096 (~64 MiB RGBA max)
    static let defaultMaxFrameCount: Int = 120

    private static var metadataOptions: CFDictionary {
        [kCGImageSourceShouldCache: false] as CFDictionary
    }

    static func processImage(at url: URL, maxDimension: CGFloat = 512, outputDirectory: URL? = nil) throws -> URL {
        try validateImageSource(at: url)

        return try autoreleasepool {
            let source = try openValidatedImageSource(at: url)
            guard validateDimensions(
                of: source,
                maxDimensionPixels: maxSourceDimensionPixels,
                maxTotalPixels: maxSourceTotalPixels
            ) == nil else {
                throw ImageUtilsError.invalidImage
            }

            // Downsample directly through ImageIO so sending a 12-48 MP photo never
            // decodes the full-resolution bitmap into memory.
            let maxPixelSize = max(1, Int(ceil(maxDimension)))
            let thumbnailOptions: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceShouldCacheImmediately: false,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
                throw ImageUtilsError.invalidImage
            }
            return try encodeAndWriteJPEG(from: cgImage, outputDirectory: outputDirectory)
        }
    }

    static func validateImageSource(at url: URL) throws {
        _ = try openValidatedImageSource(at: url)
    }

    static func validateDimensions(
        of source: CGImageSource,
        maxDimensionPixels: Int = defaultMaxDimensionPixels,
        maxTotalPixels: Int = defaultMaxTotalPixels,
        maxFrameCount: Int = defaultMaxFrameCount
    ) -> String? {
        let frameCount = CGImageSourceGetCount(source)
        guard frameCount >= 1 else {
            return "image contains no frames"
        }
        guard frameCount <= maxFrameCount else {
            return "image frame count \(frameCount) exceeds limit \(maxFrameCount)"
        }

        for index in 0..<frameCount {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, metadataOptions) as? [CFString: Any],
                  let width = (properties[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue,
                  let height = (properties[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue else {
                return "missing pixel dimensions at frame \(index)"
            }
            guard width > 0, height > 0 else {
                return "non-positive pixel dimensions \(width)x\(height)"
            }
            guard width <= maxDimensionPixels, height <= maxDimensionPixels else {
                return "pixel dimensions \(width)x\(height) exceed max \(maxDimensionPixels)"
            }
            let totalPixels = Int64(width) * Int64(height)
            guard totalPixels <= Int64(maxTotalPixels) else {
                return "pixel count \(totalPixels) exceeds max \(maxTotalPixels)"
            }
        }

        return nil
    }

    private static func openValidatedImageSource(at url: URL) throws -> CGImageSource {
        // Security H1: Check file size BEFORE reading into memory.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard let fileSize = attrs[.size] as? Int,
              fileSize > 0,
              fileSize <= maxSourceImageBytes else {
            throw ImageUtilsError.invalidImage
        }

        guard let source = CGImageSourceCreateWithURL(url as CFURL, metadataOptions),
              CGImageSourceGetType(source) != nil else {
            throw ImageUtilsError.invalidImage
        }
        return source
    }

    #if os(iOS)
    static func processImage(_ image: UIImage, maxDimension: CGFloat = 512, byteBudget: Int = legacyFragmentSafeImageBytes, outputDirectory: URL? = nil) throws -> URL {
        return try autoreleasepool {
            // Scale the image first
            let scaled = scaledImage(image, maxDimension: maxDimension)

            // Get CGImage from UIImage - this is the key to stripping metadata
            guard let cgImage = scaled.cgImage else {
                throw ImageUtilsError.encodingFailed
            }

            return try encodeAndWriteJPEG(from: cgImage, byteBudget: byteBudget, outputDirectory: outputDirectory)
        }
    }

    private static func scaledImage(_ image: UIImage, maxDimension: CGFloat) -> UIImage {
        let size = image.size
        let maxSide = max(size.width, size.height)
        let needsDownscale = maxSide > maxDimension
        let needsOrientationNormalization = image.imageOrientation != .up
        guard needsDownscale || needsOrientationNormalization else { return image }

        let newSize: CGSize
        if needsDownscale {
            let scale = maxDimension / maxSide
            newSize = CGSize(width: size.width * scale, height: size.height * scale)
        } else {
            newSize = size
        }

        // Draw into a fresh renderer so EXIF orientation is baked into pixel
        // data before taking `.cgImage` (which drops `imageOrientation`).
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: newSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: newSize))
        }
    }
    #else
    static func processImage(_ image: NSImage, maxDimension: CGFloat = 512, byteBudget: Int = legacyFragmentSafeImageBytes, outputDirectory: URL? = nil) throws -> URL {
        return try autoreleasepool {
            guard let source = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
                throw ImageUtilsError.encodingFailed
            }
            let maxPixel = max(1, Int(maxDimension.rounded(.up)))
            let maxSide = max(source.width, source.height)
            let scale = maxSide > maxPixel ? Double(maxPixel) / Double(maxSide) : 1
            let width = max(1, Int((Double(source.width) * scale).rounded()))
            let height = max(1, Int((Double(source.height) * scale).rounded()))
            let inputCG = source
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
            guard let context = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else {
                throw ImageUtilsError.encodingFailed
            }
            context.draw(inputCG, in: CGRect(x: 0, y: 0, width: width, height: height))
            guard let cgImage = context.makeImage() else {
                throw ImageUtilsError.encodingFailed
            }
            return try encodeAndWriteJPEG(from: cgImage, byteBudget: byteBudget, outputDirectory: outputDirectory)
        }
    }
    #endif

    private static func encodeAndWriteJPEG(from cgImage: CGImage, byteBudget: Int = legacyFragmentSafeImageBytes, outputDirectory: URL?) throws -> URL {
        let budget = min(max(byteBudget, 1), FileTransferLimits.maxImageBytes)
        guard var jpegData = encodeJPEG(from: cgImage, quality: compressionQuality) else {
            throw ImageUtilsError.encodingFailed
        }

        // Binary-search [0.30, compressionQuality] in <= 3 encodes instead of linear stepping.
        if jpegData.count > budget {
            var lo: CGFloat = 0.30
            var hi: CGFloat = compressionQuality
            var bestFitting: Data?
            var smallest: Data = jpegData
            for _ in 0..<3 {
                let mid = (lo + hi) * 0.5
                autoreleasepool {
                    if let candidate = encodeJPEG(from: cgImage, quality: mid) {
                        if candidate.count < smallest.count {
                            smallest = candidate
                        }
                        if candidate.count <= budget {
                            bestFitting = candidate
                            lo = mid
                        } else {
                            hi = mid
                        }
                    } else {
                        hi = mid
                    }
                }
            }
            if let bestFitting {
                jpegData = bestFitting
            } else {
                autoreleasepool {
                    if let floorEncoded = encodeJPEG(from: cgImage, quality: 0.30),
                       floorEncoded.count < smallest.count {
                        smallest = floorEncoded
                    }
                }
                jpegData = smallest
            }
        }

        let outputURL = try makeOutputURL(outputDirectory: outputDirectory)
        #if os(iOS)
        try jpegData.write(to: outputURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try jpegData.write(to: outputURL, options: .atomic)
        #endif
        AppSupportFileStore.excludeFromBackup(outputURL)
        return outputURL
    }

    // Shared EXIF-stripping JPEG encoder for both iOS and macOS
    private static func encodeJPEG(from cgImage: CGImage, quality: CGFloat) -> Data? {
        guard let data = CFDataCreateMutable(nil, 0) else {
            return nil
        }
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            return nil
        }
        // Security: Strip ALL metadata (EXIF, GPS, TIFF, IPTC, XMP)
        // By only specifying compression quality and no metadata keys,
        // we ensure a clean JPEG with no privacy-leaking information
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, cgImage, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return data as Data
    }

    private static func makeOutputURL(outputDirectory: URL? = nil) throws -> URL {
        let fileName = "img_\(timestampString(from: Date()))_\(UUID().uuidString).jpg"

        let directory: URL
        if let outputDirectory {
            directory = outputDirectory
        } else {
            directory = try applicationFilesDirectory().appendingPathComponent("images/outgoing", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: BLEIncomingFileStore.mediaProtectionAttributes)
        AppSupportFileStore.excludeFromBackup(directory)
        return directory.appendingPathComponent(fileName)
    }

    private static func timestampString(from date: Date) -> String {
        let components = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute, .second],
            from: date
        )
        return String(
            format: "%04d%02d%02d_%02d%02d%02d",
            locale: Locale(identifier: "en_US_POSIX"),
            components.year ?? 0,
            components.month ?? 0,
            components.day ?? 0,
            components.hour ?? 0,
            components.minute ?? 0,
            components.second ?? 0
        )
    }

    private static func applicationFilesDirectory() throws -> URL {
        let base = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return base.appendingPathComponent("files", isDirectory: true)
    }
}
