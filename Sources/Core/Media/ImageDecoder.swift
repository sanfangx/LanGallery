import Foundation
import ImageIO
import UIKit

struct ImageFileMetadata: Sendable {
    let pixelWidth: Int
    let pixelHeight: Int
    let frameCount: Int
    let gifDuration: TimeInterval?
    let colorModel: String?
    let cameraModel: String?
    let dateTaken: String?
    let lensInfo: String?

    var resolutionText: String {
        guard pixelWidth > 0 && pixelHeight > 0 else { return "未知" }
        return "\(pixelWidth) × \(pixelHeight)"
    }
}

enum ImageDecoder {
    /// Hardware downsampling directly from raw bytes without decoding full-resolution bitmap into RAM.
    static func downsample(data: Data, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsample(source: source, maxPixelSize: maxPixelSize)
    }

    /// Hardware downsampling directly from a local file URL without loading whole file into RAM.
    static func downsample(fileURL: URL, maxPixelSize: Int) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, sourceOptions as CFDictionary) else {
            return nil
        }
        return downsample(source: source, maxPixelSize: maxPixelSize)
    }

    static func downsample(source: CGImageSource, maxPixelSize: Int) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(64, maxPixelSize)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Attempts to extract ONLY an embedded EXIF thumbnail from partial header bytes (e.g. first 64-128KB).
    /// Returns nil if no embedded thumbnail exists or if it is too tiny to look crisp in the grid.
    static func extractEmbeddedEXIFThumbnail(
        from partialData: Data,
        minShortEdge: Int = 110,
        maxPixelSize: Int
    ) -> UIImage? {
        let sourceOptions: [CFString: Any] = [
            kCGImageSourceShouldCache: false
        ]
        guard let source = CGImageSourceCreateWithData(partialData as CFData, sourceOptions as CFDictionary) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailFromImageAlways: false,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(128, maxPixelSize)
        ]
        guard let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let shortEdge = min(cgImage.width, cgImage.height)
        guard shortEdge >= minShortEdge else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }

    /// Extracts GIF frame delay at given index using standard web/iOS clamping.
    static func gifFrameDelay(source: CGImageSource, index: Int) -> TimeInterval {
        var delay: TimeInterval = 0.1
        if let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
           let gifDict = properties[kCGImagePropertyGIFDictionary] as? [CFString: Any] {
            if let unclamped = gifDict[kCGImagePropertyGIFUnclampedDelayTime] as? Double, unclamped > 0 {
                delay = unclamped
            } else if let clamped = gifDict[kCGImagePropertyGIFDelayTime] as? Double, clamped > 0 {
                delay = clamped
            }
        }
        if delay < 0.02 {
            delay = 0.1
        }
        return delay
    }

    /// Inspects resolution, GIF frame/duration info, and EXIF shooting metadata from a cached local file.
    static func inspectMetadata(fileURL: URL) -> ImageFileMetadata? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, opts as CFDictionary) else {
            return nil
        }
        let count = CGImageSourceGetCount(source)
        guard count > 0 else { return nil }

        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        var width = props[kCGImagePropertyPixelWidth] as? Int ?? 0
        var height = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let orientation = props[kCGImagePropertyOrientation] as? Int,
           orientation >= 5 && orientation <= 8 {
            swap(&width, &height)
        }
        let colorModel = props[kCGImagePropertyColorModel] as? String

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]

        let make = tiff?[kCGImagePropertyTIFFMake] as? String
        let model = tiff?[kCGImagePropertyTIFFModel] as? String
        let cameraModel: String?
        if let model, !model.isEmpty {
            if let make, !make.isEmpty, !model.lowercased().hasPrefix(make.lowercased()) {
                cameraModel = "\(make) \(model)"
            } else {
                cameraModel = model
            }
        } else {
            cameraModel = make
        }

        let dateTaken = exif?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? tiff?[kCGImagePropertyTIFFDateTime] as? String

        var lensParts: [String] = []
        if let focal = exif?[kCGImagePropertyExifFocalLength] as? Double {
            lensParts.append(String(format: "%.0fmm", focal))
        }
        if let fNumber = exif?[kCGImagePropertyExifFNumber] as? Double {
            lensParts.append(String(format: "f/%.1f", fNumber))
        }
        if let exposure = exif?[kCGImagePropertyExifExposureTime] as? Double, exposure > 0 {
            if exposure >= 1 {
                lensParts.append(String(format: "%.1fs", exposure))
            } else {
                lensParts.append("1/\(Int(round(1.0 / exposure)))s")
            }
        }
        if let isoList = exif?[kCGImagePropertyExifISOSpeedRatings] as? [Int], let iso = isoList.first {
            lensParts.append("ISO \(iso)")
        }
        let lensInfo = lensParts.isEmpty ? nil : lensParts.joined(separator: " · ")

        var totalDuration: TimeInterval?
        if count > 1 {
            var sum: TimeInterval = 0
            for idx in 0..<count {
                sum += gifFrameDelay(source: source, index: idx)
            }
            totalDuration = sum
        }

        return ImageFileMetadata(
            pixelWidth: width,
            pixelHeight: height,
            frameCount: count,
            gifDuration: totalDuration,
            colorModel: colorModel,
            cameraModel: cameraModel,
            dateTaken: dateTaken,
            lensInfo: lensInfo
        )
    }

    /// Loads a display-ready static image from local file URL, safely capping extreme pixel sizes to protect RAM.
    static func loadDisplayImage(fileURL: URL, maxPixelDimension: Int = 4096) -> UIImage? {
        let opts: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(fileURL as CFURL, opts as CFDictionary) else {
            return UIImage(contentsOfFile: fileURL.path)
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let maxSide = max(w, h)
        if maxSide > maxPixelDimension {
            return downsample(source: source, maxPixelSize: maxPixelDimension)
        }
        let decodeOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxSide, 2048)
        ]
        if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, decodeOpts as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(contentsOfFile: fileURL.path)
    }
}
