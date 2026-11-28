# LensBridge media sample

This Swift package wraps an existing NV12 Core Video image in a ready Core Media video sample on iOS 16 and later. It preserves the caller's buffer and the integer nanosecond presentation timestamp. The caller supplies the colour range and controls the lifetime of the buffer. The package has no network, camera capture, signing or pairing dependencies.

Run the iPhone Simulator job from GitHub Actions or run `bash test-simulator.sh` on a Mac with Xcode and an installed iOS runtime. XCTest checks both NV12 ranges, row-strided plane data, ownership after the caller releases a buffer, timestamp precision and rejection of BGRA. The job prints the simulator model and runtime, checks the repository file hashes and records the XCTest summary. The component and evaluation terms are the extent of this repository.
