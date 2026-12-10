#import <objc/runtime.h>
#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import <AudioToolbox/AudioToolbox.h>

@interface SBUIBiometricResource : NSObject
+ (instancetype)sharedInstance;
- (void)_biometricEventOccurred:(NSUInteger)event;
- (void)noteScreenWillTurnOff;
@end

@interface SBLockScreenManager : NSObject
+ (instancetype)sharedInstance;
- (BOOL)isUILocked;
- (void)unlockUIFromSource:(int)source withOptions:(id)options;
- (void)setBiometricAutoUnlockingDisabled:(BOOL)disabled forReason:(id)reason;
@end

static NSString *const kPrefsPath = @"/var/jb/var/mobile/Library/Preferences/com.olegmmg.camunlockprefs.plist";
static NSString *const kPrefsNotification = @"com.olegmmg.camunlockprefs/ReloadPrefs";

static BOOL isEnabled = YES;
static BOOL autoDismiss = YES;
static double matchThreshold = 0.94;
static NSArray<NSNumber *> *savedFaceVector = nil;

static AVCaptureSession *camSession = nil;
static dispatch_queue_t camQueue = nil;
static BOOL isScanning = NO;
static NSTimer *timeoutTimer = nil;

// Извлечение вектора лица (аналогично модулю регистрации)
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

// Вычисление процента совпадения (Cosine Similarity)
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

// Вызов штатной анимации замка Face ID и разблокировка
static void TriggerSystemFaceUnlock(void) {
    StopCameraScan();

    dispatch_async(dispatch_get_main_queue(), ^{
        SBLockScreenManager *lsManager = [objc_getClass("SBLockScreenManager") sharedInstance];
        if (!lsManager || ![lsManager isUILocked]) return;

        // 1. Отправляем системное событие успешной биометрии (раскрывает замок наверху)
        SBUIBiometricResource *bioResource = [objc_getClass("SBUIBiometricResource") sharedInstance];
        if (bioResource && [bioResource respondsToSelector:@selector(_biometricEventOccurred:)]) {
            // Событие 3 = BiometricMatch (штатное раскрытие замка Face ID в iOS 15-16)
            [bioResource _biometricEventOccurred:3];
        }

        // Лёгкий тактильный отклик как при Face ID
        UIImpactFeedbackGenerator *haptic = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [haptic impactOccurred];

        // 2. Если включён автопереход — убираем экран блокировки на рабочий стол
        if (autoDismiss) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                if ([lsManager isUILocked]) {
                    [lsManager unlockUIFromSource:12 withOptions:nil];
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

static void StartCameraScan(void) {
    if (!isEnabled || !savedFaceVector || isScanning) return;

    SBLockScreenManager *lsManager = [objc_getClass("SBLockScreenManager") sharedInstance];
    if (!lsManager || ![lsManager isUILocked]) return;

    if (!camQueue) {
        camQueue = dispatch_queue_create("com.olegmmg.camunlock.scan", DISPATCH_QUEUE_SERIAL);
    }

    isScanning = YES;

    // Таймер безопасности: отключаем камеру через 4 секунды, если лицо не найдено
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

static void LoadPreferences(void) {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:kPrefsPath];
    if (!prefs) {
        prefs = [NSDictionary dictionaryWithContentsOfFile:@"/var/mobile/Library/Preferences/com.olegmmg.camunlockprefs.plist"];
    }

    isEnabled = prefs[@"enabled"] ? [prefs[@"enabled"] boolValue] : YES;
    autoDismiss = prefs[@"autoDismiss"] ? [prefs[@"autoDismiss"] boolValue] : YES;
    matchThreshold = prefs[@"threshold"] ? [prefs[@"threshold"] doubleValue] : 0.94;
    savedFaceVector = prefs[@"faceVector"];
}

static void PreferencesChangedCallback(CFNotificationCenterRef center, void *observer, CFStringRef name, const void *object, CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        LoadPreferences();
    });
}

#pragma mark - Хуки экрана блокировки iOS 15-16

%hook CSCoverSheetViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    // Небольшая задержка 0.3 сек при включении экрана для плавного старта камеры
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        StartCameraScan();
    });
}

- (void)viewWillDisappear:(BOOL)animated {
    %orig;
    // Мгновенно освобождаем камеру при уходе с экрана блокировки или открытии штатной Камеры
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

