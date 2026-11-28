import CoreMedia
import CoreVideo

/// Core Media samples for host-provided NV12 images.
public enum LensBridgeMediaSample {
    /// Marks one ready NV12 video sample for immediate presentation on a display layer.
    /// Call before handing the sample to the renderer. This changes its presentation
    /// attachment while preserving the media timestamp and the underlying image.
    @discardableResult
    public static func requestImmediateDisplay(of sample: CMSampleBuffer) -> Bool {
        guard CMSampleBufferIsValid(sample), CMSampleBufferDataIsReady(sample),
              CMSampleBufferGetNumSamples(sample) == 1,
              let image = CMSampleBufferGetImageBuffer(sample) else { return false }
        let format = CVPixelBufferGetPixelFormatType(image)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange ||
                format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
              let entries = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
              CFArrayGetCount(entries) == 1, let entry = CFArrayGetValueAtIndex(entries, 0) else { return false }
        let dictionary = Unmanaged<CFMutableDictionary>.fromOpaque(entry).takeUnretainedValue()
        CFDictionarySetValue(dictionary, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                             Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
        return true
    }

    /// Wraps a populated 420v or 420f image in a ready sample without copying the pixels.
    /// The presentation timestamp uses the caller's media clock in nanoseconds. It can
    /// start at any value. Duration and decode time are unspecified.
    ///
    /// The sample retains the supplied image, including its colour range and attachments.
    /// Finish writing before calling and keep the pixels and attachments unchanged until
    /// all consumers release the sample. Returns nil for an incompatible buffer or a
    /// Core Media creation error.
    public static func makeNV12(imageBuffer: CVPixelBuffer, timestampNanoseconds: Int64) -> CMSampleBuffer? {
        makeNV12(imageBuffer: imageBuffer, timestampNanoseconds: timestampNanoseconds, reusingIfCompatible: nil)
    }

    /// A camera consumer may supply the previous sample's format description.
    /// Core Media checks the new image and its format attachments before reuse.
    public static func makeNV12(imageBuffer: CVPixelBuffer, timestampNanoseconds: Int64,
                                reusingIfCompatible previous: CMVideoFormatDescription?) -> CMSampleBuffer? {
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

        let description: CMVideoFormatDescription
        if let previous, CMVideoFormatDescriptionMatchesImageBuffer(previous, imageBuffer: imageBuffer) {
            description = previous
        } else {
            var created: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: imageBuffer, formatDescriptionOut: &created
            ) == noErr, let created else { return nil }
            description = created
        }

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
