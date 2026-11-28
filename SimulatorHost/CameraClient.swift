import AVFoundation
import UIKit

#if !targetEnvironment(simulator)
#error("This test app runs only on the iOS simulator.")
#endif

private func permission() -> String {
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized: return "authorized"
    case .denied: return "denied"
    case .restricted: return "restricted"
    case .notDetermined: return "notDetermined"
    @unknown default: return "unknown"
    }
}

private final class FrameReader: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    let queue = DispatchQueue(label: "CameraClient.frames")
    let firstFrame = DispatchSemaphore(value: 0)
    private(set) var count = 0
    private(set) var firstSize: [Int] = []

    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let image = CMSampleBufferGetImageBuffer(sample) else { return }
        count += 1
        if count == 1 {
            firstSize = [CVPixelBufferGetWidth(image), CVPixelBufferGetHeight(image)]
            firstFrame.signal()
        }
    }
}

private func inspect(_ device: AVCaptureDevice?, allowed: Bool) -> [String: Any] {
    var result: [String: Any] = ["device": NSNull(), "startRunningCalled": false,
                                  "running": false, "frames": 0]
    guard let device else {
        result["outcome"] = "noDevice"
        return result
    }
    result["device"] = ["name": device.localizedName, "type": device.deviceType.rawValue,
                         "uniqueID": device.uniqueID, "position": device.position.rawValue]
    guard allowed else {
        result["outcome"] = "permissionUnavailable"
        return result
    }
    let session = AVCaptureSession()
    let output = AVCaptureVideoDataOutput()
    let reader = FrameReader()
    do {
        let input = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(input) else {
            result["outcome"] = "cannotAddInput"
            return result
        }
        session.addInput(input)
        guard session.canAddOutput(output) else {
            result["outcome"] = "cannotAddOutput"
            return result
        }
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(reader, queue: reader.queue)
        session.addOutput(output)
        result["startRunningCalled"] = true
        session.startRunning()
        result["running"] = session.isRunning
        _ = reader.firstFrame.wait(timeout: .now() + 3)
        session.stopRunning()
        output.setSampleBufferDelegate(nil, queue: nil)
        reader.queue.sync {
            result["frames"] = reader.count
            result["firstFrameSize"] = reader.firstSize
            result["outcome"] = reader.count > 0 ? "receivedFrame" : "noFrame"
        }
    } catch {
        result["outcome"] = "inputError"
        result["error"] = error.localizedDescription
    }
    return result
}

@main
final class CameraClient: UIResponder, UIApplicationDelegate {
    var window: UIWindow?
    private let label = UILabel()
    private var started = false

    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        let controller = UIViewController()
        controller.view.backgroundColor = .systemBackground
        label.frame = controller.view.bounds
        label.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        label.textAlignment = .center
        label.text = "Checking cameras"
        label.accessibilityIdentifier = "cameraReport"
        controller.view.addSubview(label)
        let window = UIWindow(frame: UIScreen.main.bounds)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        self.window = window
        return true
    }

    func applicationDidBecomeActive(_ application: UIApplication) {
        guard !started else { return }
        started = true
        let before = permission()
        if before == "notDetermined" {
            AVCaptureDevice.requestAccess(for: .video) { _ in
                DispatchQueue.main.async { self.measure(before: before) }
            }
        } else {
            measure(before: before)
        }
    }

    private func measure(before: String) {
        // Dismissing the system permission prompt can deliver its callback before activation.
        guard UIApplication.shared.applicationState == .active else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { self.measure(before: before) }
            return
        }
        let after = permission()
        let arguments = ProcessInfo.processInfo.arguments
        let request = arguments.drop(while: { $0 != "-cameraRequest" }).dropFirst().first ?? "baseline"
        DispatchQueue.global(qos: .userInitiated).async {
            let allowed = after == "authorized"
            let front = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
            let back = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
            let video = AVCaptureDevice.default(for: .video)
            let defaults = ["front": inspect(front, allowed: allowed), "back": inspect(back, allowed: allowed),
                            "video": inspect(video, allowed: allowed)]
            DispatchQueue.main.async {
                let active = UIApplication.shared.applicationState == .active
                let report: [String: Any] = [
                    "request": request, "bundle": Bundle.main.bundleIdentifier ?? "",
                    "pid": ProcessInfo.processInfo.processIdentifier,
                    "foregroundBefore": true, "foregroundAfter": active,
                    "authorizationBefore": before, "authorizationAfter": after,
                    "permissionRequested": before == "notDetermined", "defaults": defaults
                ]
                do {
                    let folder = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: true)
                    let data = try JSONSerialization.data(withJSONObject: report, options: [.sortedKeys])
                    try data.write(to: folder.appendingPathComponent("camera-report.json"), options: .atomic)
                    self.label.text = "Finished: " + after
                } catch {
                    self.label.text = "Report failed: " + error.localizedDescription
                }
            }
        }
    }
}
