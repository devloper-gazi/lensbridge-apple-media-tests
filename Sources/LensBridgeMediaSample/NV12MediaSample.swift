import CoreMedia
import CoreVideo

/// Core Media samples for host-provided NV12 images.
public enum LensBridgeMediaSample {
    /// Wraps a populated 420v or 420f image in a ready sample without copying the pixels.
    /// The presentation timestamp uses the caller's media clock in nanoseconds. It can
    /// start at any value. Duration and decode time are unspecified.
    ///
    /// The sample retains the supplied image, including its colour range and attachments.
    /// Finish writing before calling and keep the pixels and attachments unchanged until
    /// all consumers release the sample. Returns nil for an incompatible buffer or a
    /// Core Media creation error.
    public static func makeNV12(imageBuffer: CVPixelBuffer, timestampNanoseconds: Int64) -> CMSampleBuffer? {
        let format = CVPixelBufferGetPixelFormatType(imageBuffer)
        let width = CVPixelBufferGetWidth(imageBuffer)
        let height = CVPixelBufferGetHeight(imageBuffer)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              width > 0, height > 0, CVPixelBufferGetPlaneCount(imageBuffer) == 2 else { return nil }

        let chromaWidth = width / 2 + width % 2
        let chromaHeight = height / 2 + height % 2
        guard CVPixelBufferGetWidthOfPlane(imageBuffer, 0) == width,
              CVPixelBufferGetHeightOfPlane(imageBuffer, 0) == height,
              CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 0) >= width,
              CVPixelBufferGetWidthOfPlane(imageBuffer, 1) == chromaWidth,
              CVPixelBufferGetHeightOfPlane(imageBuffer, 1) == chromaHeight,
              CVPixelBufferGetBytesPerRowOfPlane(imageBuffer, 1) / 2 >= chromaWidth else { return nil }

        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescriptionOut: &description
        ) == noErr, let description else { return nil }

        var timing = CMSampleTimingInfo(
            duration: .invalid,
            presentationTimeStamp: CMTime(value: timestampNanoseconds, timescale: 1_000_000_000),
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescription: description,
            sampleTiming: &timing, sampleBufferOut: &sample
        ) == noErr else { return nil }
        return sample
    }
}
