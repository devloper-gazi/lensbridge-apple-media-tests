import CoreImage
import CoreMedia
import CoreVideo
import LensBridgeMediaSample
import XCTest

final class FormatChangeTests: XCTestCase {
    private func sample(
        width: Int, height: Int, format: OSType, matrix: CFString, time: Int64 = 0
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
