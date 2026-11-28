import CoreImage
import CoreMedia
import CoreVideo
import LensBridgeMediaSample
import XCTest

final class MovingSourceTests: XCTestCase {
    private enum Source { case front, back }
    private let width = 32
    private let height = 16

    private func makeSample(_ source: Source, frame: Int, pts: Int64) throws -> CMSampleBuffer {
        var storage: CVPixelBuffer?
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        let allocation = CVPixelBufferCreate(nil, width, height, format, nil, &storage)
        XCTAssertEqual(allocation, kCVReturnSuccess)
        let image = try XCTUnwrap(storage)
        let lock = CVPixelBufferLockBaseAddress(image, [])
        guard lock == kCVReturnSuccess else { throw NSError(domain: "CVPixelBuffer", code: Int(lock)) }
        do {
            defer { CVPixelBufferUnlockBaseAddress(image, []) }
            let y = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 0))
            let yStride = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
            let column = source == .front ? frame % width : width - 1 - frame % width
            for row in 0..<height {
                let pixels = y.advanced(by: row * yStride).assumingMemoryBound(to: UInt8.self)
                pixels.initialize(repeating: 64, count: yStride)
                pixels[column] = 168
            }
            let uv = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(image, 1))
            let uvStride = CVPixelBufferGetBytesPerRowOfPlane(image, 1)
            for row in 0..<(height / 2) {
                let pixels = uv.advanced(by: row * uvStride).assumingMemoryBound(to: UInt8.self)
                for x in stride(from: 0, to: width, by: 2) {
                    pixels[x] = source == .front ? 96 : 176
                    pixels[x + 1] = source == .front ? 176 : 96
                }
            }
        }
        CVBufferSetAttachment(image, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_709_2, .shouldPropagate)
        return try XCTUnwrap(LensBridgeMediaSample.makeNV12(imageBuffer: image, timestampNanoseconds: pts))
    }

    func testConsumerRendersMovingFrontBackFrontWithoutReplayingThePreviousFrontFrame() throws {
        let context = CIContext()
        let colourSpace = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        var lastPTS = CMTime.invalid
        for tick in 0..<60 {
            try autoreleasepool {
                let time = Int64(tick) * 33_333_333
                let front = try makeSample(.front, frame: tick, pts: time + 2)
                let back = try makeSample(.back, frame: tick, pts: time + 11)
                let watchingBack = (20..<40).contains(tick)
                let selected = watchingBack ? back : front
                let pts = CMSampleBufferGetPresentationTimeStamp(selected)
                XCTAssertEqual(pts, CMTime(value: time + (watchingBack ? 11 : 2), timescale: 1_000_000_000))
                if lastPTS.isValid { XCTAssertGreaterThan(CMTimeCompare(pts, lastPTS), 0) }
                lastPTS = pts

                let image = CIImage(cvPixelBuffer: try XCTUnwrap(CMSampleBufferGetImageBuffer(selected)))
                var rgba = [UInt8](repeating: 0, count: width * height * 4)
                try rgba.withUnsafeMutableBytes { output in
                    context.render(image, toBitmap: try XCTUnwrap(output.baseAddress), rowBytes: width * 4,
                                   bounds: image.extent, format: .RGBA8, colorSpace: colourSpace)
                }
                let offsets = (0..<width).map { (height / 2 * width + $0) * 4 }
                let greens = offsets.map { Int(rgba[$0 + 1]) }
                let brightest = try XCTUnwrap(greens.max())
                let darkest = try XCTUnwrap(greens.min())
                XCTAssertGreaterThan(brightest - darkest, 45, "Marker contrast at tick \(tick)")
                let expectedColumn = watchingBack ? width - 1 - tick % width : tick % width
                let measuredColumn = try XCTUnwrap(greens.firstIndex(of: brightest))
                XCTAssertEqual(measuredColumn, expectedColumn, "Marker column at tick \(tick)")
                XCTAssertTrue(offsets.allSatisfy { offset in
                    let redMinusBlue = Int(rgba[offset]) - Int(rgba[offset + 2])
                    return watchingBack ? redMinusBlue < -45 : redMinusBlue > 45
                }, "Source colour at tick \(tick)")
                if [0, 19, 20, 39, 40, 59].contains(tick) {
                    let marker = offsets[measuredColumn]
                    let redMinusBlue = Int(rgba[marker]) - Int(rgba[marker + 2])
                    let observedChannel = redMinusBlue > 45 ? "FRONT" : (redMinusBlue < -45 ? "BACK" : "UNKNOWN")
                    let selectedChannel = watchingBack ? "BACK" : "FRONT"
                    print("FrameReadback tick=\(tick) selected=\(selectedChannel) observed=\(observedChannel) "
                          + "pts=\(pts.value)/\(pts.timescale) column=\(measuredColumn) redMinusBlue=\(redMinusBlue)")
                }
            }
        }
    }
}
