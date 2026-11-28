#import <AVFoundation/AVFoundation.h>
#import <Foundation/Foundation.h>
#import <TargetConditionals.h>
#include <stdio.h>
#include <unistd.h>

#if !TARGET_OS_SIMULATOR
#error This probe is for the iOS simulator.
#endif

static NSString *positionName(AVCaptureDevicePosition position) {
    switch (position) {
        case AVCaptureDevicePositionFront: return @"front";
        case AVCaptureDevicePositionBack: return @"back";
        case AVCaptureDevicePositionUnspecified: return @"unspecified";
        default: return @"unknown";
    }
}

static NSString *videoAuthorization(void) {
    switch ([AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo]) {
        case AVAuthorizationStatusNotDetermined: return @"notDetermined";
        case AVAuthorizationStatusRestricted: return @"restricted";
        case AVAuthorizationStatusDenied: return @"denied";
        case AVAuthorizationStatusAuthorized: return @"authorized";
        default: return @"unknown";
    }
}

static id describeDevice(AVCaptureDevice *device) {
    if (device == nil) return [NSNull null];
    NSString *name = device.localizedName;
    BOOL named = [name rangeOfString:@"LensBridge" options:NSCaseInsensitiveSearch].location != NSNotFound;
    return @{@"name": name, @"type": device.deviceType, @"position": positionName(device.position),
             @"lensBridgeNamed": @(named)};
}

static NSDictionary *discover(void) {
    NSString *before = videoAuthorization();
    AVCaptureDeviceType wide = AVCaptureDeviceTypeBuiltInWideAngleCamera;
    AVCaptureDevice *front = [AVCaptureDevice defaultDeviceWithDeviceType:wide mediaType:AVMediaTypeVideo
                                                                 position:AVCaptureDevicePositionFront];
    AVCaptureDevice *back = [AVCaptureDevice defaultDeviceWithDeviceType:wide mediaType:AVMediaTypeVideo
                                                                position:AVCaptureDevicePositionBack];
    NSDictionary *defaults = @{@"front": describeDevice(front), @"back": describeDevice(back),
                               @"video": describeDevice([AVCaptureDevice defaultDeviceWithMediaType:AVMediaTypeVideo])};
    NSMutableArray<AVCaptureDeviceType> *types = [@[wide, AVCaptureDeviceTypeBuiltInUltraWideCamera,
        AVCaptureDeviceTypeBuiltInTelephotoCamera, AVCaptureDeviceTypeBuiltInTrueDepthCamera,
        AVCaptureDeviceTypeBuiltInDualCamera, AVCaptureDeviceTypeBuiltInDualWideCamera,
        AVCaptureDeviceTypeBuiltInTripleCamera, AVCaptureDeviceTypeBuiltInLiDARDepthCamera] mutableCopy];
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 170000
    if (@available(iOS 17.0, *)) [types addObject:AVCaptureDeviceTypeExternal];
#endif
    AVCaptureDeviceDiscoverySession *session =
        [AVCaptureDeviceDiscoverySession discoverySessionWithDeviceTypes:types mediaType:AVMediaTypeVideo
                                                                position:AVCaptureDevicePositionUnspecified];
    NSMutableArray *devices = [NSMutableArray array];
    BOOL named = NO;
    for (id record in defaults.allValues) {
        if (record != [NSNull null] && [record[@"lensBridgeNamed"] boolValue]) named = YES;
    }
    for (AVCaptureDevice *device in session.devices) {
        NSDictionary *record = describeDevice(device);
        [devices addObject:record];
        if ([record[@"lensBridgeNamed"] boolValue]) named = YES;
    }
    return @{@"schemaVersion": @1, @"pid": @(getpid()), @"defaults": defaults,
             @"queriedTypes": types, @"devices": devices, @"deviceCount": @(devices.count),
             @"lensBridgeNamedDeviceFound": @(named), @"videoAuthorizationBefore": before,
             @"videoAuthorizationAfter": videoAuthorization(), @"captureSessionStarted": @NO,
             @"permissionRequested": @NO};
}

int main(void) {
    @autoreleasepool {
        NSError *error = nil;
        NSData *json = [NSJSONSerialization dataWithJSONObject:discover() options:NSJSONWritingSortedKeys error:&error];
        if (!json) {
            fprintf(stderr, "Cannot encode AVFoundation discovery result (%ld)\n", (long)error.code);
            return 1;
        }
        if (fwrite(json.bytes, 1, json.length, stdout) != json.length || putchar('\n') == EOF) return 1;
        return fflush(stdout) == 0 ? 0 : 1;
    }
}
