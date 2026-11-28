import AVFoundation
#if os(iOS)
import UIKit
import CryptoKit
#endif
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

    #if os(iOS)
    @MainActor func testNativeRendererDisplaysEachSelectedSourceAndClearsOnStop() async throws {
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive })
        let oldWindow = scene.windows.first { $0.isKeyWindow }
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        let layer = AVSampleBufferDisplayLayer()
        layer.frame = controller.view.bounds
        layer.videoGravity = .resize
        controller.view.layer.addSublayer(layer)
        CATransaction.flush()
        defer {
            layer.removeFromSuperlayer()
            window.isHidden = true
            oldWindow?.makeKey()
        }
        let context = CIContext()
        let space = try XCTUnwrap(CGColorSpace(name: CGColorSpace.sRGB))
        let fm = FileManager.default
        let folder = try XCTUnwrap(fm.urls(for: .documentDirectory, in: .userDomainMask).first)
            .appendingPathComponent("MediaDisplayCheck")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)

        let screenRequest = folder.appendingPathComponent("request.txt")
        defer { try? fm.removeItem(at: screenRequest) }
        var deliveredRequest = ""
        func screenshot() async throws -> Data {
            let id = UUID().uuidString
            let result = folder.appendingPathComponent(id + ".png")
            try Data(id.utf8).write(to: screenRequest, options: .atomic)
            defer { try? fm.removeItem(at: result) }
            let end = ProcessInfo.processInfo.systemUptime + 18
            repeat {
                if fm.fileExists(atPath: result.path) {
                    let data = try Data(contentsOf: result)
                    deliveredRequest = id
                    return data
                }
                try await Task.sleep(nanoseconds: 80_000_000)
            } while ProcessInfo.processInfo.systemUptime < end
            throw NSError(domain: "SimulatorScreen", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "No screenshot for the current simulator request"])
        }

        func attach(_ data: Data, name: String) {
            let file = XCTAttachment(data: data, uniformTypeIdentifier: "public.png")
            file.name = name
            file.lifetime = .keepAlways
            add(file)
        }

        func middleRow(_ data: Data) throws -> [UInt8] {
            let screen = try XCTUnwrap(CIImage(data: data))
            let small = screen.transformed(by: CGAffineTransform(scaleX: CGFloat(width) / screen.extent.width,
                                                                  y: CGFloat(height) / screen.extent.height))
            var row = [UInt8](repeating: 0, count: width * 4)
            try row.withUnsafeMutableBytes { output in
                context.render(small, toBitmap: try XCTUnwrap(output.baseAddress), rowBytes: width * 4,
                               bounds: CGRect(x: 0, y: height / 2, width: width, height: 1),
                               format: .RGBA8, colorSpace: space)
            }
            return row
        }

        func confirm(_ image: Data, stage: String, matches: ([UInt8]) -> Bool) async throws {
            let id = deliveredRequest
            let request = folder.appendingPathComponent("confirm.txt")
            let recordURL = folder.appendingPathComponent(id + ".discovery.json")
            let secondURL = folder.appendingPathComponent(id + ".after.png")
            let errorURL = folder.appendingPathComponent(id + ".discovery-error.txt")
            let clientRequest = folder.appendingPathComponent("foreground-client.txt")
            let checkClient = stage == "source-7" || stage == "source-13"
            if checkClient { try Data(id.utf8).write(to: clientRequest, options: .atomic) }
            try Data(id.utf8).write(to: request, options: .atomic)
            defer {
                for url in [screenRequest, request, recordURL, secondURL, errorURL, clientRequest] { try? fm.removeItem(at: url) }
            }
            let deadline = ProcessInfo.processInfo.systemUptime + (checkClient ? 80 : 45)
            while !fm.fileExists(atPath: recordURL.path) && ProcessInfo.processInfo.systemUptime < deadline {
                if let message = try? String(contentsOf: errorURL, encoding: .utf8) {
                    throw NSError(domain: "SimulatorCameraDiscovery", code: 1,
                                  userInfo: [NSLocalizedDescriptionKey: message])
                }
                try await Task.sleep(nanoseconds: 80_000_000)
            }
            let data = try Data(contentsOf: recordURL)
            let record = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(record["requestId"] as? String, id)
            if checkClient {
                let client = try XCTUnwrap(record["foregroundCameraClient"] as? [String: Any])
                XCTAssertEqual(client["request"] as? String, id)
                XCTAssertEqual(client["bundle"] as? String, "dev.lensbridge.tests.ordinarycamera")
                XCTAssertEqual(client["foregroundBefore"] as? Bool, true)
                XCTAssertEqual(client["foregroundAfter"] as? Bool, true)
                XCTAssertNotEqual(try XCTUnwrap(client["pid"] as? Int), Int(ProcessInfo.processInfo.processIdentifier))
                let permission = try XCTUnwrap(client["authorizationAfter"] as? String)
                let devices = try XCTUnwrap(client["defaults"] as? [String: [String: Any]])
                for key in ["front", "back", "video"] {
                    let value = try XCTUnwrap(devices[key])
                    let outcome = try XCTUnwrap(value["outcome"] as? String)
                    let frames = try XCTUnwrap(value["frames"] as? Int)
                    if value["device"] is NSNull {
                        XCTAssertEqual(outcome, "noDevice")
                        XCTAssertEqual(value["startRunningCalled"] as? Bool, false)
                        XCTAssertEqual(frames, 0)
                    } else if permission == "authorized" {
                        XCTAssertNotEqual(outcome, "permissionUnavailable")
                        XCTAssertNotEqual(outcome, "noDevice")
                    }
                    print("ForegroundCameraClient stage=\(stage) permission=\(permission) input=\(key) outcome=\(outcome) frames=\(frames)")
                }
            }
            let second = try Data(contentsOf: secondURL)
            func sha(_ bytes: Data) -> String {
                SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            }
            XCTAssertEqual(record["beforeSHA256"] as? String, sha(image))
            XCTAssertEqual(record["afterSHA256"] as? String, sha(second))
            let times = try ["beforeEndNs", "probeStartNs", "probeEndNs", "afterStartNs"].map {
                try XCTUnwrap(record[$0] as? NSNumber).int64Value
            }
            XCTAssertTrue(times[0] <= times[1] && times[1] < times[2] && times[2] <= times[3])
            attach(image, name: stage)
            attach(second, name: "after-discovery-" + stage)
            let report = XCTAttachment(data: data, uniformTypeIdentifier: "public.json")
            report.name = "discovery-" + stage
            report.lifetime = .keepAlways
            add(report)
            let row = try middleRow(second)
            XCTAssertTrue(matches(row), "The visible sample changed while the separate camera query ran: " + stage)
            let inventory = try XCTUnwrap(record["inventory"] as? [String: Any])
            let defaults = try XCTUnwrap(inventory["defaults"] as? [String: Any])
            for key in ["front", "back", "video"] { XCTAssertNotNil(defaults[key]) }
            let count = try XCTUnwrap(inventory["deviceCount"] as? Int)
            let named = try XCTUnwrap(inventory["lensBridgeNamedDeviceFound"] as? Bool)
            let pid = try XCTUnwrap(inventory["pid"] as? Int)
            XCTAssertNotEqual(pid, Int(ProcessInfo.processInfo.processIdentifier))
            XCTAssertEqual(inventory["permissionRequested"] as? Bool, false)
            XCTAssertEqual(inventory["captureSessionStarted"] as? Bool, false)
            print("CameraDiscovery stage=\(stage) devices=\(count) lensBridgeNamed=\(named) front=\(defaults["front"] is NSNull ? "none" : "present") back=\(defaults["back"] is NSNull ? "none" : "present")")
        }

        func brightest(_ row: [UInt8]) -> Int {
            row.indices.filter { $0 % 4 != 3 }.map { Int(row[$0]) }.max() ?? 255
        }

        func marker(_ row: [UInt8]) -> (column: Int, colour: Int, contrast: Int) {
            let green = (0..<width).map { Int(row[$0 * 4 + 1]) }
            let column = green.indices.max(by: { green[$0] < green[$1] }) ?? 0
            return (column, Int(row[column * 4]) - Int(row[column * 4 + 2]), green[column] - (green.min() ?? 0))
        }

        func clear(_ stage: String) async throws {
            if #available(iOS 17, *) {
                await layer.sampleBufferRenderer.flush(removingDisplayedImage: true)
            } else {
                layer.flushAndRemoveImage()
            }
            var blackScreens = 0
            let end = ProcessInfo.processInfo.systemUptime + 8
            repeat {
                let shot = try await screenshot()
                let row = try middleRow(shot)
                let maximum = brightest(row)
                blackScreens = maximum <= 16 ? blackScreens + 1 : 0
                if blackScreens == 2 {
                    try await confirm(shot, stage: stage) { brightest($0) <= 16 }
                    print("NativeDisplay clear=\(stage) maxRGB=\(maximum) consecutiveBlackScreens=2")
                    return
                }
            } while ProcessInfo.processInfo.systemUptime < end
            XCTFail("The simulator continued showing an image after \(stage)")
        }

        func observe(_ source: Source, tick: Int) async throws {
            let start: Int64 = source == .front ? 900_000_000_000 : 450_000_000_000
            let sample = try makeSample(source, frame: tick, pts: start + Int64(tick) * 33_333_333)
            XCTAssertTrue(LensBridgeMediaSample.requestImmediateDisplay(of: sample))
            if #available(iOS 17, *) { layer.sampleBufferRenderer.enqueue(sample) }
            else { layer.enqueue(sample) }
            let expected = source == .front ? tick % width : width - 1 - tick % width
            let end = ProcessInfo.processInfo.systemUptime + 8
            var last: Data?
            var diagnostic = ""
            repeat {
                let shot = try await screenshot()
                last = shot
                let row = try middleRow(shot)
                let (column, colour, contrast) = marker(row)
                diagnostic = "column=\(column) redMinusBlue=\(colour) contrast=\(contrast)"
                if (source == .front && colour < -45) || (source == .back && colour > 45) {
                    attach(shot, name: "wrong-source-\(tick)")
                    XCTFail("Opposite source on the simulator display at \(tick): \(diagnostic)")
                    return
                }
                if abs(colour) > 45 && column == expected && contrast > 45 {
                    try await confirm(shot, stage: "source-\(tick)") { nextRow in
                        let next = marker(nextRow)
                        let selected = source == .front ? next.colour > 45 : next.colour < -45
                        return selected && next.column == expected && next.contrast > 45
                    }
                    print("NativeDisplay tick=\(tick) observed=\(colour > 45 ? "FRONT" : "BACK") \(diagnostic)")
                    return
                }
            } while ProcessInfo.processInfo.systemUptime < end
            if let last { attach(last, name: "missing-source-\(tick)") }
            XCTFail("No displayed marker at column \(expected) for tick \(tick): \(diagnostic)")
        }
        try await observe(.front, tick: 2)
        try await observe(.front, tick: 7)
        try await clear("front-to-back")
        try await observe(.back, tick: 10)
        try await observe(.back, tick: 13)
        try await clear("back-to-front")
        try await observe(.front, tick: 17)
        try await clear("stop")
    }

    #endif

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
