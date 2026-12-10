#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
- (BOOL)unlockUIFromSource:(int)source withOptions:(id)options;
- (void)_finishUIUnlockFromSource:(int)source withOptions:(id)options;
@end

@interface SBCoverSheetPresentationManager : NSObject
+ (instancetype)sharedInstance;
- (void)setCoverSheetPresented:(BOOL)presented animated:(BOOL)animated withCompletion:(id)completion;
@end

@interface SBUIProudLockIconView : UIView
- (void)setState:(NSInteger)state animated:(BOOL)animated;
@end

static NSString *const kPrefsPath = @"/var/jb/var/mobile/Library/Preferences/com.olegmmg.camunlockprefs.plist";
static NSString *const kPrefsNotification = @"com.olegmmg.camunlockprefs/ReloadPrefs";

static BOOL isEnabled = YES;
static BOOL autoDismiss = YES;
static double matchThreshold = 0.90;
static NSArray<NSNumber *> *savedFaceVector = nil;

static AVCaptureSession *camSession = nil;
static dispatch_queue_t camQueue = nil;
static BOOL isScanning = NO;
static NSTimer *timeoutTimer = nil;
static UIView *statusDot = nil;

static void ShowStatusDot(UIColor *color) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!statusDot) {
            UIWindowScene *scene = nil;
            for (UIScene *s in [UIApplication sharedApplication].connectedScenes) {
                if ([s isKindOfClass:[UIWindowScene class]]) {
                    scene = (UIWindowScene *)s;
                    break;
                }
            }
            UIWindow *win = scene ? [[UIWindow alloc] initWithWindowScene:scene] : [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 375, 100)];
            win.windowLevel = 2500;
            win.userInteractionEnabled = NO;
            win.backgroundColor = [UIColor clearColor];
            win.hidden = NO;

            statusDot = [[UIView alloc] initWithFrame:CGRectMake(183.5, 48, 8, 8)];
            statusDot.layer.cornerRadius = 4.0;
            [win addSubview:statusDot];
            CFRetain((__bridge CFTypeRef)win);
        }
        statusDot.backgroundColor = color;
        statusDot.alpha = 1.0;
        [UIView animateWithDuration:0.8 delay:0.6 options:0 animations:^{
            statusDot.alpha = 0.0;
        } completion:nil];
    });
}

static NSArray<NSNumber *> *ExtractFaceVector(VNFaceObservation *face) {
    VNFaceLandmarks2D *lm = face.landmarks;
    if (!lm || !lm.allPoints) return nil;

    const CGPoint *pts = lm.allPoints.normalizedPoints;
    NSUInteger count = lm.allPoints.pointCount;
    if (count < 20) return nil;

    CGFloat cx = 0, cy = 0;
    for (NSUInteger i = 0; i < count; i++) {
        cx += pts[i].x;
        cy += pts[i].y;
    }
    cx /= count;
    cy /= count;

    CGFloat norm = 0;
    NSMutableArray<NSNumber *> *vec = [NSMutableArray arrayWithCapacity:count * 2];
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat dx = pts[i].x - cx;
        CGFloat dy = pts[i].y - cy;
        norm += dx * dx + dy * dy;
        [vec addObject:@(dx)];
        [vec addObject:@(dy)];
    }
    norm = sqrt(norm);
    if (norm < 1e-6) return nil;

    for (NSUInteger i = 0; i < vec.count; i++) {
        vec[i] = @([vec[i] doubleValue] / norm);
    }
    return vec;
}

static double CompareVectors(NSArray<NSNumber *> *v1, NSArray<NSNumber *> *v2) {
    if (!v1 || !v2 || v1.count != v2.count || v1.count == 0) return 0.0;
    double dot = 0.0;
    for (NSUInteger i = 0; i < v1.count; i++) {
        dot += [v1[i] doubleValue] * [v2[i] doubleValue];
    }
    return dot;
}

static void StopCameraScan(void) {
    isScanning = NO;
    if (timeoutTimer) {
        [timeoutTimer invalidate];
        timeoutTimer = nil;
    }
    if (camQueue && camSession) {
        dispatch_async(camQueue, ^{
            if ([camSession isRunning]) {
                [camSession stopRunning];
            }
        });
    }
}

static SBUIProudLockIconView *currentLockIcon = nil;

%hook SBUIProudLockIconView
- (void)didMoveToWindow {
    %orig;
    if (self.window) {
        currentLockIcon = self;
    }
}
%end

static void TriggerSystemFaceUnlock(void) {
    StopCameraScan();
    ShowStatusDot([UIColor systemGreenColor]);

    dispatch_async(dispatch_get_main_queue(), ^{
        // 1. Запускаем штатную анимацию раскрытия замка наверху
        if (currentLockIcon && [currentLockIcon respondsToSelector:@selector(setState:animated:)]) {
            [currentLockIcon setState:2 animated:YES]; // 2 = Unlocked (раскрытый замок)
        }

        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [haptic impactOccurred];

        // 2. Снимаем экран блокировки iOS 16
        if (autoDismiss) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                SBLockScreenManager *lsManager = [objc_getClass("SBLockScreenManager") sharedInstance];
                if (lsManager && [lsManager isUILocked]) {
                    [lsManager unlockUIFromSource:12 withOptions:@{@"SBUIUnlockOptionsBypassPasscodeKey": @YES}];
                }
                SBCoverSheetPresentationManager *csManager = [objc_getClass("SBCoverSheetPresentationManager") sharedInstance];
                if (csManager) {
                    [csManager setCoverSheetPresented:NO animated:YES withCompletion:nil];
                }
            });
        }
    });
}

@interface CUCameraDelegate : NSObject <AVCaptureVideoDataOutputSampleBufferDelegate>
@end

@implementation CUCameraDelegate

- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    if (!isScanning || !savedFaceVector) return;

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    VNDetectFaceLandmarksRequest *req = [[VNDetectFaceLandmarksRequest alloc] init];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pixelBuffer orientation:kCGImagePropertyOrientationLeftMirrored options:@{}];
    [handler performRequests:@[req] error:nil];

    VNFaceObservation *face = req.results.firstObject;
    if (face) {
        NSArray<NSNumber *> *currentVec = ExtractFaceVector(face);
        double similarity = CompareVectors(currentVec, savedFaceVector);
        if (similarity >= matchThreshold) {
            TriggerSystemFaceUnlock();
        }
    }
}

@end

static CUCameraDelegate *camDelegate = nil;

static void LoadPreferences(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (!prefs) {
        prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.olegmmg.camunlockprefs.plist"];
    }
    isEnabled = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
    autoDismiss = prefs[@"autoDismiss"] ? [prefs[@"autoDismiss"] boolValue] : YES;
    matchThreshold = prefs[@"threshold"] ? [prefs[@"threshold"] doubleValue] : 0.90;
    savedFaceVector = prefs[@"faceVector"];
}

static void StartCameraScan(void) {
    LoadPreferences();
    if (!isEnabled || isScanning) return;

    if (!savedFaceVector || savedFaceVector.count == 0) {
        ShowStatusDot([UIColor systemOrangeColor]); // Оранжевый = лицо не найдено в файле настроек
        return;
    }

    SBLockScreenManager *lsManager = [objc_getClass("SBLockScreenManager") sharedInstance];
    if (!lsManager || ![lsManager isUILocked]) return;

    // Проверяем разрешение системы (TCC) на камеру для SpringBoard
    AVAuthorizationStatus authStatus = [AVCaptureDevice authorizationStatusForMediaType:AVMediaTypeVideo];
    if (authStatus == AVAuthorizationStatusDenied || authStatus == AVAuthorizationStatusRestricted) {
        ShowStatusDot([UIColor systemRedColor]); // Красный = нет прав TCC на камеру для SpringBoard
        return;
    }
    if (authStatus == AVAuthorizationStatusNotDetermined) {
        [AVCaptureDevice requestAccessForMediaType:AVMediaTypeVideo completionHandler:^(BOOL granted) {
            if (granted) StartCameraScan();
            else ShowStatusDot([UIColor systemRedColor]);
        }];
        return;
    }

    if (!camQueue) {
        camQueue = dispatch_queue_create("com.olegmmg.camunlock.scan", DISPATCH_QUEUE_SERIAL);
    }

    isScanning = YES;
    ShowStatusDot([UIColor systemYellowColor]); // Жёлтый = камера запущена, ищет лицо

    if (timeoutTimer) [timeoutTimer invalidate];
    timeoutTimer = [NSTimer scheduledTimerWithTimeInterval:4.0 repeats:NO block:^(NSTimer * _Nonnull timer) {
        StopCameraScan();
    }];

    dispatch_async(camQueue, ^{
        if (!camSession) {
            camSession = [[AVCaptureSession alloc] init];
            camSession.sessionPreset = AVCaptureSessionPreset640x480;

            AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionFront];
            if (!frontCam) {
                isScanning = NO;
                return;
            }

            AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:nil];
            if (input && [camSession canAddInput:input]) {
                [camSession addInput:input];
            }

            AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
            output.alwaysDiscardsLateVideoFrames = YES;
            camDelegate = [[CUCameraDelegate alloc] init];
            [output setSampleBufferDelegate:camDelegate queue:camQueue];
            if ([camSession canAddOutput:output]) {
                [camSession addOutput:output];
            }
        }

        if (![camSession isRunning]) {
            [camSession startRunning];
        }
    });
}

static void PreferencesChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LoadPreferences();
    });
}

%hook CSCoverSheetViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        StartCameraScan();
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    StopCameraScan();
}

%end

%hook SBLockScreenManager

- (void)lockUIFromSource:(int)source withOptions:(id)options {
    %orig;
    StopCameraScan();
}

%end

%ctor {
    LoadPreferences();
    CFNotificationCenterAddObserver(
        CFNotificationCenterGetDarwinNotifyCenter(),
        NULL,
        PreferencesChangedCallback,
        (__bridge CFStringRef)kPrefsNotification,
        NULL,
        CFNotificationSuspensionBehaviorDeliverImmediately
    );
}

