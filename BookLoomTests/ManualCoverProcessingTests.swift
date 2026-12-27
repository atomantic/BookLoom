import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import BookLoom

final class ManualCoverProcessingTests: XCTestCase {
    func test_compress_returnsNilForEmptyData() {
        XCTAssertNil(ManualCoverProcessing.compress(Data()))
    }

    func test_compress_returnsNilForNonImageData() {
        let bytes = Data("not an image".utf8)
        XCTAssertNil(ManualCoverProcessing.compress(bytes))
    }

    func test_compress_rejectsInputAboveCap() {
        let oversized = Data(repeating: 0xFF, count: ManualCoverProcessing.maxInputBytes + 1)
        XCTAssertNil(ManualCoverProcessing.compress(oversized))
    }

    func test_compress_downsamplesLargeImageWithinByteCap() throws {
        let original = try makeJPEG(pixelSize: 2400, quality: 0.95)
        XCTAssertGreaterThan(original.count, ManualCoverProcessing.maxOutputBytes,
                             "Test image should start above the byte cap to exercise downsampling")

        let compressed = try XCTUnwrap(ManualCoverProcessing.compress(original))
        XCTAssertLessThanOrEqual(compressed.count, ManualCoverProcessing.maxOutputBytes)

        let outSource = try XCTUnwrap(CGImageSourceCreateWithData(compressed as CFData, nil))
        let outImage = try XCTUnwrap(CGImageSourceCreateImageAtIndex(outSource, 0, nil))
        XCTAssertLessThanOrEqual(CGFloat(max(outImage.width, outImage.height)),
                                 ManualCoverProcessing.thumbnailPixelSize)
    }

    func test_compress_passesThroughSmallImage() throws {
        let bytes = try makeJPEG(pixelSize: 200, quality: 0.85)
        let compressed = try XCTUnwrap(ManualCoverProcessing.compress(bytes))
        XCTAssertLessThanOrEqual(compressed.count, ManualCoverProcessing.maxOutputBytes)
    }

    func test_decodeThumbnail_boundsLargeImageDimensions() throws {
        let bytes = try makeTestCoverPNG(pixelSize: 4000)
        XCTAssertLessThan(bytes.count, ManualCoverProcessing.maxOutputBytes,
                          "Synthetic PNG should be under the remote transfer cap")

        let maxPixelSize: CGFloat = 400
        let image = try XCTUnwrap(ManualCoverProcessing.decodeThumbnail(bytes, maxPixelSize: maxPixelSize))
        XCTAssertLessThanOrEqual(CGFloat(image.width), maxPixelSize)
        XCTAssertLessThanOrEqual(CGFloat(image.height), maxPixelSize)
    }

    func test_decodeThumbnail_refusesSourceAbovePixelLimitWithoutDecoding() throws {
        // 5100 × 5100 = 26.01 MP, above the 25 MP limit. A solid fill compresses
        // to a small file, like a crafted cover.
        let bytes = try makeTestCoverPNG(pixelSize: 5100)
        XCTAssertLessThan(bytes.count, ManualCoverProcessing.maxOutputBytes,
                          "Synthetic PNG should be small so only its dimensions are over the limit")

        XCTAssertNil(ManualCoverProcessing.decodeThumbnail(bytes, maxPixelSize: 400))
    }

    func test_decodeThumbnail_returnsNilForInvalidData() {
        XCTAssertNil(ManualCoverProcessing.decodeThumbnail(Data("not an image".utf8)))
    }

    func test_decodeThumbnail_returnsNilForUnrepresentablePixelLimit() throws {
        let bytes = try makeJPEG(pixelSize: 32, quality: 0.85)
        XCTAssertNil(ManualCoverProcessing.decodeThumbnail(bytes, maxPixelSize: .greatestFiniteMagnitude))
    }

    func test_coverDecoder_reusesThumbnailForSameURLAndPixelSize() async throws {
        let data = try makeTestCoverPNG(pixelSize: 64)
        let decoder = RemoteCoverImageDecoder()
        let url = URL(string: "https://covers.openlibrary.org/cover.png")!
        let firstLoad = decoder.beginLoad(for: url)
        let secondLoad = decoder.beginLoad(for: url)
        let first = await decoder.decode(data, for: url, maxPixelSize: 32, load: firstLoad)
        let cached = try XCTUnwrap(first)

        // The second request can reuse the already decoded CGImage even with no source bytes.
        let second = await decoder.decode(Data(), for: url, maxPixelSize: 32, load: secondLoad)
        XCTAssertTrue(second === cached)
        XCTAssertTrue(decoder.cachedImage(for: url, maxPixelSize: 32) === cached)
        XCTAssertNil(decoder.cachedImage(for: url, maxPixelSize: 64))
        XCTAssertEqual(cached.width, 32)

        decoder.endLoad(firstLoad)
        decoder.endLoad(secondLoad)
    }

    func test_coverDecoder_rejectsBytesFromInvalidatedLoad() async throws {
        let data = try makeTestCoverPNG(pixelSize: 64)
        let decoder = RemoteCoverImageDecoder()
        let url = BookCoverCache.manualCoverURL(identifier: "deleted")
        let load = decoder.beginLoad(for: url)

        decoder.removeManual(identifier: "deleted")

        let thumbnail = await decoder.decode(data, for: url, maxPixelSize: 32, load: load)
        XCTAssertNil(thumbnail)
        XCTAssertNil(decoder.cachedImage(for: url, maxPixelSize: 32))
    }

    private func makeJPEG(pixelSize: Int, quality: Double) throws -> Data {
        let width = pixelSize
        let height = pixelSize
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bytesPerRow = width * 4
        let bufferLength = bytesPerRow * height
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferLength)
        defer { buffer.deallocate() }

        // Pseudo-noise per pixel so the encoder cannot trivially compress it
        // away — that's the path that produces a > 700 KB JPEG at a moderate
        // pixel size and lets us exercise the downsample-and-recompress loop.
        for y in 0..<height {
            for x in 0..<width {
                let offset = (y * width + x) * 4
                buffer[offset]     = UInt8((x &* 71 ^ y &* 137) & 0xFF)
                buffer[offset + 1] = UInt8((x &* 197 ^ y &* 53) & 0xFF)
                buffer[offset + 2] = UInt8((x &+ y) & 0xFF)
                buffer[offset + 3] = 255
            }
        }

        let context = try XCTUnwrap(CGContext(
            data: buffer,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try XCTUnwrap(context.makeImage())
        let mutable = NSMutableData()
        let dest = try XCTUnwrap(
            CGImageDestinationCreateWithData(mutable as CFMutableData, UTType.jpeg.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(dest, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        return mutable as Data
    }
}

func makeTestCoverPNG(pixelSize: Int) throws -> Data {
    let context = try XCTUnwrap(CGContext(
        data: nil,
        width: pixelSize,
        height: pixelSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: CGColorSpaceCreateDeviceRGB(),
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ))
    context.setFillColor(CGColor(red: 0.28, green: 0.42, blue: 0.61, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: pixelSize, height: pixelSize))
    let image = try XCTUnwrap(context.makeImage())
    let mutable = NSMutableData()
    let destination = try XCTUnwrap(
        CGImageDestinationCreateWithData(mutable as CFMutableData, UTType.png.identifier as CFString, 1, nil)
    )
    CGImageDestinationAddImage(destination, image, nil)
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return mutable as Data
}
