import Foundation

public struct ImuSample {
    public let timeNs: Int64
    public let ax, ay, az, gx, gy, gz, dieC: Float
}

public struct FrameRecord {
    public let frame: Int
    public let timeNs, exposureNs: Int64
}

enum SensorRecords {
    static func read<T>(_ data: Data, magic: String, stride size: Int,
                        decode: (UnsafeRawBufferPointer, Int) -> T) -> [T]? {
        guard data.count >= 4, data.prefix(2).elementsEqual(magic.utf8),
              (data.count - 4).isMultiple(of: size) else { return nil }
        return data.withUnsafeBytes { bytes in
            stride(from: 4, to: bytes.count, by: size).map { decode(bytes, $0) }
        }
    }
}

public func readImu(_ data: Data) -> [ImuSample]? {
    SensorRecords.read(data, magic: "SI", stride: 38) { bytes, offset in
        func number(_ i: Int) -> Float {
            Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + i, as: UInt32.self)))
        }
        return ImuSample(timeNs: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 2, as: Int64.self)),
                         ax: number(10), ay: number(14), az: number(18), gx: number(22),
                         gy: number(26), gz: number(30), dieC: number(34))
    }
}

public func readFrames(_ data: Data) -> [FrameRecord]? {
    SensorRecords.read(data, magic: "SF", stride: 18) { bytes, offset in
        FrameRecord(frame: Int(UInt16(littleEndian: bytes.loadUnaligned(fromByteOffset: offset, as: UInt16.self))),
                    timeNs: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 2, as: Int64.self)),
                    exposureNs: Int64(littleEndian: bytes.loadUnaligned(fromByteOffset: offset + 10, as: Int64.self)))
    }
}
