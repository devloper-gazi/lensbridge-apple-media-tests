#import <Foundation/Foundation.h>
#import <CoreVideo/CoreVideo.h>
#import <LiveKitWebRTC/LiveKitWebRTC.h>

static void Check(BOOL ok, NSString *message) {
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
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

int main(void) {
    @autoreleasepool {
        Check(LKRTCInitializeSSL(), @"WebRTC SSL initialization failed");
        LKRTCPeerConnectionFactory *factory = [[LKRTCPeerConnectionFactory alloc]
            initWithEncoderFactory:[LKRTCDefaultVideoEncoderFactory new] decoderFactory:[LKRTCDefaultVideoDecoderFactory new]];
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
        Check(sampleA.frames>=4 && labs(sampleA.luma-65)<15 && sampleB.frames>=4 && labs(sampleB.luma-205)<15,
              @"Missing independent decoded pixels before removal");
        NSUInteger aBefore=sampleA.frames, bBefore=sampleB.frames;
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
        NSUInteger afterNegotiation=sampleB.frames;
        for (int i=0; i<400 && (sampleB.frames<afterNegotiation+5 || labs(sampleB.luma-110)>=15); i++) {
            @autoreleasepool { Publish(sourceB,captureB,110); }
            [NSThread sleepForTimeInterval:0.05];
        }
        Check(sampleB.frames>=afterNegotiation+5 && labs(sampleB.luma-110)<15, @"Sibling did not decode new content");
        NSDictionary *metrics = @{@"added":@2, @"removed":@1, @"distinctEqualReceiverWrappers":@YES,
            @"distinctEqualTrackWrappers":@YES, @"removedTrackMatched":@YES, @"retainedSiblingMatched":@YES,
            @"removedFramesBefore":@(aBefore), @"siblingFramesBefore":@(bBefore),
            @"siblingFramesAfterRenegotiation":@(sampleB.frames-afterNegotiation), @"newSiblingLuma":@(sampleB.luma)};
        NSData *json = [NSJSONSerialization dataWithJSONObject:metrics options:NSJSONWritingSortedKeys error:NULL];
        fwrite(json.bytes, 1, json.length, stdout); fputc('\n', stdout);
        [a removeRenderer:sampleA]; [b removeRenderer:sampleB];
        rx.delegate=nil; [rx close]; [tx close];
    }
    return 0;
}
