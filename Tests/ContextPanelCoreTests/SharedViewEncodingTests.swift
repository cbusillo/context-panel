import CoreGraphics
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers
@testable import ContextPanelValidationGalleryUI

/// A 37x23 cell with opaque, semi-transparent and clear pixels, premultiplied like a drawn cell.
private func samplePixels() -> SharedViewEncoding.Pixels {
    let width = 37, height = 23
    var bytes = [UInt8]()
    for y in 0..<height {
        for x in 0..<width {
            let alpha = [255, 180, 64, 3, 0][(x + y) % 5]
            for straight in [x * 7 % 256, y * 11 % 256, (x * y) % 256] {
                bytes.append(UInt8((straight * alpha + 127) / 255))
            }
            bytes.append(UInt8(alpha))
        }
    }
    return SharedViewEncoding.Pixels(width: width, height: height, premultipliedRGBA: bytes)
}

/// Decodes PNG data with ImageIO into premultiplied RGBA.
private func decoded(_ data: Data, width: Int, height: Int) throws -> [UInt8] {
    let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
    let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
    #expect(image.width == width && image.height == height)
    var bytes = [UInt8](repeating: 0, count: width * height * 4)
    try bytes.withUnsafeMutableBytes { buffer in
        let context = try #require(CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
            bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
    }
    return bytes
}

private func largestDifference(_ a: [UInt8], _ b: [UInt8]) -> Int {
    zip(a, b).map { abs(Int($0) - Int($1)) }.max() ?? 0
}

// Breaks if the direct encoder writes a PNG that doesn't decode to the drawn pixels (#1271).
@Test func directPNGDecodesToTheDrawnPixels() throws {
    let pixels = samplePixels()
    let data = try #require(SharedViewEncoding.png(pixels))
    let round = try decoded(data, width: pixels.width, height: pixels.height)
    #expect(largestDifference(round, pixels.premultipliedRGBA) <= 1)
}

// Breaks if a fallback capture would differ from what the system encoder writes for the same drawing.
@Test func directPNGMatchesTheSystemEncodersPixels() throws {
    let pixels = samplePixels()
    let provider = try #require(CGDataProvider(data: Data(pixels.premultipliedRGBA) as CFData))
    let image = try #require(CGImage(width: pixels.width, height: pixels.height, bitsPerComponent: 8, bitsPerPixel: 32,
        bytesPerRow: pixels.width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
        bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
        provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent))
    let system = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(system, UTType.png.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, nil)
    #expect(CGImageDestinationFinalize(destination))

    let direct = try decoded(try #require(SharedViewEncoding.png(pixels)), width: pixels.width, height: pixels.height)
    let reference = try decoded(system as Data, width: pixels.width, height: pixels.height)
    #expect(largestDifference(direct, reference) <= 1)
}

// Breaks if a refused system encoding fails the capture instead of writing the pixels directly.
@Test func encodingFallsBackToTheDirectWriterAndSaysWhy() throws {
    var rescued: [String] = []
    let pixels = samplePixels()
    let result = SharedViewEncoding.encode(
        "drawing", system: { _ in nil }, pixels: { _ in pixels }, describe: { "the \($0)" },
        recovered: { rescued.append($0.description) })
    #expect(try result.get() == SharedViewEncoding.png(pixels))
    #expect(rescued == ["system encoder refused the drawing"])

    let unchanged = SharedViewEncoding.encode("drawing", system: { _ in Data([1]) }, pixels: { _ in pixels },
        describe: { $0 }, recovered: { rescued.append($0.description) })
    #expect(try unchanged.get() == Data([1]))
    #expect(rescued.count == 1)

    let failed = SharedViewEncoding.encode("drawing", system: { _ in nil }, pixels: { _ in nil }, describe: { "the \($0)" })
    guard case .failure(let failure) = failed else {
        Issue.record("Expected a failure without pixels")
        return
    }
    #expect(failure.description == "system encoder refused the drawing; pixels unavailable")
}
