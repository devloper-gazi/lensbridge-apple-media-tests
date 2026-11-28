import AVFoundation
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
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]] as CFDictionary
        let allocation = CVPixelBufferCreate(nil, width, height, format, attributes, &storage)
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

    func testImmediateDisplayPreservesTimeAndOnlyChangesTheChosenValidSample() throws {
        let front = try makeSample(.front, frame: 3, pts: 91_000_000_000)
        let back = try makeSample(.back, frame: 5, pts: 12)
        func immediate(_ sample: CMSampleBuffer) -> Bool {
            guard let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [NSDictionary]
            else { return false }
            return entries.first?[kCMSampleAttachmentKey_DisplayImmediately] as? Bool == true
        }
        XCTAssertFalse(immediate(front))
        let image = try XCTUnwrap(CMSampleBufferGetImageBuffer(front))
        XCTAssertTrue(LensBridgeMediaSample.requestImmediateDisplay(of: front))
        XCTAssertTrue(immediate(front))
        XCTAssertFalse(immediate(back))
        XCTAssertTrue(CMSampleBufferGetImageBuffer(front) === image)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(front), CMTime(value: 91_000_000_000, timescale: 1_000_000_000))
        CMSampleBufferInvalidate(front)
        XCTAssertFalse(LensBridgeMediaSample.requestImmediateDisplay(of: front))
        XCTAssertTrue(LensBridgeMediaSample.requestImmediateDisplay(of: back))
    }

    @MainActor func testNativeRendererDisplaysEachSelectedSourceAndClearsOnStop() async throws {
        guard #available(iOS 17.4, macOS 14.4, *) else {
            throw XCTSkip("Displayed pixel buffer readback requires iOS 17.4 or newer")
        }
        let layer = AVSampleBufferDisplayLayer()
        let renderer = layer.sampleBufferRenderer
        let clock = AVSampleBufferRenderSynchronizer()
        clock.addRenderer(renderer)
        clock.setRate(1, time: .zero)
        let context = CIContext()
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))

        func clear() async {
            let flushed = expectation(description: "The native video renderer completed its flush")
            renderer.flush(removingDisplayedImage: true) { flushed.fulfill() }
            await fulfillment(of: [flushed], timeout: 6)
            XCTAssertNil(renderer.displayedPixelBuffer())
        }

        func observe(_ source: Source, tick: Int) async throws {
            // Each source has its own clock, both far in the future of the synchronizer.
            let start: Int64 = source == .front ? 900_000_000_000 : 450_000_000_000
            let sample = try makeSample(source, frame: tick, pts: start + Int64(tick) * 33_333_333)
            XCTAssertTrue(LensBridgeMediaSample.requestImmediateDisplay(of: sample))
            renderer.enqueue(sample)
            let expected = source == .front ? tick % width : width - 1 - tick % width
            let end = ProcessInfo.processInfo.systemUptime + 5
            repeat {
                if renderer.status == .failed {
                    throw renderer.error ?? NSError(domain: "NativeSampleRenderer", code: 1)
                }
                if let displayed = renderer.displayedPixelBuffer() {
                    let image = CIImage(cvPixelBuffer: displayed)
                    XCTAssertEqual(Int(image.extent.width), width)
                    var row = [UInt8](repeating: 0, count: width * 4)
                    try row.withUnsafeMutableBytes { output in
                        context.render(image, toBitmap: try XCTUnwrap(output.baseAddress), rowBytes: width * 4,
                                       bounds: CGRect(x: 0, y: height / 2, width: width, height: 1),
                                       format: .RGBA8, colorSpace: space)
                    }
                    let green = (0..<width).map { Int(row[$0 * 4 + 1]) }
                    let column = try XCTUnwrap(green.indices.max(by: { green[$0] < green[$1] }))
                    let colour = Int(row[column * 4]) - Int(row[column * 4 + 2])
                    let matches = source == .front ? colour > 45 : colour < -45
                    XCTAssertTrue(matches, "Displayed the other source after the renderer was cleared")
                    if matches && column == expected && green[column] - (green.min() ?? 0) > 45 {
                        print("NativeDisplay tick=\(tick) observed=\(colour > 45 ? "FRONT" : "BACK") column=\(column) redMinusBlue=\(colour)")
                        return
                    }
                }
                try await Task.sleep(nanoseconds: 20_000_000)
            } while ProcessInfo.processInfo.systemUptime < end
            XCTFail("No displayed marker at column \(expected) for tick \(tick)")
        }
        try await observe(.front, tick: 2)
        try await observe(.front, tick: 7)
        await clear()
        try await observe(.back, tick: 10)
        try await observe(.back, tick: 13)
        await clear()
        try await observe(.front, tick: 17)
        await clear()
        print("NativeDisplay stop clear completed")
        withExtendedLifetime(layer) {}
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
