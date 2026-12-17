import Compression
import Foundation

/// Encodes a drawn shared-view cell as PNG.
///
/// On hosted visionOS simulators the system PNG encoder sometimes refuses an ordinary 8-bit sRGB
/// image and keeps refusing in that test process, while the drawing itself is fine (#1271). When it
/// refuses, the cell's pixels are written as PNG here, without ImageIO. Reference comparison decodes
/// pixels, so the two encoders' different bytes don't matter.
public enum SharedViewEncoding {
    public struct Failure: Error, CustomStringConvertible {
        public let description: String
    }

    public struct Pixels {
        public let width: Int
        public let height: Int
        /// 8-bit RGBA with premultiplied alpha, rows tightly packed.
        public let premultipliedRGBA: [UInt8]

        public init(width: Int, height: Int, premultipliedRGBA: [UInt8]) {
            self.width = width
            self.height = height
            self.premultipliedRGBA = premultipliedRGBA
        }
    }

    /// `recovered` receives what the system encoder refused when the fallback writes the cell.
    public static func encode<Image>(
        _ image: Image,
        system: (Image) -> Data?,
        pixels: (Image) -> Pixels?,
        describe: (Image) -> String,
        recovered: (Failure) -> Void = { _ in }
    ) -> Result<Data, Failure> {
        if let data = system(image) { return .success(data) }
        let refused = "system encoder refused \(describe(image))"
        guard let pixels = pixels(image) else { return .failure(Failure(description: refused + "; pixels unavailable")) }
        guard let data = png(pixels) else { return .failure(Failure(description: refused + "; direct encoding failed")) }
        recovered(Failure(description: refused))
        return .success(data)
    }

    /// An 8-bit RGBA PNG with straight alpha, as the system encoder writes.
    public static func png(_ pixels: Pixels) -> Data? {
        let width = pixels.width, height = pixels.height
        guard width > 0, height > 0, pixels.premultipliedRGBA.count == width * height * 4 else { return nil }
        var raw = [UInt8]()
        raw.reserveCapacity(height * (width * 4 + 1))
        for row in 0..<height {
            raw.append(0) // filter: none
            for column in 0..<width {
                let start = (row * width + column) * 4
                let alpha = Int(pixels.premultipliedRGBA[start + 3])
                for channel in 0..<3 {
                    let value = Int(pixels.premultipliedRGBA[start + channel])
                    raw.append(alpha == 0 ? 0 : UInt8(min(255, (value * 255 + alpha / 2) / alpha)))
                }
                raw.append(UInt8(alpha))
            }
        }
        guard let deflated = deflate(raw) else { return nil }
        var zlib = Data([0x78, 0x01])
        zlib.append(deflated)
        zlib.append(bigEndian(adler32(raw)))

        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var header = bigEndian(UInt32(width))
        header.append(bigEndian(UInt32(height)))
        header.append(contentsOf: [8, 6, 0, 0, 0]) // 8-bit, RGBA, deflate, no filter method, no interlace
        png.append(chunk("IHDR", header))
        png.append(chunk("IDAT", zlib))
        png.append(chunk("IEND", Data()))
        return png
    }

    private static func deflate(_ input: [UInt8]) -> Data? {
        let capacity = input.count + input.count / 100 + 1024
        var output = [UInt8](repeating: 0, count: capacity)
        let written = input.withUnsafeBufferPointer { source in
            output.withUnsafeMutableBufferPointer { destination in
                // COMPRESSION_ZLIB is raw DEFLATE; the zlib header and checksum are added by the caller.
                compression_encode_buffer(destination.baseAddress!, capacity, source.baseAddress!, input.count,
                                          nil, COMPRESSION_ZLIB)
            }
        }
        return written == 0 ? nil : Data(output.prefix(written))
    }

    private static func chunk(_ type: String, _ body: Data) -> Data {
        var data = bigEndian(UInt32(body.count))
        var typed = Data(type.utf8)
        typed.append(body)
        data.append(typed)
        data.append(bigEndian(crc32(typed)))
        return data
    }

    private static func bigEndian(_ value: UInt32) -> Data {
        Data([UInt8(value >> 24 & 0xFF), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)])
    }

    private static func adler32(_ bytes: [UInt8]) -> UInt32 {
        var a: UInt32 = 1, b: UInt32 = 0
        for byte in bytes {
            a = (a + UInt32(byte)) % 65_521
            b = (b + a) % 65_521
        }
        return b << 16 | a
    }

    private static let crcTable: [UInt32] = (0..<256).map { index -> UInt32 in
        var value = UInt32(index)
        for _ in 0..<8 { value = value & 1 == 1 ? 0xEDB8_8320 ^ (value >> 1) : value >> 1 }
        return value
    }

    private static func crc32(_ data: Data) -> UInt32 {
        var crc: UInt32 = 0xFFFF_FFFF
        for byte in data { crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8) }
        return crc ^ 0xFFFF_FFFF
    }
}
