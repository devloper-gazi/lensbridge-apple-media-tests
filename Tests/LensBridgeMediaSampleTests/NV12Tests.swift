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

    func testInvalidatingOneOfTwoSimultaneousSamplesPreservesTheOtherImage() throws {
        func sample(luma: UInt8) throws -> CMSampleBuffer {
            let image = try makeImage(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange)
            let status = CVPixelBufferLockBaseAddress(image, [])
            guard status == kCVReturnSuccess else { throw NSError(domain: "CVPixelBuffer", code: Int(status)) }
            do {
                defer { CVPixelBufferUnlockBaseAddress(image, []) }
                let plane = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
                plane.storeBytes(of: luma, as: UInt8.self)
            }
            return try XCTUnwrap(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: 42))
        }

        func firstLuma(_ sample: CMSampleBuffer) throws -> UInt8 {
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(sample))
            let status = CVPixelBufferLockBaseAddress(image, .readOnly)
            guard status == kCVReturnSuccess else { throw NSError(domain: "CVPixelBuffer", code: Int(status)) }
            defer { CVPixelBufferUnlockBaseAddress(image, .readOnly) }
            return try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0)).load(as: UInt8.self)
        }

        let front = try sample(luma: 61)
        let back = try sample(luma: 187)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(front), CMSampleBufferGetPresentationTimeStamp(back))
        XCTAssertEqual(try firstLuma(front), 61)
        XCTAssertEqual(try firstLuma(back), 187)
        XCTAssertEqual(CMSampleBufferInvalidate(front), noErr)
        XCTAssertFalse(CMSampleBufferIsValid(front))
        let replacement = try sample(luma: 209)
        XCTAssertTrue(CMSampleBufferIsValid(back))
        XCTAssertTrue(CMSampleBufferIsValid(replacement))
        XCTAssertFalse(CMSampleBufferIsValid(front))
        XCTAssertEqual(try firstLuma(back), 187)
        XCTAssertEqual(try firstLuma(replacement), 209)
    }

    func testBGRARejected() throws {
        let image = try makeImage(kCVPixelFormatType_32BGRA)
        XCTAssertNil(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: 0))
    }
}
