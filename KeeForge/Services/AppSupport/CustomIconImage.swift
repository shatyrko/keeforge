#if os(macOS)
import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Turns an image the user picked into bytes fit to store as a custom icon: a
/// fresh 8-bit sRGB PNG of at most `FaviconIconEncoder.maximumEdge`, so nothing
/// of the original file (location, camera, text, color profile) is kept.
enum CustomIconImage {
    enum Failure: LocalizedError, Equatable {
        case notAnImage
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .notAnImage: String(localized: "KeeForge can't read this file as an image.")
            case .tooLarge: String(localized: "This image is too large for an icon. Choose a smaller one.")
            }
        }
    }

    static let contentTypes: [UTType] = [.png, .jpeg, .icns, .heic, .tiff, .webP, .gif, .bmp, .ico, .svg]

    static let maximumFileSize = 20 * 1024 * 1024
    static let maximumPixelCount = 100_000_000
    /// Drawing an SVG has no pixel count to check first.
    static let maximumVectorFileSize = 1024 * 1024

    /// `nonisolated` and `async`: the read and the decode stay off the main actor.
    nonisolated static func pngData(contentsOf url: URL) async throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values.isRegularFile == true else { throw Failure.notAnImage }
        guard (values.fileSize ?? 0) <= maximumFileSize else { throw Failure.tooLarge }
        return try pngData(from: Data(contentsOf: url))
    }

    static func pngData(from data: Data) throws -> Data {
        guard data.count <= maximumFileSize else { throw Failure.tooLarge }
        let draw = try drawing(of: data)
        // A noisy picture can encode past the stored-icon cap, so it gets fewer pixels instead of a refusal.
        for edge in [FaviconIconEncoder.maximumEdge, 96, 64, 32] {
            guard let image = draw(edge), let png = encoded(image) else { throw Failure.notAnImage }
            if png.count <= FaviconIconEncoder.maximumByteCount { return png }
        }
        throw Failure.tooLarge
    }

    /// Draws the image so its longest side is at most the given edge.
    private static func drawing(of data: Data) throws -> (Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        if let source = CGImageSourceCreateWithData(data as CFData, options), let index = try bestIndex(in: source) {
            return { edge in
                guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, index, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: edge,
                ] as CFDictionary) else { return nil }
                return redrawn(width: Double(thumbnail.width), height: Double(thumbnail.height), edge: edge) { context, rect in
                    context.draw(thumbnail, in: rect)
                }
            }
        }
        guard data.prefix(4096).range(of: Data("<svg".utf8)) != nil else { throw Failure.notAnImage }
        guard data.count <= maximumVectorFileSize else { throw Failure.tooLarge }
        guard let vector = NSImage(data: data), vector.size.width >= 1, vector.size.height >= 1 else { throw Failure.notAnImage }
        let enlargement = Double(FaviconIconEncoder.maximumEdge) / max(vector.size.width, vector.size.height)
        return { edge in
            redrawn(width: vector.size.width * max(1, enlargement), height: vector.size.height * max(1, enlargement), edge: edge) { context, rect in
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
                vector.draw(in: rect)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
    }

    /// The first picture, or in an icon file the smallest one that needs no
    /// enlarging. Nil when there is none; checks every size before decoding.
    private static func bestIndex(in source: CGImageSource) throws -> Int? {
        let sizes = (0..<CGImageSourceGetCount(source)).compactMap { index -> (index: Int, edge: Int)? in
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int, width > 0,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int, height > 0 else { return nil }
            let pixels = width.multipliedReportingOverflow(by: height)
            return (index, pixels.overflow || pixels.partialValue > maximumPixelCount ? .max : max(width, height))
        }
        guard let first = sizes.first else { return nil }
        var chosen = first
        if let type = CGImageSourceGetType(source).flatMap({ UTType($0 as String) }), type == .icns || type == .ico {
            let enough = sizes.filter { $0.edge >= FaviconIconEncoder.maximumEdge }
            chosen = enough.min { $0.edge < $1.edge } ?? sizes.max { $0.edge < $1.edge } ?? first
        }
        guard chosen.edge < .max else { throw Failure.tooLarge }
        return chosen.index
    }

    private static func redrawn(width: Double, height: Double, edge: Int, draw: (CGContext, CGRect) -> Void) -> CGImage? {
        let scale = min(1, Double(edge) / max(width, height))
        let size = (width: max(1, Int((width * scale).rounded())), height: max(1, Int((height * scale).rounded())))
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: nil, width: size.width, height: size.height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        context.interpolationQuality = .high
        draw(context, CGRect(x: 0, y: 0, width: size.width, height: size.height))
        return context.makeImage()
    }

    private static func encoded(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }
}
#endif
