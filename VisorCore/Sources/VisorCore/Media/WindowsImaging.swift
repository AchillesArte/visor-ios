#if os(Windows)
import CVisorImaging
import Foundation

public struct MediaWICError: Error {
    public let hresult: Int32
}

/// Windows Imaging Component uses software decoders and the installed HEIF codec.
public struct MediaWIC: MediaImageCodec {
    private let scratch: URL
    public init(scratch: URL = FileManager.default.temporaryDirectory) { self.scratch = scratch }

    public func decode(_ file: URL) throws -> MediaImage {
        var width: UInt32 = 0, height: UInt32 = 0
        var pixels: UnsafeMutablePointer<UInt32>?
        let result = Array(file.path.utf16).withTerminator { path in
            visor_decode_image(path, &width, &height, &pixels)
        }
        guard result >= 0, let pixels else { throw MediaWICError(hresult: result) }
        defer { visor_image_free(pixels) }
        let values = Array(UnsafeBufferPointer(start: pixels, count: Int(width) * Int(height)))
        return try MediaImage(width: Int(width), height: Int(height), pixels: values)
    }

    public func jpeg(_ image: MediaImage, quality: Int, metadata: [String: String],
                     copyingFrom: URL?) throws -> Data {
        let width = try pixelDimension(image.width)
        let height = try pixelDimension(image.height)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        let file = scratch.appendingPathComponent(UUID().uuidString + ".jpg")
        defer { try? FileManager.default.removeItem(at: file) }
        let tags = Self.tagPaths.compactMap { key, path in metadata[key].map { (path, $0) } }
        let rawTags = tags.map { key, value in
            let utf16 = Array(key.utf16) + [0]
            let utf8 = value.utf8CString
            let path = UnsafeMutablePointer<UInt16>.allocate(capacity: utf16.count)
            let text = UnsafeMutablePointer<CChar>.allocate(capacity: utf8.count)
            utf16.withUnsafeBufferPointer { path.initialize(from: $0.baseAddress!, count: $0.count) }
            utf8.withUnsafeBufferPointer { text.initialize(from: $0.baseAddress!, count: $0.count) }
            return VisorExifText(path: UnsafePointer(path), value: UnsafePointer(text))
        }
        defer {
            for tag in rawTags {
                tag.path.deallocate()
                tag.value.deallocate()
            }
        }
        let result = Array(file.path.utf16).withTerminator { path in
            func encode(source: UnsafePointer<UInt16>?) -> Int32 {
                visor_encode_jpeg(path, width, height, image.pixels, Float(quality) / 100,
                                  source, rawTags, UInt32(rawTags.count))
            }
            if let copyingFrom {
                return Array(copyingFrom.path.utf16).withTerminator { encode(source: $0) }
            }
            return encode(source: nil)
        }
        guard result >= 0 else { throw MediaWICError(hresult: result) }
        return try Data(contentsOf: file)
    }

    private static let tagPaths = [
        "DateTime": "/app1/ifd/{ushort=306}",
        "DateTimeOriginal": "/app1/ifd/exif/{ushort=36867}",
        "DateTimeDigitized": "/app1/ifd/exif/{ushort=36868}",
        "OffsetTime": "/app1/ifd/exif/{ushort=36880}",
        "OffsetTimeOriginal": "/app1/ifd/exif/{ushort=36881}",
        "OffsetTimeDigitized": "/app1/ifd/exif/{ushort=36882}",
        "SubSecTimeOriginal": "/app1/ifd/exif/{ushort=37521}",
        "Software": "/app1/ifd/{ushort=305}",
        "GPSLatitudeRef": "/app1/ifd/gps/{ushort=1}",
        "GPSLatitude": "/app1/ifd/gps/{ushort=2}",
        "GPSLongitudeRef": "/app1/ifd/gps/{ushort=3}",
        "GPSLongitude": "/app1/ifd/gps/{ushort=4}",
    ]

    private func pixelDimension(_ size: Int) throws -> UInt32 {
        guard let dimension = UInt32(exactly: size) else {
            throw ProtocolError.invalidArgument("Image exceeds WIC dimensions")
        }
        return dimension
    }

    public func transform(_ image: MediaImage, degrees: Float, scale: Float, offsetX: Float,
                          offsetY: Float, width: Int, height: Int) throws -> MediaImage {
        guard degrees.isFinite, scale.isFinite, scale > 0, offsetX.isFinite, offsetY.isFinite,
              width > 0, height > 0, width <= Int.max / height else {
            throw ProtocolError.invalidArgument("Invalid image transformation")
        }
        let sw = Double(image.width), sh = Double(image.height)
        let radians = Double(degrees) * .pi / 180
        let c = cos(radians), s = sin(radians)
        let xCenter = offsetX == 0 && width == image.height && height == image.width && scale == 1
            ? Double(width) / 2 : sw / 2
        let yCenter = offsetY == 0 && width == image.height && height == image.width && scale == 1
            ? Double(height) / 2 : sh / 2
        var output: [UInt32] = []
        output.reserveCapacity(width * height)
        for y in 0..<height {
            let dy = (Double(y) + 0.5 - Double(offsetY) - yCenter) / Double(scale)
            for x in 0..<width {
                let dx = (Double(x) + 0.5 - Double(offsetX) - xCenter) / Double(scale)
                output.append(Self.sample(image, x: dx * c + dy * s + sw / 2 - 0.5,
                                          y: dy * c - dx * s + sh / 2 - 0.5))
            }
        }
        return try MediaImage(width: width, height: height, pixels: output)
    }

    private static func sample(_ image: MediaImage, x: Double, y: Double) -> UInt32 {
        guard x >= -0.5, x <= Double(image.width) - 0.5,
              y >= -0.5, y <= Double(image.height) - 0.5 else { return 0 }
        let sx = max(0, min(x, Double(image.width - 1)))
        let sy = max(0, min(y, Double(image.height - 1)))
        let left = Int(sx), top = Int(sy)
        let right = min(left + 1, image.width - 1), bottom = min(top + 1, image.height - 1)
        let u = sx - Double(left), v = sy - Double(top)
        let a = image.pixels[top * image.width + left], b = image.pixels[top * image.width + right]
        let c = image.pixels[bottom * image.width + left], d = image.pixels[bottom * image.width + right]
        var pixel: UInt32 = 0
        for shift in [0, 8, 16, 24] {
            let ab = Double(a >> shift & 255) * (1 - u) + Double(b >> shift & 255) * u
            let cd = Double(c >> shift & 255) * (1 - u) + Double(d >> shift & 255) * u
            pixel |= UInt32((ab * (1 - v) + cd * v).rounded()) << shift
        }
        return pixel
    }
}

private extension Array where Element == UInt16 {
    func withTerminator<R>(_ body: (UnsafePointer<UInt16>) -> R) -> R {
        (self + [0]).withUnsafeBufferPointer { body($0.baseAddress!) }
    }
}
#endif
