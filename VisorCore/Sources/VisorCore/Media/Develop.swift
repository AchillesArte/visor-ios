import Foundation

public struct MediaImage: Equatable {
    public let width, height: Int
    /// Row-major ARGB pixels. Each pixel keeps its alpha channel.
    public let pixels: [UInt32]

    public init(width: Int, height: Int, pixels: [UInt32]) throws {
        guard width > 0, height > 0, width <= Int.max / height, width * height == pixels.count else {
            throw ProtocolError.invalidArgument("Invalid image dimensions")
        }
        self.width = width
        self.height = height
        self.pixels = pixels
    }
}

public struct MediaCrop: Equatable {
    public let left, top, right, bottom: Float
    public static let full = Self(left: 0, top: 0, right: 1, bottom: 1)

    public init(left: Float, top: Float, right: Float, bottom: Float) {
        self.left = left
        self.top = top
        self.right = right
        self.bottom = bottom
    }
}

public protocol MediaImageCodec {
    func decode(_ file: URL) throws -> MediaImage
    func transform(_ image: MediaImage, degrees: Float, scale: Float, offsetX: Float,
                   offsetY: Float, width: Int, height: Int) throws -> MediaImage
    func jpeg(_ image: MediaImage, quality: Int, metadata: [String: String], copyingFrom: URL?) throws -> Data
}

public protocol MediaClipReader {
    /// A nil range selects the whole file. A range selects the MP4 embedded in a Motion Photo.
    func frameTimes(in file: URL, range: Range<Int64>?) throws -> [Int64]
    func frames(in file: URL, count: Int) throws -> [MediaImage]
    func frame(in file: URL, range: Range<Int64>?, nearestTo ptsUs: Int64) throws -> MediaImage?
}

public enum MediaDevelop {
    public static func exifOrientation(_ prefix: Data) -> Int {
        let data = Data(prefix.prefix(256 * 1024))
        guard let marker = data.range(of: Data([69, 120, 105, 102, 0, 0])) else { return 1 }
        let tiff = marker.upperBound
        guard tiff + 8 <= data.count else { return 1 }
        let little = data[tiff] == 73
        func u16(_ at: Int) -> Int {
            let a = Int(data[at]), b = Int(data[at + 1])
            return little ? a | (b << 8) : (a << 8) | b
        }
        let first = u16(tiff + 4), second = u16(tiff + 6)
        let offset = Int(Int32(truncatingIfNeeded: little ? first | second << 16 : first << 16 | second))
        let entries = tiff + offset
        guard entries >= tiff, entries + 2 <= data.count else { return 1 }
        let count = min(u16(entries), (data.count - entries - 2) / 12)
        for i in 0..<count {
            let entry = entries + 2 + i * 12
            if u16(entry) == 0x0112 { return u16(entry + 8) }
        }
        return 1
    }

    public static func decodeStill(_ file: URL, codec: MediaImageCodec) throws -> MediaImage {
        let bitmap = try codec.decode(file)
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        let orientation = exifOrientation(try input.read(upToCount: 256 * 1024) ?? Data())
        let degrees: Float
        switch orientation {
        case 6: degrees = 90
        case 3: degrees = 180
        case 8: degrees = 270
        default: return bitmap
        }
        let quarterTurn = degrees != 180
        if quarterTurn && bitmap.height > bitmap.width { return bitmap }
        return try codec.transform(bitmap, degrees: degrees, scale: 1, offsetX: 0, offsetY: 0,
                                   width: quarterTurn ? bitmap.height : bitmap.width,
                                   height: quarterTurn ? bitmap.width : bitmap.height)
    }

    public static func landscapeCrop(_ bitmap: MediaImage) throws -> MediaImage {
        guard bitmap.width < bitmap.height else { return bitmap }
        let band = bitmap.width * 3 / 4
        let top = (bitmap.height - band) / 2
        return try MediaImage(width: bitmap.width, height: band,
                              pixels: Array(bitmap.pixels[(top * bitmap.width)..<((top + band) * bitmap.width)]))
    }

    public static func coverScale(width: Float, height: Float, degrees: Float) -> Float {
        let radians = Double(abs(degrees)) * .pi / 180
        let c = Float(cos(radians)), s = Float(sin(radians))
        return max((width * c + height * s) / width, (width * s + height * c) / height)
    }

    public static func develop(_ bitmap: MediaImage, degrees: Float, crop: MediaCrop,
                               codec: MediaImageCodec) throws -> MediaImage {
        if degrees == 0 && crop == .full { return bitmap }
        let w = Float(bitmap.width), h = Float(bitmap.height)
        func dimension(_ size: Float) throws -> Int {
            guard size.isFinite, size < Float(Int32.max) else {
                throw ProtocolError.invalidArgument("Invalid developed image size")
            }
            return Int(max(1, (Double(size) + 0.5).rounded(.down)))
        }
        return try codec.transform(bitmap, degrees: degrees, scale: coverScale(width: w, height: h, degrees: degrees),
                                   offsetX: -crop.left * w, offsetY: -crop.top * h,
                                   width: dimension((crop.right - crop.left) * w),
                                   height: dimension((crop.bottom - crop.top) * h))
    }

    public static func frameTimes(_ file: URL, range: Range<Int64>? = nil, reader: MediaClipReader) -> [Int64] {
        (try? reader.frameTimes(in: file, range: range).prefix(while: { $0 >= 0 }).sorted()) ?? []
    }

    public static func clipFrame(_ file: URL, range: Range<Int64>, ptsUs: Int64,
                                 reader: MediaClipReader) throws -> MediaImage? {
        try reader.frame(in: file, range: range, nearestTo: ptsUs)
    }

    /// The image codec provides the same 27 × 36 filtered samples used for other image operations.
    public static func matchFrame(_ file: URL, still: MediaImage, reader: MediaClipReader,
                                  downsample: (MediaImage) throws -> MediaImage) -> (index: Int, ptsUs: Int64)? {
        let times = frameTimes(file, reader: reader)
        let count = min(times.count, 8)
        guard count > 0, let target = try? grey(downsample(still)),
              let frames = try? reader.frames(in: file, count: count) else { return nil }
        var best: (index: Int, ptsUs: Int64)?
        var least = Double.greatestFiniteMagnitude
        for (i, frame) in frames.prefix(count).enumerated() {
            guard let samples = try? grey(downsample(frame)), samples.count == target.count else { return nil }
            let error = zip(samples, target).reduce(0.0) { total, pair in
                let delta = pair.0 - pair.1
                return total + delta * delta
            }
            if error < least {
                least = error
                best = (i, times[i])
            }
        }
        return best
    }

    private static func grey(_ image: MediaImage) -> [Double] {
        let values = image.pixels.map {
            0.299 * Double(($0 >> 16) & 255) + 0.587 * Double(($0 >> 8) & 255) + 0.114 * Double($0 & 255)
        }
        let mean = values.reduce(0, +) / Double(values.count)
        let variance = values.reduce(0.0) { total, value in
            let difference = value - mean
            return total + difference * difference
        } / Double(values.count)
        let spread = max(sqrt(variance), 1e-6)
        return values.map { ($0 - mean) / spread }
    }

    public static func jpegWithExif(_ bitmap: MediaImage, copyingFrom: URL?, takenAtMs: Int64,
                                    location: (lat: Double, lon: Double)? = nil,
                                    zone: TimeZone = .current, codec: MediaImageCodec) throws -> Data {
        let date = Date(timeIntervalSince1970: Double(takenAtMs) / 1000)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.calendar = Calendar(identifier: .gregorian)
        format.timeZone = zone
        format.dateFormat = "yyyy:MM:dd HH:mm:ss"
        let time = format.string(from: date)
        let offset = abs(zone.secondsFromGMT(for: date)) / 60
        let sign = zone.secondsFromGMT(for: date) < 0 ? "-" : "+"
        let offsetText = sign + String(format: "%02d:%02d", offset / 60, offset % 60)
        var tags = ["DateTime": time, "DateTimeOriginal": time, "DateTimeDigitized": time,
                    "OffsetTime": offsetText, "OffsetTimeOriginal": offsetText, "OffsetTimeDigitized": offsetText,
                    "SubSecTimeOriginal": String(format: "%03d", Int(takenAtMs % 1000)), "Orientation": "1",
                    "PixelXDimension": String(bitmap.width), "PixelYDimension": String(bitmap.height), "Software": "Visor"]
        if let location, location.lat.isFinite, abs(location.lat) <= 90,
           location.lon.isFinite, abs(location.lon) <= 180 {
            tags["GPSLatitude"] = dms(location.lat)
            tags["GPSLongitude"] = dms(location.lon)
            tags["GPSLatitudeRef"] = location.lat >= 0 ? "N" : "S"
            tags["GPSLongitudeRef"] = location.lon >= 0 ? "E" : "W"
        }
        return try codec.jpeg(bitmap, quality: 95, metadata: tags, copyingFrom: copyingFrom)
    }

    private static func dms(_ coordinate: Double) -> String {
        let magnitude = abs(coordinate)
        let degrees = Int(magnitude)
        let minutes = Int((magnitude - Double(degrees)) * 60)
        let seconds = Int(((magnitude - Double(degrees) - Double(minutes) / 60) * 3_600_000 + 0.5).rounded(.down))
        return "\(degrees)/1,\(minutes)/1,\(seconds)/1000"
    }

    public static func motionPhoto(jpeg: Data, clip: Data, presentationUs: Int64) throws -> Data {
        let xmp = """
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Visor">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:GCamera="http://ns.google.com/photos/1.0/camera/"
            xmlns:Container="http://ns.google.com/photos/1.0/container/"
            xmlns:Item="http://ns.google.com/photos/1.0/container/item/"
           GCamera:MotionPhoto="1"
           GCamera:MotionPhotoVersion="1"
           GCamera:MotionPhotoPresentationTimestampUs="\(presentationUs)">
           <Container:Directory>
            <rdf:Seq>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="image/jpeg" Item:Semantic="Primary" Item:Length="0" Item:Padding="0"/>
             </rdf:li>
             <rdf:li rdf:parseType="Resource">
              <Container:Item Item:Mime="video/mp4" Item:Semantic="MotionPhoto" Item:Length="\(clip.count)" Item:Padding="0"/>
             </rdf:li>
            </rdf:Seq>
           </Container:Directory>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        """
        guard jpeg.count > 4, jpeg[jpeg.startIndex] == 255, jpeg[jpeg.startIndex + 1] == 216 else {
            throw ProtocolError.invalidArgument("not a JPEG")
        }
        var at = jpeg.startIndex + 2
        while at + 4 <= jpeg.endIndex, jpeg[at] == 255, jpeg[at + 1] & 0xf0 == 0xe0 {
            at += 2 + Int(jpeg[at + 2]) * 256 + Int(jpeg[at + 3])
        }
        guard at <= jpeg.endIndex else { throw ProtocolError.invalidArgument("Invalid JPEG segment") }
        let body = Data(("http://ns.adobe.com/xap/1.0/\0" + xmp).utf8)
        let length = body.count + 2
        var result = Data(jpeg[..<at])
        result.append(contentsOf: [255, 225, UInt8(length >> 8), UInt8(truncatingIfNeeded: length)])
        result.append(body)
        result.append(jpeg[at...])
        result.append(clip)
        return result
    }
}
