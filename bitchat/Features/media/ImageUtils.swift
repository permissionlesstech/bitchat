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
    private static let targetImageBytes: Int = 45_000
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

    static func processImage(at url: URL, maxDimension: CGFloat = 448, outputDirectory: URL? = nil) throws -> URL {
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

    /// Validates raw bitmap pixel dimensions against `maxSourceDimensionPixels` and
    /// `maxSourceTotalPixels` and computes the oriented target pixel dimensions
    /// bounded by `maxDimension` (preventing `@2x`/`@3x` point-size bypasses).
    static func validatedTargetPixelSize(
        pixelWidth: Int,
        pixelHeight: Int,
        swapsDimensionsForOrientation: Bool = false,
        maxDimension: CGFloat = 448
    ) throws -> (targetPixelSize: CGSize, needsDownscale: Bool) {
        guard pixelWidth > 0,
              pixelHeight > 0,
              pixelWidth <= maxSourceDimensionPixels,
              pixelHeight <= maxSourceDimensionPixels,
              Int64(pixelWidth) * Int64(pixelHeight) <= Int64(maxSourceTotalPixels),
              maxDimension > 0 else {
            throw ImageUtilsError.invalidImage
        }

        let orientedWidth = CGFloat(swapsDimensionsForOrientation ? pixelHeight : pixelWidth)
        let orientedHeight = CGFloat(swapsDimensionsForOrientation ? pixelWidth : pixelHeight)
        let maxPixelSide = max(orientedWidth, orientedHeight)
        let needsDownscale = maxPixelSide > maxDimension

        if needsDownscale {
            let factor = maxDimension / maxPixelSide
            let target = CGSize(
                width: max(1, (orientedWidth * factor).rounded()),
                height: max(1, (orientedHeight * factor).rounded())
            )
            return (target, true)
        }
        return (CGSize(width: orientedWidth, height: orientedHeight), false)
    }

    #if os(iOS)
    static func processImage(_ image: UIImage, maxDimension: CGFloat = 448, outputDirectory: URL? = nil) throws -> URL {
        return try autoreleasepool {
            let scaled = try scaledImage(image, maxDimension: maxDimension)

            // Get CGImage from UIImage - this is the key to stripping metadata
            guard let cgImage = scaled.cgImage else {
                throw ImageUtilsError.encodingFailed
            }

            return try encodeAndWriteJPEG(from: cgImage, outputDirectory: outputDirectory)
        }
    }

    private static func scaledImage(_ image: UIImage, maxDimension: CGFloat) throws -> UIImage {
        let swapsDimensions: Bool
        switch image.imageOrientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            swapsDimensions = true
        default:
            swapsDimensions = false
        }

        let rawPixelWidth: Int
        let rawPixelHeight: Int
        let hasDirectCGImage: Bool
        if let cg = image.cgImage {
            rawPixelWidth = cg.width
            rawPixelHeight = cg.height
            hasDirectCGImage = true
        } else {
            let effectiveScale = max(image.scale, 1.0)
            let w = image.size.width * effectiveScale
            let h = image.size.height * effectiveScale
            guard w.isFinite, h.isFinite, w > 0, h > 0 else {
                throw ImageUtilsError.invalidImage
            }
            rawPixelWidth = Int(ceil(w))
            rawPixelHeight = Int(ceil(h))
            hasDirectCGImage = false
        }

        let (targetPixelSize, needsDownscale) = try validatedTargetPixelSize(
            pixelWidth: rawPixelWidth,
            pixelHeight: rawPixelHeight,
            swapsDimensionsForOrientation: hasDirectCGImage ? swapsDimensions : false,
            maxDimension: maxDimension
        )
        let needsOrientationNormalization = image.imageOrientation != .up
        guard needsDownscale || needsOrientationNormalization || !hasDirectCGImage else {
            return image
        }

        // Draw into a 1.0-scale pixel renderer so both `@2x`/`@3x` pixel downscaling
        // and EXIF orientation are baked directly into `.cgImage`.
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0
        format.opaque = true
        let renderer = UIGraphicsImageRenderer(size: targetPixelSize, format: format)
        return renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: targetPixelSize))
        }
    }
    #endif

    private static func encodeAndWriteJPEG(from cgImage: CGImage, outputDirectory: URL?) throws -> URL {
        guard var jpegData = encodeJPEG(from: cgImage, quality: compressionQuality) else {
            throw ImageUtilsError.encodingFailed
        }

        // Binary-search [0.30, compressionQuality] in <= 3 encodes instead of linear stepping.
        if jpegData.count > targetImageBytes {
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
                        if candidate.count <= targetImageBytes {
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
