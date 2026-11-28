import CoreImage
import CoreMedia
import CoreVideo
import LensBridgeMediaSample
import XCTest

final class FormatChangeTests: XCTestCase {
    private func sample(
        width: Int, height: Int, format: OSType, matrix: CFString, time: Int64 = 0,
        configure: ((CVPixelBuffer) -> Void)? = nil
    ) throws -> CMSampleBuffer {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(nil, width, height, format, nil, &buffer)
        XCTAssertEqual(status, kCVReturnSuccess)
        let image = try XCTUnwrap(buffer)
        let lock = CVPixelBufferLockBaseAddress(image, [])
        guard lock == kCVReturnSuccess else { throw NSError(domain: "CVPixelBuffer", code: Int(lock)) }
        do {
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            let luma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            for row in 0..<height {
                let pixels = luma.advanced(by: row * CVPixelBufferGetBytesPerRowOfPlane(image, 0))
                    .assumingMemoryBound(to: UInt8.self)
                for col in 0..<width {
                    pixels[col] = col < width / 2 ? 16 : 235
                }
            }
            let chroma = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 1))
            let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
            chroma.initializeMemory(as: UInt8.self, repeating: 128,
                                    count: chromaStride * CVPixelBufferGetHeightOfPlane(image, 1))
        }
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
        configure?(image)
        return try XCTUnwrap(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: time))
    }

    func testEachReplacementDescriptionMatchesOnlyItsOwnImageFormat() throws {
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let bt601 = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        let bt709 = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        // Each adjacent pair changes only one property. A cached description must fail the mismatch.
        let samples = try [
            sample(width: 16, height: 32, format: video, matrix: bt709),
            sample(width: 16, height: 32, format: video, matrix: bt601),
            sample(width: 16, height: 32, format: full, matrix: bt601),
            sample(width: 32, height: 16, format: full, matrix: bt601),
        ]
        for (index, sample) in samples.enumerated() {
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            for (otherIndex, other) in samples.enumerated() {
                let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(other))
                XCTAssertEqual(CMVideoFormatDescriptionMatchesImageBuffer(description, imageBuffer: image),
                               index == otherIndex, "description \(index), image \(otherIndex)")
            }
        }
    }

    func testCameraCanReuseDescriptionUntilColourFormatChanges() throws {
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let bt709 = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        let first = try sample(width: 32, height: 16, format: video, matrix: bt709)
        let previous = try XCTUnwrap(CMSampleBufferGetFormatDescription(first))
        let same = try sample(width: 32, height: 16, format: video, matrix: bt709)
        let different = try sample(width: 32, height: 16, format: video, matrix: kCVImageBufferYCbCrMatrix_ITU_R_601_4)
        for (original, matches) in [(same, true), (different, false)] {
            let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(original))
            let sample = try XCTUnwrap(LensBridgeMediaSample.makeNV12(
                imageBuffer: image, timestampNanoseconds: 19, reusingIfCompatible: previous))
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertEqual(description === previous, matches)
            XCTAssertTrue(CMVideoFormatDescriptionMatchesImageBuffer(description, imageBuffer: image))
            XCTAssertTrue(CMSampleBufferGetImageBuffer(sample) === image)
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample), CMTime(value: 19, timescale: 1_000_000_000))
        }
    }

    func testDisplayGeometryFollowsCleanApertureAndPixelAspectOnSourceChange() throws {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        let cropped = try sample(width: 32, height: 24, format: format, matrix: matrix) { image in
            let aperture = [
                kCVImageBufferCleanApertureWidthKey as String: 24,
                kCVImageBufferCleanApertureHeightKey as String: 16,
                kCVImageBufferCleanApertureHorizontalOffsetKey as String: 0,
                kCVImageBufferCleanApertureVerticalOffsetKey as String: 0,
            ] as CFDictionary
            let aspect = [
                kCVImageBufferPixelAspectRatioHorizontalSpacingKey as String: 2,
                kCVImageBufferPixelAspectRatioVerticalSpacingKey as String: 1,
            ] as CFDictionary
            CVBufferSetAttachment(image, kCVImageBufferCleanApertureKey, aperture, .shouldPropagate)
            CVBufferSetAttachment(image, kCVImageBufferPixelAspectRatioKey, aspect, .shouldPropagate)
        }
        let full = try sample(width: 32, height: 24, format: format, matrix: matrix, time: 33_333_333)

        func assertGeometry(_ sample: CMSampleBuffer, aperture: CGRect, displayAspect: CGFloat) throws {
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            let encoded = CMVideoFormatDescriptionGetDimensions(description)
            XCTAssertEqual(encoded.width, 32)
            XCTAssertEqual(encoded.height, 24)
            XCTAssertEqual(CMVideoFormatDescriptionGetCleanAperture(description, originIsAtTopLeft: true), aperture)
            let visible = CMVideoFormatDescriptionGetPresentationDimensions(
                description, usePixelAspectRatio: false, useCleanAperture: true)
            XCTAssertEqual(visible, aperture.size)
            let display = CMVideoFormatDescriptionGetPresentationDimensions(
                description, usePixelAspectRatio: true, useCleanAperture: true)
            XCTAssertGreaterThan(display.height, 0)
            XCTAssertEqual(display.width / display.height, displayAspect, accuracy: 0.0001)
        }

        let inset = CGRect(x: 4, y: 4, width: 24, height: 16)
        try assertGeometry(cropped, aperture: inset, displayAspect: 3)
        try assertGeometry(full, aperture: CGRect(x: 0, y: 0, width: 32, height: 24), displayAspect: 4.0 / 3.0)
        try assertGeometry(cropped, aperture: inset, displayAspect: 3)
    }

    func testNativeReadbackChangesBlackAndWhiteLevelsWhenTheSourceRangeChanges() throws {
        let context = CIContext(options: [.workingColorSpace: NSNull()])
        let matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        let video = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let full = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange

        func levels(_ sample: CMSampleBuffer) throws -> [Int] {
            let source = CIImage(cvPixelBuffer: try XCTUnwrap(CMSampleBufferGetImageBuffer(sample)))
            let width = Int(source.extent.width)
            let height = Int(source.extent.height)
            var rgba = [UInt8](repeating: 0, count: width * height * 4)
            try rgba.withUnsafeMutableBytes { bytes in
                context.render(source, toBitmap: try XCTUnwrap(bytes.baseAddress), rowBytes: width * 4,
                               bounds: source.extent, format: .RGBA8, colorSpace: nil)
            }
            let row = (height / 2) * width
            return [width / 4, width * 3 / 4].map { Int(rgba[(row + $0) * 4 + 1]) }
        }

        let first = try levels(sample(width: 16, height: 32, format: video, matrix: matrix, time: 0))
        let second = try levels(sample(width: 32, height: 16, format: full, matrix: matrix, time: 33_333_333))
        let third = try levels(sample(width: 16, height: 32, format: video, matrix: matrix, time: 66_666_666))
        XCTAssertLessThanOrEqual(first[0], 4)
        XCTAssertGreaterThanOrEqual(first[1], 250)
        XCTAssertGreaterThan(second[0] - first[0], 6)
        XCTAssertGreaterThan(first[1] - second[1], 6)
        XCTAssertEqual(first, third)
        print("NV12 green-channel dark/bright readback: 420v \(first), 420f \(second), fresh 420v \(third)")
    }
}
