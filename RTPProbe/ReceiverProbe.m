#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <UIKit/UIKit.h>
#import <LiveKitWebRTC/LiveKitWebRTC.h>
#include <math.h>

static void Report(NSDictionary *value, NSString *file) {
    NSURL *documents = [[NSFileManager defaultManager] URLsForDirectory:NSDocumentDirectory inDomains:NSUserDomainMask].firstObject;
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:NSJSONWritingSortedKeys error:NULL];
    [data writeToURL:[documents URLByAppendingPathComponent:file] atomically:YES];
}

static void Check(BOOL ok, NSString *message) {
    if (!ok) { Report(@{@"error":message}, @"failure.json"); exit(1); }
}

// WebRTC completion blocks run on its signaling thread. A blocking exchange is
// sufficient for this command-line probe; it never runs on a signaling queue.
static LKRTCSessionDescription *Describe(LKRTCPeerConnection *pc, BOOL offer,
                                        LKRTCMediaConstraints *constraints) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    __block LKRTCSessionDescription *result;
    void (^completion)(LKRTCSessionDescription *, NSError *) = ^(LKRTCSessionDescription *sdp, NSError *error) {
        Check(sdp && !error, error.localizedDescription ?: @"No session description");
        result = sdp;
        dispatch_semaphore_signal(done);
    };
    if (offer) [pc offerForConstraints:constraints completionHandler:completion];
    else [pc answerForConstraints:constraints completionHandler:completion];
    Check(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15*NSEC_PER_SEC)) == 0, @"SDP timeout");
    return result;
}

static void SetSDP(LKRTCPeerConnection *pc, BOOL local, LKRTCSessionDescription *sdp) {
    dispatch_semaphore_t done = dispatch_semaphore_create(0);
    void (^completion)(NSError *) = ^(NSError *error) {
        Check(!error, error.localizedDescription);
        dispatch_semaphore_signal(done);
    };
    if (local) [pc setLocalDescription:sdp completionHandler:completion];
    else [pc setRemoteDescription:sdp completionHandler:completion];
    Check(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 15*NSEC_PER_SEC)) == 0, @"Set SDP timeout");
}

static void Gather(LKRTCPeerConnection *pc) {
    for (int i=0; i<300 && pc.iceGatheringState != LKRTCIceGatheringStateComplete; i++)
        [NSThread sleepForTimeInterval:0.05];
    Check([pc.localDescription.sdp containsString:@" typ host"], @"No local ICE candidate");
}

static void Exchange(LKRTCPeerConnection *publisher, LKRTCPeerConnection *subscriber,
                     LKRTCMediaConstraints *constraints) {
    SetSDP(publisher, YES, Describe(publisher, YES, constraints));
    Gather(publisher);
    SetSDP(subscriber, NO, publisher.localDescription);
    SetSDP(subscriber, YES, Describe(subscriber, NO, constraints));
    Gather(subscriber);
    SetSDP(publisher, NO, subscriber.localDescription);
}

@interface EventRecorder : NSObject <LKRTCPeerConnectionDelegate>
@property (nonatomic, readonly) NSMutableArray<LKRTCRtpReceiver *> *added;
@property (nonatomic, readonly) NSMutableArray<LKRTCRtpReceiver *> *removed;
@end
@implementation EventRecorder
- (instancetype)init {
    if ((self = [super init])) { _added = [NSMutableArray new]; _removed = [NSMutableArray new]; }
    return self;
}
- (void)peerConnection:(LKRTCPeerConnection *)pc didAddReceiver:(LKRTCRtpReceiver *)receiver streams:(NSArray<LKRTCMediaStream *> *)streams {
    @synchronized (self) { [_added addObject:receiver]; }
}
- (void)peerConnection:(LKRTCPeerConnection *)pc didRemoveReceiver:(LKRTCRtpReceiver *)receiver {
    @synchronized (self) { [_removed addObject:receiver]; }
}
- (void)peerConnection:(LKRTCPeerConnection *)pc didChangeSignalingState:(LKRTCSignalingState)state {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didAddStream:(LKRTCMediaStream *)stream {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didRemoveStream:(LKRTCMediaStream *)stream {}
- (void)peerConnectionShouldNegotiate:(LKRTCPeerConnection *)pc {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didChangeIceConnectionState:(LKRTCIceConnectionState)state {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didChangeIceGatheringState:(LKRTCIceGatheringState)state {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didGenerateIceCandidate:(LKRTCIceCandidate *)candidate {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didRemoveIceCandidates:(NSArray<LKRTCIceCandidate *> *)candidates {}
- (void)peerConnection:(LKRTCPeerConnection *)pc didOpenDataChannel:(LKRTCDataChannel *)channel {}
@end

@interface Colors : NSObject <LKRTCVideoRenderer>
@property (atomic, readonly) NSUInteger frames;
@property (atomic, readonly) NSInteger luma;
@end
@implementation Colors
- (void)setSize:(CGSize)size {}
- (void)renderFrame:(LKRTCVideoFrame *)frame {
    if (!frame) return;
    id<LKRTCI420Buffer> image = [frame.buffer toI420];
    @synchronized (self) {
        _luma = image.dataY[(image.height/2)*image.strideY + image.width/2];
        _frames++;
    }
}
- (NSUInteger)frames { @synchronized (self) { return _frames; } }
- (NSInteger)luma { @synchronized (self) { return _luma; } }
@synthesize frames = _frames, luma = _luma;
@end

static void Publish(LKRTCVideoSource *source, LKRTCVideoCapturer *capturer, uint8_t y) {
    CVPixelBufferRef pixel = NULL;
    Check(CVPixelBufferCreate(NULL, 128, 96, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                              NULL, &pixel) == kCVReturnSuccess, @"Pixel buffer creation failed");
    Check(CVPixelBufferLockBaseAddress(pixel, 0) == kCVReturnSuccess, @"Pixel buffer lock failed");
    for (size_t plane=0; plane<2; plane++)
        memset(CVPixelBufferGetBaseAddressOfPlane(pixel, plane), plane ? 128 : y,
               CVPixelBufferGetBytesPerRowOfPlane(pixel, plane)*CVPixelBufferGetHeightOfPlane(pixel, plane));
    CVPixelBufferUnlockBaseAddress(pixel, 0);
    LKRTCCVPixelBuffer *buffer = [[LKRTCCVPixelBuffer alloc] initWithPixelBuffer:pixel];
    CVPixelBufferRelease(pixel);
    int64_t time = (int64_t)(NSProcessInfo.processInfo.systemUptime * 1e9);
    LKRTCVideoFrame *frame = [[LKRTCVideoFrame alloc] initWithBuffer:buffer rotation:LKRTCVideoRotation_0 timeStampNs:time];
    [source capturer:capturer didCaptureVideoFrame:frame];
}

// The generator supplies video-range Y (16...235). A decoder can preserve those
// sample codes or expand them to 0...255. Check all frames against one mapping.
static BOOL MatchesLuma(NSInteger decoded, NSInteger input, BOOL expanded) {
    NSInteger expected = expanded ? lround((input - 16) * 255.0 / 219.0) : input;
    return labs(decoded - expected) <= 3;
}

static NSDictionary *State(LKRTCPeerConnection *pc) {
    dispatch_semaphore_t ready = dispatch_semaphore_create(0);
    NSMutableArray *streams = [NSMutableArray new];
    NSMutableSet<NSString *> *videoCodecs = [NSMutableSet new];
    __block BOOL selectedPairSucceeded=NO;
    [pc statisticsWithCompletionHandler:^(LKRTCStatisticsReport *report) {
        for (LKRTCStatistics *row in report.statistics.allValues) {
            if ([row.type isEqualToString:@"transport"]) {
                NSString *selected = (NSString *)row.values[@"selectedCandidatePairId"];
                if (selected) {
                    LKRTCStatistics *pair = report.statistics[selected];
                    if ([pair.type isEqualToString:@"candidate-pair"] && [pair.values[@"state"] isEqual:@"succeeded"])
                        selectedPairSucceeded=YES;
                }
            }
            if ([row.type isEqualToString:@"inbound-rtp"] || [row.type isEqualToString:@"outbound-rtp"]) {
                NSString *codecId = (NSString *)row.values[@"codecId"];
                NSString *mime = codecId ? (NSString *)report.statistics[codecId].values[@"mimeType"] : nil;
                if ([mime hasPrefix:@"video/"]) [videoCodecs addObject:mime];
            }
            if (![@[@"candidate-pair", @"inbound-rtp", @"outbound-rtp", @"transport", @"codec"] containsObject:row.type]) continue;
            NSMutableDictionary *data = [@{@"type":row.type} mutableCopy];
            for (NSString *name in @[@"state", @"nominated", @"framesReceived", @"framesDecoded", @"framesEncoded",
                    @"packetsSent", @"packetsReceived", @"dtlsState", @"iceState", @"mimeType"])
                if (row.values[name]) data[name]=row.values[name];
            [streams addObject:data];
        }
        dispatch_semaphore_signal(ready);
    }];
    Check(dispatch_semaphore_wait(ready, dispatch_time(DISPATCH_TIME_NOW, 10*NSEC_PER_SEC)) == 0, @"Stats timeout");
    return @{@"iceState":@(pc.iceConnectionState), @"connectionState":@(pc.connectionState),
             @"selectedPairSucceeded":@(selectedPairSucceeded), @"streams":streams,
             @"videoCodecs": [videoCodecs.allObjects sortedArrayUsingSelector:@selector(compare:)]};
}

static uint8_t CropLuma(int x, int y) {
    if (x == 2 && y == 2) return 8;
    if (x == 13 && y == 7) return 247;
    return (uint8_t)(20 + x + y);
}

static NSDictionary *MeasureCrop(OSType format) {
    CVPixelBufferRef pixel = NULL;
    CVReturn created = CVPixelBufferCreate(NULL, 18, 10, format, NULL, &pixel);
    Check(created == kCVReturnSuccess && pixel, @"Could not allocate the crop input");
    Check(CVPixelBufferLockBaseAddress(pixel, 0) == kCVReturnSuccess, @"Could not lock the input");
    uint8_t *luma = CVPixelBufferGetBaseAddressOfPlane(pixel, 0);
    uint8_t *chroma = CVPixelBufferGetBaseAddressOfPlane(pixel, 1);
    size_t strideY = CVPixelBufferGetBytesPerRowOfPlane(pixel, 0);
    size_t strideUV = CVPixelBufferGetBytesPerRowOfPlane(pixel, 1);
    for (int y = 0; y < 10; y++) {
        for (int x = 0; x < 18; x++) luma[y * strideY + x] = CropLuma(x, y);
    }
    for (int y = 0; y < 5; y++) {
        for (int x = 0; x < 9; x++) {
            chroma[y * strideUV + 2 * x] = (uint8_t)(60 + x + 3 * y);
            chroma[y * strideUV + 2 * x + 1] = (uint8_t)(190 - 2 * x - y);
        }
    }
    CVPixelBufferUnlockBaseAddress(pixel, 0);
    LKRTCCVPixelBuffer *wrapped = [[LKRTCCVPixelBuffer alloc] initWithPixelBuffer:pixel
        adaptedWidth:12 adaptedHeight:6 cropWidth:12 cropHeight:6 cropX:2 cropY:2];
    CVPixelBufferRelease(pixel);
    id<LKRTCI420Buffer> image = [wrapped toI420];
    Check(image && image.width == 12 && image.height == 6, @"Invalid crop output dimensions");
    int changedY = 0, changedU = 0, changedV = 0;
    for (int y = 0; y < 6; y++) {
        for (int x = 0; x < 12; x++) {
            if (image.dataY[y * image.strideY + x] != CropLuma(x + 2, y + 2)) changedY++;
        }
    }
    for (int y = 0; y < 3; y++) {
        for (int x = 0; x < 6; x++) {
            if (image.dataU[y * image.strideU + x] != 60 + (x + 1) + 3 * (y + 1)) changedU++;
            if (image.dataV[y * image.strideV + x] != 190 - 2 * (x + 1) - (y + 1)) changedV++;
        }
    }
    return @{@"firstY": @(image.dataY[0]), @"lastY": @(image.dataY[5 * image.strideY + 11]),
             @"changedY": @(changedY), @"changedCb": @(changedU), @"changedCr": @(changedV),
             @"samples": @{@"Y": @72, @"Cb": @18, @"Cr": @18},
             @"passed": @(changedY == 0 && changedU == 0 && changedV == 0)};
}

static void Probe(void) {
    @autoreleasepool {
        NSDictionary *full = MeasureCrop(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange);
        NSDictionary *video = MeasureCrop(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange);
        Report(@{@"420f": full, @"420v": video}, @"crop-range.json");
        Check([full[@"passed"] boolValue] && [video[@"passed"] boolValue], @"Cropped sample values changed");
        Check(LKRTCInitializeSSL(), @"WebRTC SSL initialization failed");
        LKRTCDefaultVideoEncoderFactory *encoders = [LKRTCDefaultVideoEncoderFactory new];
        encoders.preferredCodec = [[LKRTCVideoCodecInfo alloc] initWithName:@"VP8"];
        LKRTCPeerConnectionFactory *factory = [[LKRTCPeerConnectionFactory alloc]
            initWithEncoderFactory:encoders decoderFactory:[LKRTCDefaultVideoDecoderFactory new]];
        LKRTCConfiguration *configuration = [LKRTCConfiguration new];
        configuration.sdpSemantics = LKRTCSdpSemanticsUnifiedPlan;
        configuration.iceServers = @[];
        LKRTCMediaConstraints *options = [[LKRTCMediaConstraints alloc] initWithMandatoryConstraints:nil optionalConstraints:nil];
        EventRecorder *events = [EventRecorder new];
        LKRTCPeerConnection *tx = [factory peerConnectionWithConfiguration:configuration constraints:options delegate:nil];
        LKRTCPeerConnection *rx = [factory peerConnectionWithConfiguration:configuration constraints:options delegate:events];
        LKRTCVideoSource *sourceA = [factory videoSource], *sourceB = [factory videoSource];
        LKRTCVideoCapturer *captureA = [[LKRTCVideoCapturer alloc] initWithDelegate:sourceA];
        LKRTCVideoCapturer *captureB = [[LKRTCVideoCapturer alloc] initWithDelegate:sourceB];
        LKRTCRtpSender *senderA = [tx addTrack:[factory videoTrackWithSource:sourceA trackId:@"amber"] streamIds:@[@"one"]];
        Check(senderA && [tx addTrack:[factory videoTrackWithSource:sourceB trackId:@"slate"] streamIds:@[@"two"]], @"Could not add two videos");
        Exchange(tx,rx,options);

        LKRTCRtpReceiver *original = nil, *sibling = nil;
        @synchronized (events) {
            Check(events.added.count == 2, @"Expected two added receivers");
            for (LKRTCRtpReceiver *r in events.added) {
                if ([r.track.trackId isEqualToString:@"amber"]) original = r;
                if ([r.track.trackId isEqualToString:@"slate"]) sibling = r;
            }
        }
        Check(original && sibling && ![original isEqual:sibling], @"Distinct remote receivers missing");
        LKRTCVideoTrack *a = (LKRTCVideoTrack *)original.track;
        LKRTCVideoTrack *b = (LKRTCVideoTrack *)sibling.track;
        LKRTCMediaStreamTrack *anotherRead = original.track;
        Check(a != anotherRead && [a isEqual:anotherRead], @"Track getters did not produce distinct equal wrappers");
        Colors *sampleA=[Colors new], *sampleB=[Colors new];
        [a addRenderer:sampleA]; [b addRenderer:sampleB];
        for (int i=0; i<400 && (sampleA.frames<4 || sampleB.frames<4); i++) {
            @autoreleasepool { Publish(sourceA,captureA,65); Publish(sourceB,captureB,205); }
            [NSThread sleepForTimeInterval:0.05];
        }
        NSDictionary *txBefore=State(tx), *rxBefore=State(rx);
        Report(@{@"tx":txBefore, @"rx":rxBefore, @"a":@(sampleA.frames), @"b":@(sampleB.frames),
                 @"lumaA":@(sampleA.luma), @"lumaB":@(sampleB.luma)}, @"media-before.json");
        NSUInteger aBefore=sampleA.frames, bBefore=sampleB.frames;
        NSInteger yA=sampleA.luma, yB=sampleB.luma;
        Check([tx removeTrack:senderA], @"removeTrack failed");
        Exchange(tx,rx,options);
        LKRTCRtpReceiver *removed=nil;
        @synchronized (events) {
            Check(events.removed.count == 1, @"Expected one native removal callback");
            removed=events.removed.firstObject;
        }
        LKRTCMediaStreamTrack *removedTrack=removed.track;
        Check(removed != original && [removed isEqual:original] && ![removed isEqual:sibling], @"Removal receiver identity mismatch");
        Check(removedTrack && [removedTrack isEqual:a] && ![removedTrack isEqual:b], @"Removal track identity mismatch");
        BOOL siblingStillPresent=NO;
        for (LKRTCRtpReceiver *current in rx.receivers)
            if ([current isEqual:sibling] && [current.track isEqual:b]) siblingStillPresent=YES;
        Check(siblingStillPresent, @"Sibling receiver no longer present");
        Report(@{@"added":@2, @"removed":@1, @"distinctEqualReceiverWrappers":@YES,
                 @"distinctEqualTrackWrappers":@YES, @"removedTrackMatched":@YES, @"retainedSiblingMatched":@YES},
               @"receiver-identity.json");
        NSUInteger afterNegotiation=sampleB.frames;
        for (int i=0; i<400 && (sampleB.frames<afterNegotiation+5 ||
                  !(MatchesLuma(sampleB.luma,110,NO) || MatchesLuma(sampleB.luma,110,YES))); i++) {
            @autoreleasepool { Publish(sourceB,captureB,110); }
            [NSThread sleepForTimeInterval:0.05];
        }
        NSDictionary *txAfter=State(tx), *rxAfter=State(rx);
        Report(@{@"tx":txAfter, @"rx":rxAfter, @"frames":@(sampleB.frames-afterNegotiation),
                 @"luma":@(sampleB.luma)}, @"media-after.json");
        for (NSDictionary *transport in @[txBefore,rxBefore,txAfter,rxAfter])
            Check([transport[@"selectedPairSucceeded"] boolValue], @"No successful selected ICE pair");
        Check(aBefore>=4 && bBefore>=4 && sampleB.frames>=afterNegotiation+5, @"Insufficient decoded frames");
        NSInteger yAfter=sampleB.luma;
        BOOL preserved = MatchesLuma(yA,65,NO) && MatchesLuma(yB,205,NO) && MatchesLuma(yAfter,110,NO);
        BOOL expanded = MatchesLuma(yA,65,YES) && MatchesLuma(yB,205,YES) && MatchesLuma(yAfter,110,YES);
        Check(preserved != expanded, @"Decoded luma values did not follow one common video range conversion");
        Check([rxBefore[@"videoCodecs"] count] && [rxAfter[@"videoCodecs"] count], @"Missing negotiated inbound codec");
        NSDictionary *metrics = @{@"added":@2, @"removed":@1, @"distinctEqualReceiverWrappers":@YES,
            @"distinctEqualTrackWrappers":@YES, @"removedTrackMatched":@YES, @"retainedSiblingMatched":@YES,
            @"removedFramesBefore":@(aBefore), @"siblingFramesBefore":@(bBefore), @"originalLuma":@(yA), @"siblingOriginalLuma":@(yB),
            @"siblingFramesAfterRenegotiation":@(sampleB.frames-afterNegotiation), @"newSiblingLuma":@(yAfter),
            @"inputVideoRangeLuma":@[@65,@205,@110], @"observedDecodedLuma":@[@(yA),@(yB),@(yAfter)],
            @"lumaMapping":expanded ? @"video-to-full" : @"preserved", @"tolerancePerSample":@3,
            @"negotiatedInboundCodecsBefore":rxBefore[@"videoCodecs"], @"negotiatedInboundCodecsAfter":rxAfter[@"videoCodecs"]};
        Report(metrics, @"metrics.json");
        [a removeRenderer:sampleA]; [b removeRenderer:sampleB];
        rx.delegate=nil; [rx close]; [tx close];
    }
}

@interface ProbeApp : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation ProbeApp
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)options {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    self.window.rootViewController = [UIViewController new];
    [self.window makeKeyAndVisible];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{ Probe(); });
    return YES;
}
@end

int main(int argc, char **argv) {
    @autoreleasepool { return UIApplicationMain(argc, argv, nil, NSStringFromClass(ProbeApp.class)); }
}
