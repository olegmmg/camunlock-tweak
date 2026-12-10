#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <Vision/Vision.h>
#import <Preferences/PSListController.h>
#import <Preferences/PSSpecifier.h>

static NSString *const kPrefsSuite = @"com.olegmmg.camunlockprefs";
static NSString *const kPrefsFile = @"/var/jb/var/mobile/Library/Preferences/com.olegmmg.camunlockprefs.plist";
static NSString *const kReloadNotif = @"com.olegmmg.camunlockprefs/ReloadPrefs";

static NSMutableDictionary *LoadPrefsDict(void) {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    NSDictionary *dict = [defaults dictionaryRepresentation];
    NSMutableDictionary *res = [NSMutableDictionary dictionaryWithContentsOfFile:kPrefsFile] ?: [NSMutableDictionary dictionary];
    if (dict[@"faceVector"]) res[@"faceVector"] = dict[@"faceVector"];
    if (dict[@"enabled"] != nil) res[@"enabled"] = dict[@"enabled"];
    if (dict[@"autoDismiss"] != nil) res[@"autoDismiss"] = dict[@"autoDismiss"];
    if (dict[@"threshold"] != nil) res[@"threshold"] = dict[@"threshold"];
    return res;
}

static void SavePrefsDict(NSMutableDictionary *dict) {
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    for (NSString *key in dict) {
        [defaults setObject:dict[key] forKey:key];
    }
    [defaults synchronize];
    [dict writeToFile:kPrefsFile atomically:YES];
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(), (__bridge CFStringRef)kReloadNotif, NULL, NULL, YES);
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

#pragma mark - Окно сканирования лица через фронтальную камеру

@interface CUFaceEnrollVC : UIViewController <AVCaptureVideoDataOutputSampleBufferDelegate>
@property (nonatomic, copy) void (^onEnrollComplete)(NSArray<NSNumber *> *faceVector);
@property (nonatomic, strong) AVCaptureSession *session;
@property (nonatomic, strong) AVCaptureVideoPreviewLayer *previewLayer;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) BOOL isCapturing;
@property (nonatomic, strong) NSMutableArray<NSArray<NSNumber *> *> *collectedSamples;
@end

@implementation CUFaceEnrollVC

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor blackColor];
    self.title = @"Настройка лица";
    self.collectedSamples = [NSMutableArray array];

    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Отмена" style:UIBarButtonItemStylePlain target:self action:@selector(closeTapped)];

    self.statusLabel = [[UILabel alloc] initWithFrame:CGRectMake(20, self.view.bounds.size.height - 160, self.view.bounds.size.width - 40, 60)];
    self.statusLabel.textColor = [UIColor whiteColor];
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.numberOfLines = 2;
    self.statusLabel.font = [UIFont boldSystemFontOfSize:16];
    self.statusLabel.text = @"Посмотрите прямо в камеру...";
    [self.view addSubview:self.statusLabel];

    [self setupCamera];
}

- (void)setupCamera {
    self.session = [[AVCaptureSession alloc] init];
    self.session.sessionPreset = AVCaptureSessionPreset640x480;

    AVCaptureDevice *frontCam = [AVCaptureDevice defaultDeviceWithDeviceType:AVCaptureDeviceTypeBuiltInWideAngleCamera mediaType:AVMediaTypeVideo position:AVCaptureDevicePositionFront];
    if (!frontCam) {
        self.statusLabel.text = @"Фронтальная камера недоступна";
        return;
    }

    NSError *err = nil;
    AVCaptureDeviceInput *input = [AVCaptureDeviceInput deviceInputWithDevice:frontCam error:&err];
    if (!input || ![self.session canAddInput:input]) return;
    [self.session addInput:input];

    AVCaptureVideoDataOutput *output = [[AVCaptureVideoDataOutput alloc] init];
    output.alwaysDiscardsLateVideoFrames = YES;
    dispatch_queue_t q = dispatch_queue_create("com.olegmmg.camunlock.enroll", DISPATCH_QUEUE_SERIAL);
    [output setSampleBufferDelegate:self queue:q];
    if ([self.session canAddOutput:output]) {
        [self.session addOutput:output];
    }

    self.previewLayer = [AVCaptureVideoPreviewLayer layerWithSession:self.session];
    self.previewLayer.videoGravity = AVLayerVideoGravityResizeAspectFill;
    self.previewLayer.frame = CGRectMake((self.view.bounds.size.width - 260) / 2.0, 140, 260, 260);
    self.previewLayer.cornerRadius = 130.0;
    self.previewLayer.masksToBounds = YES;
    self.previewLayer.borderWidth = 3.0;
    self.previewLayer.borderColor = [UIColor systemGreenColor].CGColor;
    [self.view.layer addSublayer:self.previewLayer];

    self.isCapturing = YES;
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        [self.session startRunning];
    });
}
- (void)captureOutput:(AVCaptureOutput *)output didOutputSampleBuffer:(CMSampleBufferRef)sampleBuffer fromConnection:(AVCaptureConnection *)connection {
    if (!self.isCapturing) return;

    CVPixelBufferRef pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer);
    if (!pixelBuffer) return;

    VNDetectFaceLandmarksRequest *req = [[VNDetectFaceLandmarksRequest alloc] init];
    VNImageRequestHandler *handler = [[VNImageRequestHandler alloc] initWithCVPixelBuffer:pixelBuffer orientation:kCGImagePropertyOrientationLeftMirrored options:@{}];
    [handler performRequests:@[req] error:nil];

    VNFaceObservation *face = req.results.firstObject;
    if (face) {
        NSArray<NSNumber *> *vec = ExtractFaceVector(face);
        if (vec) {
            [self.collectedSamples addObject:vec];
            NSUInteger count = self.collectedSamples.count;

            dispatch_async(dispatch_get_main_queue(), ^{
                self.statusLabel.text = [NSString stringWithFormat:@"Сканирование лица: %lu / 10...", (unsigned long)count];
            });

            if (count >= 10) {
                self.isCapturing = NO;
                [self.session stopRunning];

                NSUInteger len = vec.count;
                NSMutableArray<NSNumber *> *avgVec = [NSMutableArray arrayWithCapacity:len];
                for (NSUInteger i = 0; i < len; i++) {
                    double sum = 0;
                    for (NSArray<NSNumber *> *s in self.collectedSamples) {
                        sum += [s[i] doubleValue];
                    }
                    [avgVec addObject:@(sum / count)];
                }

                dispatch_async(dispatch_get_main_queue(), ^{
                    self.statusLabel.text = @"Лицо успешно сохранено!";
                    if (self.onEnrollComplete) self.onEnrollComplete(avgVec);
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
                        [self dismissViewControllerAnimated:YES completion:nil];
                    });
                });
            }
        }
    }
}

- (void)closeTapped {
    self.isCapturing = NO;
    [self.session stopRunning];
    [self dismissViewControllerAnimated:YES completion:nil];
}

@end

#pragma mark - Главный контроллер настроек CamUnlock

@interface CUListController : PSListController
@end

@implementation CUListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        NSMutableArray *specs = [[self loadSpecifiersFromPlistName:@"Root" target:self] mutableCopy];
        NSDictionary *prefs = LoadPrefsDict();
        BOOL hasFace = (prefs[@"faceVector"] != nil);

        PSSpecifier *faceGroup = [PSSpecifier preferenceSpecifierNamed:@"Биометрия фронтальной камеры" target:self set:nil get:nil detail:nil cell:PSGroupCell edit:nil];
        [faceGroup setProperty:(hasFace ? @"Статус: Лицо зарегистрировано ✅" : @"Статус: Лицо не настроено ❌") forKey:@"footerText"];
        [specs addObject:faceGroup];

        PSSpecifier *enrollBtn = [PSSpecifier preferenceSpecifierNamed:(hasFace ? @"Перезаписать моё лицо" : @"Зарегистрировать моё лицо") target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
        enrollBtn->action = @selector(startEnroll);
        [specs addObject:enrollBtn];

        if (hasFace) {
            PSSpecifier *delBtn = [PSSpecifier preferenceSpecifierNamed:@"Удалить данные лица" target:self set:nil get:nil detail:nil cell:PSButtonCell edit:nil];
            delBtn->action = @selector(deleteFaceData);
            [specs addObject:delBtn];
        }

        _specifiers = specs;
    }
    return _specifiers;
}

- (void)startEnroll {
    CUFaceEnrollVC *vc = [[CUFaceEnrollVC alloc] init];
    __weak typeof(self) weakSelf = self;
    vc.onEnrollComplete = ^(NSArray<NSNumber *> *faceVector) {
        NSMutableDictionary *prefs = LoadPrefsDict();
        prefs[@"faceVector"] = faceVector;
        SavePrefsDict(prefs);
        [weakSelf reloadSpecifiers];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)deleteFaceData {
    NSMutableDictionary *prefs = LoadPrefsDict();
    [prefs removeObjectForKey:@"faceVector"];
    NSUserDefaults *defaults = [[NSUserDefaults alloc] initWithSuiteName:kPrefsSuite];
    [defaults removeObjectForKey:@"faceVector"];
    [defaults synchronize];
    SavePrefsDict(prefs);
    [self reloadSpecifiers];
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSMutableDictionary *settings = LoadPrefsDict();
    return settings[specifier.properties[@"key"]] ?: specifier.properties[@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSMutableDictionary *settings = LoadPrefsDict();
    settings[specifier.properties[@"key"]] = value;
    SavePrefsDict(settings);
}

@end

