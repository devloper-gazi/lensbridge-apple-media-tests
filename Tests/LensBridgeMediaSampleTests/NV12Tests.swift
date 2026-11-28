import CoreMedia
import CoreVideo
import LensBridgeMediaSample
import XCTest

final class NV12Tests: XCTestCase {
    private func makeImage(_ format: OSType) throws -> CVPixelBuffer {
        var image: CVPixelBuffer?
        let attributes = [kCVPixelBufferBytesPerRowAlignmentKey as String: 64] as CFDictionary
        XCTAssertEqual(CVPixelBufferCreate(nil, 18, 10, format, attributes, &image), kCVReturnSuccess)
        return try XCTUnwrap(image)
    }

    func testReadySampleRetainsBothNV12RangesAndPlaneContents() throws {
        for format in [kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange] {
            let sample: CMSampleBuffer = try autoreleasepool {
                let image = try makeImage(format)
                XCTAssertEqual(CVPixelBufferLockBaseAddress(image, []), kCVReturnSuccess)
                do {
                    defer { CVPixelBufferUnlockBaseAddress(image, []) }
                    for plane in 0..<2 {
                        let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, plane))
                        let stride = CVPixelBufferGetBytesPerRowOfPlane(image, plane)
                        for row in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                            let start = base.advanced(by: stride * row).assumingMemoryBound(to: UInt8.self)
                            for column in 0..<18 { start[column] = UInt8(plane * 64 + row + column) }
                        }
                    }
                }
                let sample = try XCTUnwrap(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: 7))
                XCTAssertTrue(CMSampleBufferGetImageBuffer(sample) === image)
                return sample
            }
            XCTAssertTrue(CMSampleBufferDataIsReady(sample))
            XCTAssertEqual(CMSampleBufferGetNumSamples(sample), 1)
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), format)
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            XCTAssertEqual(CVPixelBufferLockBaseAddress(image, .readOnly), kCVReturnSuccess)
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            for plane in 0..<2 {
                let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, plane))
                for row in 0..<CVPixelBufferGetHeightOfPlane(image, plane) {
                    for column in 0..<18 {
                        let offset = row * CVPixelBufferGetBytesPerRowOfPlane(image, plane) + column
                        XCTAssertEqual(base.load(fromByteOffset: offset, as: UInt8.self), UInt8(plane * 64 + row + column))
                    }
                }
            }
        }
    }

    func testNanosecondsStayExactAcrossRepeatedAndLargeTimestamps() throws {
        let image = try makeImage(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
        for timestamp: Int64 in [0, 0, -123, 9_007_199_254_740_993] {
            let sample = try XCTUnwrap(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: timestamp))
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertEqual(pts.value, timestamp)
            XCTAssertEqual(pts.timescale, 1_000_000_000)
            var timing = CMSampleTimingInfo()
            XCTAssertEqual(CMSampleBufferGetSampleTimingInfo(sample, at: 0, timingInfoOut: &timing), noErr)
            XCTAssertFalse(timing.duration.isValid)
            XCTAssertFalse(timing.decodeTimeStamp.isValid)
        }
    }

    func testBGRARejected() throws {
        let image = try makeImage(kCVPixelFormatType_32BGRA)
        XCTAssertNil(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: 0))
    }
}
