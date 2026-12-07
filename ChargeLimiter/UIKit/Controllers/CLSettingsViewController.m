//
//  CLSettingsViewController.m
//  ChargeLimiter
//
//  紧凑型设置界面 - iOS 风格
//

#import "CLSettingsViewController.h"
#import "../CLBatteryManager.h"
#import "../CLAPIClient.h"
#import "../CLSymbolImageSupport.h"
#import "../../CLLocalization.h"
// 写失败通知在 utils.mm 中定义/广播，这里前向声明即可拿到符号，
// 避免把整个 utils.h 拖进来（utils.h 含大量 daemon 侧声明，不适配 UIKit target）。
// App 四键权威源 = 共享 plist（getlocalKV_C / setlocalKV_C）；apply 失败会 post 通知，勿在此再 post。
extern NSString* const CLConfigWriteFailedNotification;
NSUserDefaults* getAppUserDefaults(void);
NSString* getAppDocumentsPath_C(void);
NSString* getConfPath_C(void);
int getJBType_C(void); // utils.mm：打包形态判定（巨魔口径提示用）
NSString* getRuntimeDataRootPath_C(void);
void reloadLocalKVFromDisk_C(void);
void setlocalKV_C(NSString* key, id val);
id getlocalKV_C(NSString* key);
BOOL ensureLocalConfigFileExists_C(NSString** pathOut, NSError** errorOut);
NSArray<NSString*>* getLegacyConfigDirsWithData_C(void);
NSArray<NSString*>* getLegacyResidualFiles_C(void);
NSDictionary* cleanupLegacyResidualFiles_C(void);
NSDictionary* migrateLegacyConfigFiles_C(void);
#import <objc/runtime.h>

// 通过 CLSettingsStore 读写整数设置，确保 roothide 环境下随 jbroot 路径持久化（定义见下方）。
static NSInteger CLLocalIntegerForKey(NSString *key, NSInteger defaultValue);
static void CLSetLocalIntegerForKey(NSString *key, NSInteger value);

#pragma mark - 紧凑型电池状态视图

typedef NS_ENUM(NSInteger, CLBatteryVisualState) {
    CLBatteryVisualStateIdleNormal = 0,
    CLBatteryVisualStateCharging,
    CLBatteryVisualStateLowBattery,
    CLBatteryVisualStatePaused,
    CLBatteryVisualStateHold,
    CLBatteryVisualStateHoldRecharge,
    CLBatteryVisualStateTempPaused,
    CLBatteryVisualStateNoInflow,
    // 仅限流态（limit-only-battery-icon-visuals）：追加在既有八态之后，不改变既有数值。
    // 仅限流模式下 daemon 不驻留，policyState/amperage 已停止更新，走 daemon 推导链只会
    // 得到切模式前的陈旧结论（绿色横杆赖着不走），因此这一组状态只按仅限流自有事实源取值。
    CLBatteryVisualStateLimitOnlyOff,
    CLBatteryVisualStateLimitOnlyNominal,
    CLBatteryVisualStateLimitOnlyLight,
    CLBatteryVisualStateLimitOnlyModerate,
    CLBatteryVisualStateLimitOnlyHeavy
};

// 仅限流态区间 [LimitOnlyOff, LimitOnlyHeavy]：用于"这一组状态共用同一套判据与文案"的判断。
static const NSInteger CLBatteryVisualStateLimitOnlyFirst = CLBatteryVisualStateLimitOnlyOff;
static const NSInteger CLBatteryVisualStateLimitOnlyLast = CLBatteryVisualStateLimitOnlyHeavy;

@interface CLBatteryStatusView : UIView
@property (nonatomic, assign) CGFloat percentage;
@property (nonatomic, assign) NSInteger chargeBelow;
@property (nonatomic, assign) NSInteger chargeAbove;
@property (nonatomic, assign) BOOL showLowMarker;
@property (nonatomic, strong) NSLayoutConstraint *fillWidthConstraint;
@property (nonatomic, strong) UIView *batteryBody;
@property (nonatomic, strong) UIView *batteryTip;
@property (nonatomic, strong) UIView *batteryInner;
@property (nonatomic, strong) CAGradientLayer *fillGradient;
@property (nonatomic, strong) CAGradientLayer *flowOverlayLayer;
@property (nonatomic, strong) CAGradientLayer *temperatureGlowLayer;
@property (nonatomic, strong) UIView *fillView;
@property (nonatomic, strong) UIView *glossView;
@property (nonatomic, strong) UIView *lowMarker;
@property (nonatomic, strong) UIView *highMarker;
@property (nonatomic, strong) UILabel *percentLabel;
@property (nonatomic, strong) UIImageView *chargingIcon;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, assign) NSInteger visualState;
@property (nonatomic, strong) UIColor *fillPrimaryColor;
@property (nonatomic, strong) UIColor *fillSecondaryColor;
@property (nonatomic, strong) UIColor *statusAccentColor;
- (void)applyBatteryManager:(CLBatteryManager *)manager statusText:(NSString *)statusText;
- (CLBatteryVisualState)limitOnlyVisualStateForManager:(CLBatteryManager *)manager;
- (NSString *)limitOnlyStatusTextForManager:(CLBatteryManager *)manager;
- (NSString *)limitOnlyLevelNameForManager:(CLBatteryManager *)manager;
- (NSString *)limitOnlyIconNameForState:(CLBatteryVisualState)state manager:(CLBatteryManager *)manager;
- (CFTimeInterval)limitOnlyFlowDurationForState:(CLBatteryVisualState)state;
- (CGFloat)limitOnlyFlowOpacityForState:(CLBatteryVisualState)state;
@end

#pragma mark - 毛玻璃卡片

@interface CLGlassCard : UIView
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, weak) UIViewController *viewController;
@end

static NSString *CLFirstFailedRemovePathFromResult(NSDictionary *result) {
    NSArray *errors = result[@"errors"];
    if (![errors isKindOfClass:[NSArray class]]) {
        return nil;
    }
    for (id item in errors) {
        if (![item isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *line = (NSString *)item;
        NSRange mark = [line rangeOfString:@" remove failed"];
        if (mark.location == NSNotFound) {
            continue;
        }
        NSString *path = [line substringToIndex:mark.location];
        if (path.length == 0) {
            continue;
        }
        return path;
    }
    return nil;
}

static id CLPerformSelectorNoArg(id target, SEL selector) {
    if (!target || !selector || ![target respondsToSelector:selector]) {
        return nil;
    }
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
    return [target performSelector:selector];
#pragma clang diagnostic pop
}

static NSInteger CLEffectiveBatteryCurrentForManager(CLBatteryManager *manager);
static BOOL CLManagerLooksChargingForDisplay(CLBatteryManager *manager);
static BOOL CLManagerLooksDischargingForDisplay(CLBatteryManager *manager);
static NSString *CLDisplayedPowerStateForManager(CLBatteryManager *manager);
static BOOL CLDisplayedPowerStateUsesExternalPower(CLBatteryManager *manager);

static const void *kCLCardValueTitleKey = &kCLCardValueTitleKey;

static NSArray<NSString *> *CLKnownFilzaBundleIDs(void) {
    return @[
        @"com.tigisoftware.Filza",
        @"com.tigisoftware.Filza64bit",
        @"com.tigisoftware.filza",
        @"com.tigisoftware.filza64bit",
        @"com.filza.filemanager"
    ];
}

static NSArray *CLGetInstalledApplications(void) {
    Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
    id workspace = CLPerformSelectorNoArg(wsClass, NSSelectorFromString(@"defaultWorkspace"));
    for (NSString *selName in @[@"allInstalledApplications", @"allApplications"]) {
        id val = CLPerformSelectorNoArg(workspace, NSSelectorFromString(selName));
        if ([val isKindOfClass:[NSArray class]]) {
            return (NSArray *)val;
        }
    }
    return @[];
}

static BOOL CLCanOpenURLString(NSString *urlString) {
    if (urlString.length == 0) {
        return NO;
    }
    NSURL *url = [NSURL URLWithString:urlString];
    if (!url) {
        return NO;
    }
    return [[UIApplication sharedApplication] canOpenURL:url];
}

static NSArray<NSString *> *CLCollectFilzaInstallHints(void) {
    NSMutableArray<NSString *> *hints = [NSMutableArray array];
    NSArray *apps = CLGetInstalledApplications();
    NSMutableSet<NSString *> *installedBIDs = [NSMutableSet set];
    for (id app in apps) {
        NSString *bid = CLPerformSelectorNoArg(app, NSSelectorFromString(@"bundleIdentifier"));
        NSString *name = CLPerformSelectorNoArg(app, NSSelectorFromString(@"localizedName"));
        if (name.length == 0) {
            name = CLPerformSelectorNoArg(app, NSSelectorFromString(@"itemName"));
        }
        NSString *lower = [NSString stringWithFormat:@"%@ %@", bid ?: @"", name ?: @""].lowercaseString;
        if ([lower containsString:@"filza"]) {
            [hints addObject:[NSString stringWithFormat:@"installed: %@ (%@)", name ?: @"<no-name>", bid ?: @"<no-bid>"]];
            if (bid.length > 0) {
                [installedBIDs addObject:bid];
            }
        }
    }

    for (NSString *knownBid in CLKnownFilzaBundleIDs()) {
        [hints addObject:[NSString stringWithFormat:@"known-bid %@ installed=%@", knownBid, [installedBIDs containsObject:knownBid] ? @"yes" : @"no"]];
    }
    [hints addObject:[NSString stringWithFormat:@"canOpen fila:// = %@", CLCanOpenURLString(@"fila://") ? @"yes" : @"no"]];
    [hints addObject:[NSString stringWithFormat:@"canOpen filza:// = %@", CLCanOpenURLString(@"filza://") ? @"yes" : @"no"]];
    [hints addObject:[NSString stringWithFormat:@"canOpen filzaescaped:// = %@", CLCanOpenURLString(@"filzaescaped://") ? @"yes" : @"no"]];

    // Dedupe
    NSMutableArray<NSString *> *dedup = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSString *line in hints) {
        if (line.length == 0 || [seen containsObject:line]) {
            continue;
        }
        [seen addObject:line];
        [dedup addObject:line];
    }
    return dedup;
}

static NSString *CLNormalizedFilesystemPath(NSString *path) {
    if (path.length == 0) {
        return nil;
    }
    NSString *fixed = [path stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (fixed.length == 0 || ![fixed hasPrefix:@"/"]) {
        return nil;
    }
    fixed = [fixed stringByStandardizingPath];
    while (fixed.length > 1 && [fixed hasSuffix:@"/"]) {
        fixed = [fixed substringToIndex:fixed.length - 1];
    }
    return fixed;
}

static NSArray<NSString *> *CLRoothideAliasPaths(NSString *path) {
    NSString *normalized = CLNormalizedFilesystemPath(path);
    if (normalized.length == 0) {
        return @[];
    }

    NSRange marker = [normalized rangeOfString:@"/.jbroot-"];
    if (marker.location == NSNotFound) {
        return @[];
    }

    NSMutableArray<NSString *> *aliases = [NSMutableArray array];
    NSUInteger searchStart = marker.location + 1;
    NSArray<NSString *> *suffixes = @[
        @"/var/mobile/",
        @"/private/var/mobile/",
        @"/var/ChargeLimiter",
        @"/private/var/ChargeLimiter"
    ];
    for (NSString *suffix in suffixes) {
        NSRange suffixRange = [normalized rangeOfString:suffix
                                                options:0
                                                  range:NSMakeRange(searchStart, normalized.length - searchStart)];
        if (suffixRange.location == NSNotFound) {
            continue;
        }
        NSString *tail = [normalized substringFromIndex:suffixRange.location];
        [aliases addObject:tail];
        [aliases addObject:[@"/var/jb" stringByAppendingString:tail]];
        if ([tail hasPrefix:@"/private/"]) {
            [aliases addObject:[@"/var/jb" stringByAppendingString:[tail substringFromIndex:@"/private".length]]];
        }
    }
    return aliases;
}

static NSArray<NSString *> *CLFilesystemPathVariants(NSString *path) {
    NSString *normalized = CLNormalizedFilesystemPath(path);
    if (normalized.length == 0) {
        return @[];
    }

    NSMutableArray<NSString *> *variants = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    NSMutableArray<NSString *> *queue = [NSMutableArray arrayWithObject:normalized];
    while (queue.count > 0) {
        NSString *current = CLNormalizedFilesystemPath(queue.firstObject);
        [queue removeObjectAtIndex:0];
        if (current.length == 0 || [seen containsObject:current]) {
            continue;
        }

        [seen addObject:current];
        [variants addObject:current];

        NSString *resolved = CLNormalizedFilesystemPath([current stringByResolvingSymlinksInPath]);
        if (resolved.length > 0 && ![seen containsObject:resolved]) {
            [queue addObject:resolved];
        }

        if ([current hasPrefix:@"/private/"]) {
            NSString *stripped = CLNormalizedFilesystemPath([current substringFromIndex:@"/private".length]);
            if (stripped.length > 0 && ![seen containsObject:stripped]) {
                [queue addObject:stripped];
            }
        } else if ([current hasPrefix:@"/"]) {
            NSString *prefixed = CLNormalizedFilesystemPath([@"/private" stringByAppendingString:current]);
            if (prefixed.length > 0 && ![seen containsObject:prefixed]) {
                [queue addObject:prefixed];
            }
        }

        for (NSString *alias in CLRoothideAliasPaths(current)) {
            NSString *normalizedAlias = CLNormalizedFilesystemPath(alias);
            if (normalizedAlias.length > 0 && ![seen containsObject:normalizedAlias]) {
                [queue addObject:normalizedAlias];
            }
        }
    }
    return variants;
}

static NSString *CLBuildFilzaDebugReport(NSString *targetPath, NSArray<NSURL *> *candidates, NSArray<NSString *> *attemptLogs) {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSString *appDocsPath = getAppDocumentsPath_C() ?: @"";
    NSString *confPath = getConfPath_C() ?: @"";
    NSString *normalizedTargetPath = CLNormalizedFilesystemPath(targetPath) ?: @"";
    NSString *resolvedTargetPath = CLNormalizedFilesystemPath([normalizedTargetPath stringByResolvingSymlinksInPath]) ?: @"";
    BOOL targetIsDir = NO;
    BOOL targetExists = (targetPath.length > 0) && [[NSFileManager defaultManager] fileExistsAtPath:targetPath isDirectory:&targetIsDir];
    BOOL confExists = (confPath.length > 0) && [[NSFileManager defaultManager] fileExistsAtPath:confPath];

    [lines addObject:@"[ChargeLimiter Filza Debug]"];
    [lines addObject:[NSString stringWithFormat:@"bundleID=%@", NSBundle.mainBundle.bundleIdentifier ?: @""]];
    [lines addObject:[NSString stringWithFormat:@"home=%@", NSHomeDirectory() ?: @""]];
    [lines addObject:[NSString stringWithFormat:@"appDocuments=%@", appDocsPath]];
    [lines addObject:[NSString stringWithFormat:@"confPath=%@", confPath]];
    [lines addObject:[NSString stringWithFormat:@"targetPath=%@", targetPath ?: @""]];
    [lines addObject:[NSString stringWithFormat:@"normalizedTargetPath=%@", normalizedTargetPath]];
    [lines addObject:[NSString stringWithFormat:@"resolvedTargetPath=%@", resolvedTargetPath]];
    [lines addObject:[NSString stringWithFormat:@"targetExists=%@ isDir=%@", targetExists ? @"yes" : @"no", targetIsDir ? @"yes" : @"no"]];
    [lines addObject:[NSString stringWithFormat:@"confExists=%@", confExists ? @"yes" : @"no"]];
    [lines addObject:[NSString stringWithFormat:@"canOpen(filza://)=%@", CLCanOpenURLString(@"filza://") ? @"yes" : @"no"]];
    [lines addObject:[NSString stringWithFormat:@"canOpen(filzaescaped://)=%@", CLCanOpenURLString(@"filzaescaped://") ? @"yes" : @"no"]];
    NSArray<NSString *> *pathVariants = CLFilesystemPathVariants(targetPath);
    [lines addObject:[NSString stringWithFormat:@"pathVariantCount=%lu", (unsigned long)pathVariants.count]];
    for (NSUInteger i = 0; i < pathVariants.count; i++) {
        [lines addObject:[NSString stringWithFormat:@"path[%lu]=%@", (unsigned long)i, pathVariants[i] ?: @"<nil>"]];
    }
    [lines addObject:[NSString stringWithFormat:@"candidateCount=%lu", (unsigned long)candidates.count]];
    for (NSUInteger i = 0; i < candidates.count; i++) {
        NSURL *u = candidates[i];
        NSString *result = (i < attemptLogs.count) ? attemptLogs[i] : @"not-tried";
        [lines addObject:[NSString stringWithFormat:@"[%lu] %@ => %@", (unsigned long)i, u.absoluteString ?: @"<nil>", result]];
    }

    NSArray<NSString *> *hints = CLCollectFilzaInstallHints();
    if (hints.count == 0) {
        [lines addObject:@"filzaHints=none"];
    } else {
        [lines addObject:@"filzaHints:"];
        for (NSString *hint in hints) {
            [lines addObject:[NSString stringWithFormat:@"- %@", hint]];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

static void CLPresentFilzaOpenedWithoutPathAlert(UIViewController *vc, NSString *targetPath) {
    if (!vc) {
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"已打开 Filza")
                                                                   message:CLL(@"当前 Filza 版本未接受目录直达 URL，已复制路径，请在 Filza 中粘贴后前往。")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
    [UIPasteboard generalPasteboard].string = targetPath ?: @"";
}

static void CLPresentFilzaFailureAlert(UIViewController *vc, NSString *targetPath, NSArray<NSURL *> *candidates, NSArray<NSString *> *attemptLogs) {
    if (!vc) {
        return;
    }
    NSString *debugInfo = CLBuildFilzaDebugReport(targetPath, candidates, attemptLogs);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"未检测到 Filza")
                                                                   message:CLL(@"请先安装 Filza 文件管理器，再重试跳转。")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"复制路径")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [UIPasteboard generalPasteboard].string = targetPath ?: @"";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"复制调试信息")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [UIPasteboard generalPasteboard].string = debugInfo ?: @"";
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    [vc presentViewController:alert animated:YES completion:nil];
}

static void CLOpenPathInFilza(UIViewController *vc, NSString *path) {
    if (path.length == 0 || vc == nil) {
        return;
    }

    NSMutableArray<NSURL *> *candidates = [NSMutableArray array];
    NSArray<NSString *> *schemes = @[@"fila", @"filza", @"filzaescaped"];
    for (NSString *p in CLFilesystemPathVariants(path)) {
        if (p.length == 0) continue;
        NSString *encodedPath = [p stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLPathAllowedCharacterSet]];
        if (encodedPath.length == 0) continue;
        NSString *queryEncodedPath = [p stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *fileURLPath = [NSString stringWithFormat:@"file://%@", p];
        NSString *queryEncodedFileURLPath = [fileURLPath stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        NSString *withTrailingSlash = [p hasSuffix:@"/"] ? p : [p stringByAppendingString:@"/"];
        NSString *queryEncodedTrailing = [withTrailingSlash stringByAddingPercentEncodingWithAllowedCharacters:[NSCharacterSet URLQueryAllowedCharacterSet]];
        for (NSString *scheme in schemes) {
            NSURL *u1 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view%@", scheme, encodedPath]];
            NSURL *u2 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view?path=%@", scheme, encodedPath]];
            NSURL *u3 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view?path=%@", scheme, queryEncodedPath ?: encodedPath]];
            NSURL *u4 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view?path=%@", scheme, queryEncodedFileURLPath ?: @""]];
            NSURL *u5 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view?path=%@", scheme, queryEncodedTrailing ?: queryEncodedPath ?: encodedPath]];
            if (u1) [candidates addObject:u1];
            if (u2) [candidates addObject:u2];
            if (u3) [candidates addObject:u3];
            if (u4) [candidates addObject:u4];
            if (u5) [candidates addObject:u5];
        }
    }

    // Dedupe deep-link candidates first.
    NSMutableArray<NSURL *> *deduped = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    for (NSURL *u in candidates) {
        NSString *abs = u.absoluteString ?: @"";
        if (abs.length == 0 || [seen containsObject:abs]) {
            continue;
        }
        [seen addObject:abs];
        [deduped addObject:u];
    }
    candidates = deduped;
    NSUInteger deepLinkCount = candidates.count;

    for (NSString *scheme in schemes) {
        NSURL *probe1 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://", scheme]];
        NSURL *probe2 = [NSURL URLWithString:[NSString stringWithFormat:@"%@://view", scheme]];
        if (probe1) [candidates addObject:probe1];
        if (probe2) [candidates addObject:probe2];
    }

    // Dedupe again after adding probes.
    deduped = [NSMutableArray array];
    seen = [NSMutableSet set];
    for (NSURL *u in candidates) {
        NSString *abs = u.absoluteString ?: @"";
        if (abs.length == 0 || [seen containsObject:abs]) {
            continue;
        }
        [seen addObject:abs];
        [deduped addObject:u];
    }
    candidates = deduped;

    if (candidates.count == 0) {
        CLPresentFilzaFailureAlert(vc, path, candidates, @[]);
        return;
    }

    __weak UIViewController *weakVC = vc;
    __block NSUInteger idx = 0;
    __block NSMutableArray<NSString *> *attemptLogs = [NSMutableArray array];
    __block void (^tryOpen)(void) = nil;
    tryOpen = ^{
        if (idx >= candidates.count) {
            CLPresentFilzaFailureAlert(weakVC, path, candidates, attemptLogs);
            tryOpen = nil;
            return;
        }

        NSURL *url = candidates[idx++];
        __block BOOL handled = NO;
        void (^finish)(BOOL, NSString *) = ^(BOOL success, NSString *source) {
            if (handled) {
                return;
            }
            handled = YES;
            [attemptLogs addObject:[NSString stringWithFormat:@"%@ (%@)", success ? @"ok" : @"fail", source ?: @""]];
            if (success) {
                NSUInteger succeededIndex = idx - 1;
                if (succeededIndex >= deepLinkCount) {
                    CLPresentFilzaOpenedWithoutPathAlert(weakVC, path);
                }
                tryOpen = nil;
                return;
            }
            if (tryOpen) {
                tryOpen();
            }
        };

        [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:^(BOOL success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                finish(success, @"completion");
            });
        }];

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(700 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
            if (!handled) {
                finish(NO, @"timeout");
            }
        });
    };
    tryOpen();
}

static NSString *CLNumberedPathsText(NSArray<NSString *> *paths) {
    if (![paths isKindOfClass:[NSArray class]] || paths.count == 0) {
        return @"";
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray arrayWithCapacity:paths.count];
    [paths enumerateObjectsUsingBlock:^(NSString * _Nonnull obj, NSUInteger idx, BOOL * _Nonnull stop) {
        if (![obj isKindOfClass:[NSString class]] || obj.length == 0) {
            return;
        }
        [lines addObject:[NSString stringWithFormat:@"%lu. %@", (unsigned long)(idx + 1), obj]];
    }];
    return [lines componentsJoinedByString:@"\n"];
}

static NSString *CLFrequencyString(NSInteger frequency) {
    if (frequency <= 1) return CLL(@"1 秒");
    if (frequency <= 20) return CLL(@"20 秒");
    if (frequency <= 60) return CLL(@"1 分钟");
    return CLL(@"10 分钟");
}

// 卡片行的统一度量。图标行（值行 / 开关行 / 导航行）、分隔线和卡内说明行的左缘都由
// 这三个值推出，改一处即全卡对齐，不会出现"行名在 50pt、分隔线在 48pt"的漂移。
static const CGFloat kCLCardIconLeading = 16.0;
static const CGFloat kCLCardIconWidth = 22.0;
static const CGFloat kCLCardIconTitleGap = 12.0;
static const CGFloat kCLCardTitleLeading = kCLCardIconLeading + kCLCardIconWidth + kCLCardIconTitleGap; // 50

@implementation CLGlassCard

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setupUI];
    }
    return self;
}

- (void)setupUI {
    self.layer.cornerRadius = 12;
    self.layer.masksToBounds = YES;
    self.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    
    self.contentStack = [[UIStackView alloc] init];
    self.contentStack.axis = UILayoutConstraintAxisVertical;
    self.contentStack.spacing = 0;
    self.contentStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:self.contentStack];
    
    [NSLayoutConstraint activateConstraints:@[
        [self.contentStack.topAnchor constraintEqualToAnchor:self.topAnchor],
        [self.contentStack.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.contentStack.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [self.contentStack.bottomAnchor constraintEqualToAnchor:self.bottomAnchor]
    ]];
}

- (void)addRowWithIcon:(NSString *)iconName title:(NSString *)title value:(NSString *)value color:(UIColor *)color {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    UIColor *iconColor = color ?: [UIColor systemBlueColor];
    iconView.tintColor = iconColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];
    
    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.textAlignment = NSTextAlignmentRight;
    // 窄屏上「会话状态」「生效验证」这类长值（最长约 15 字）与行名的固有宽度之和会超过
    // 可用宽度，而两个标签的压缩优先级都是默认 750，谁被压是未定义的。这里定死方向：
    // 行名不参与压缩，值按比例缩字号让位，最窄 320pt 屏也不截断行名。
    valueLabel.adjustsFontSizeToFitWidth = YES;
    valueLabel.minimumScaleFactor = 0.6;
    valueLabel.tag = [title hash];
    objc_setAssociatedObject(valueLabel, kCLCardValueTitleKey, title, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [row addSubview:valueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kCLCardIconLeading],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:kCLCardIconWidth],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:kCLCardIconTitleGap],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kCLCardIconLeading],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:8]
    ]];
    [titleLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [self.contentStack addArrangedSubview:row];
}

// 卡内说明行（仅限流「高温模拟」卡的通道说明与巨魔形态提示）。不用裸 UILabel 直接进
// contentStack：那样说明首行会紧贴上方分隔线、末行直接顶到卡片下边缘。上下各 8pt
// 内边距，左缘与行名对齐而不是卡片左缘，卡内所有文字左缘才一致。
- (UIView *)addNoteRowWithText:(NSString *)text {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text ?: @"";
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = 0;
    [row addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
        [label.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kCLCardTitleLeading],
        [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kCLCardIconLeading]
    ]];

    [self.contentStack addArrangedSubview:row];
    return row;
}

- (void)addSectionHeader:(NSString *)title {
    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [[UILabel alloc] init];
    label.text = title;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    label.textColor = [UIColor secondaryLabelColor];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [header addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [header.heightAnchor constraintEqualToConstant:36],
        [label.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:16],
        [label.bottomAnchor constraintEqualToAnchor:header.bottomAnchor constant:-6]
    ]];

    [self.contentStack addArrangedSubview:header];
}

// 带副标题的行（limit-only-idle-thermal-level）：与「完整控制」热模拟卡的两行档位同一信息
// 结构——档位选择 + 一句话说明该时段何时生效、代价是什么。行高随副标题行数自适应。
- (void)addRowWithIcon:(NSString *)iconName
                 title:(NSString *)title
              subtitle:(NSString *)subtitle
                 value:(NSString *)value
                 color:(UIColor *)color {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    UIColor *iconColor = color ?: [UIColor systemBlueColor];
    iconView.tintColor = iconColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.text = subtitle ?: @"";
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    subtitleLabel.numberOfLines = 0;
    [row addSubview:subtitleLabel];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.tag = [title hash];
    objc_setAssociatedObject(valueLabel, kCLCardValueTitleKey, title, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [row addSubview:valueLabel];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:56],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kCLCardIconLeading],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:kCLCardIconWidth],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:kCLCardIconTitleGap],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:9],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:valueLabel.leadingAnchor constant:-8],
        [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-9],
        [valueLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kCLCardIconLeading],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:8]
    ]];

    [self.contentStack addArrangedSubview:row];
}

- (void)addSwitchRowWithIcon:(NSString *)iconName title:(NSString *)title isOn:(BOOL)isOn color:(UIColor *)color tag:(NSInteger)tag onChange:(void(^)(BOOL))onChange {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    UIColor *iconColor = color ?: [UIColor systemBlueColor];
    iconView.tintColor = isOn ? iconColor : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];

    
    UISwitch *switchView = [[UISwitch alloc] init];
    switchView.translatesAutoresizingMaskIntoConstraints = NO;
    switchView.on = isOn;
    switchView.tag = tag;
    switchView.onTintColor = iconColor;
    switchView.transform = CGAffineTransformMakeScale(0.85, 0.85);
    [row addSubview:switchView];
    
    [switchView addTarget:self action:@selector(switchChanged:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(switchView, "onChange", onChange, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(switchView, "iconView", iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(switchView, "iconColor", iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kCLCardIconLeading],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:kCLCardIconWidth],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:kCLCardIconTitleGap],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        // 开关行右缘保持既有 12pt，不随图标行度量改动
        [switchView.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
        [switchView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];
    
    [self.contentStack addArrangedSubview:row];
}

- (void)switchChanged:(UISwitch *)sender {
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
    UIImageView *iconView = objc_getAssociatedObject(sender, "iconView");
    UIColor *iconColor = objc_getAssociatedObject(sender, "iconColor");
    if (iconView) {
        iconView.tintColor = sender.on ? (iconColor ?: [UIColor systemBlueColor])
                                       : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7];
    }
    void(^onChange)(BOOL) = objc_getAssociatedObject(sender, "onChange");
    if (onChange) {
        onChange(sender.on);
    }
}

- (UIView *)addSliderRowWithTitle:(NSString *)title value:(NSInteger)value minValue:(NSInteger)minValue maxValue:(NSInteger)maxValue color:(UIColor *)color tag:(NSInteger)tag onChange:(void(^)(NSInteger))onChange onLiveChange:(void(^)(NSInteger))onLiveChange {
    return [self addSliderRowWithTitle:title value:value minValue:minValue maxValue:maxValue color:color tag:tag suffix:@"%" onChange:onChange onLiveChange:onLiveChange];
}

- (UIView *)addSliderRowWithTitle:(NSString *)title value:(NSInteger)value minValue:(NSInteger)minValue maxValue:(NSInteger)maxValue color:(UIColor *)color tag:(NSInteger)tag suffix:(NSString *)suffix onChange:(void(^)(NSInteger))onChange onLiveChange:(void(^)(NSInteger))onLiveChange {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    
    // 标题
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];
    
    // 数值标签（可点击输入）
    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = [NSString stringWithFormat:@"%ld%@", (long)value, suffix];
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];
    valueLabel.textColor = color;
    valueLabel.textAlignment = NSTextAlignmentRight;
    valueLabel.tag = tag + 10000;
    valueLabel.userInteractionEnabled = YES;
    [row addSubview:valueLabel];
    
    // 点击数值弹出输入框
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(valueLabelTapped:)];
    [valueLabel addGestureRecognizer:tap];
    
    // 减号按钮
    UIButton *minusBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    minusBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [minusBtn setTitle:@"−" forState:UIControlStateNormal];
    minusBtn.titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightMedium];
    minusBtn.tintColor = color;
    minusBtn.backgroundColor = [color colorWithAlphaComponent:0.15];
    minusBtn.layer.cornerRadius = 16;
    minusBtn.tag = tag + 20000;
    [minusBtn addTarget:self action:@selector(minusBtnTapped:) forControlEvents:UIControlEventTouchUpInside];
    // 长按连续减
    UILongPressGestureRecognizer *longPressMinus = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(minusBtnLongPressed:)];
    longPressMinus.minimumPressDuration = 0.3;
    [minusBtn addGestureRecognizer:longPressMinus];
    [row addSubview:minusBtn];
    
    // 滑块
    UISlider *slider = [[UISlider alloc] init];
    slider.translatesAutoresizingMaskIntoConstraints = NO;
    slider.minimumValue = minValue;
    slider.maximumValue = maxValue;
    slider.value = value;
    slider.tintColor = color;
    slider.tag = tag;
    [row addSubview:slider];

    if (@available(iOS 10.0, *)) {
        objc_setAssociatedObject(slider, "lastHapticValue", @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    
    // 加号按钮
    UIButton *plusBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    plusBtn.translatesAutoresizingMaskIntoConstraints = NO;
    [plusBtn setTitle:@"+" forState:UIControlStateNormal];
    plusBtn.titleLabel.font = [UIFont systemFontOfSize:22 weight:UIFontWeightMedium];
    plusBtn.tintColor = color;
    plusBtn.backgroundColor = [color colorWithAlphaComponent:0.15];
    plusBtn.layer.cornerRadius = 16;
    plusBtn.tag = tag + 30000;
    [plusBtn addTarget:self action:@selector(plusBtnTapped:) forControlEvents:UIControlEventTouchUpInside];
    // 长按连续加
    UILongPressGestureRecognizer *longPressPlus = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(plusBtnLongPressed:)];
    longPressPlus.minimumPressDuration = 0.3;
    [plusBtn addGestureRecognizer:longPressPlus];
    [row addSubview:plusBtn];
    
    [slider addTarget:self action:@selector(sliderChanged:) forControlEvents:UIControlEventValueChanged];
    [slider addTarget:self action:@selector(sliderEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    
    // 关联对象
    objc_setAssociatedObject(slider, "onChange", onChange, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(slider, "onLiveChange", onLiveChange, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(slider, "valueLabel", valueLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(slider, "suffix", suffix, OBJC_ASSOCIATION_COPY_NONATOMIC);
    objc_setAssociatedObject(minusBtn, "slider", slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(plusBtn, "slider", slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(valueLabel, "slider", slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(valueLabel, "title", title, OBJC_ASSOCIATION_COPY_NONATOMIC);
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:75],
        // 标题和数值
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [valueLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [valueLabel.centerYAnchor constraintEqualToAnchor:titleLabel.centerYAnchor],
        // 减号按钮
        [minusBtn.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [minusBtn.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:10],
        [minusBtn.widthAnchor constraintEqualToConstant:32],
        [minusBtn.heightAnchor constraintEqualToConstant:32],
        // 滑块
        [slider.leadingAnchor constraintEqualToAnchor:minusBtn.trailingAnchor constant:10],
        [slider.trailingAnchor constraintEqualToAnchor:plusBtn.leadingAnchor constant:-10],
        [slider.centerYAnchor constraintEqualToAnchor:minusBtn.centerYAnchor],
        // 加号按钮
        [plusBtn.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [plusBtn.centerYAnchor constraintEqualToAnchor:minusBtn.centerYAnchor],
        [plusBtn.widthAnchor constraintEqualToConstant:32],
        [plusBtn.heightAnchor constraintEqualToConstant:32]
    ]];
    
    [self.contentStack addArrangedSubview:row];
    return row;
}

#pragma mark - 微调按钮事件

- (void)minusBtnTapped:(UIButton *)sender {
    UISlider *slider = objc_getAssociatedObject(sender, "slider");
    [self adjustSlider:slider byAmount:-1];
}

- (void)plusBtnTapped:(UIButton *)sender {
    UISlider *slider = objc_getAssociatedObject(sender, "slider");
    [self adjustSlider:slider byAmount:1];
}

- (void)minusBtnLongPressed:(UILongPressGestureRecognizer *)gesture {
    UIButton *btn = (UIButton *)gesture.view;
    UISlider *slider = objc_getAssociatedObject(btn, "slider");
    
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self startContinuousAdjust:slider amount:-1 button:btn];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        [self stopContinuousAdjust];
    }
}

- (void)plusBtnLongPressed:(UILongPressGestureRecognizer *)gesture {
    UIButton *btn = (UIButton *)gesture.view;
    UISlider *slider = objc_getAssociatedObject(btn, "slider");
    
    if (gesture.state == UIGestureRecognizerStateBegan) {
        [self startContinuousAdjust:slider amount:1 button:btn];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        [self stopContinuousAdjust];
    }
}

- (void)startContinuousAdjust:(UISlider *)slider amount:(NSInteger)amount button:(UIButton *)button {
    // 存储当前调节的slider和方向
    objc_setAssociatedObject(self, "adjustingSlider", slider, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, "adjustAmount", @(amount), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    // 开始定时器，每 0.1 秒调节一次
    NSTimer *timer = [NSTimer scheduledTimerWithTimeInterval:0.1 target:self selector:@selector(continuousAdjustTick) userInfo:nil repeats:YES];
    objc_setAssociatedObject(self, "adjustTimer", timer, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

- (void)continuousAdjustTick {
    UISlider *slider = objc_getAssociatedObject(self, "adjustingSlider");
    NSNumber *amount = objc_getAssociatedObject(self, "adjustAmount");
    if (slider && amount) {
        [self adjustSlider:slider byAmount:amount.integerValue];
    }
}

- (void)stopContinuousAdjust {
    NSTimer *timer = objc_getAssociatedObject(self, "adjustTimer");
    [timer invalidate];
    UISlider *slider = objc_getAssociatedObject(self, "adjustingSlider");
    objc_setAssociatedObject(self, "adjustTimer", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, "adjustingSlider", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(self, "adjustAmount", nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    // 触发最终的 onChange
    if (slider) {
        [self sliderEnded:slider];
    }
}

- (void)adjustSlider:(UISlider *)slider byAmount:(NSInteger)amount {
    NSInteger newValue = (NSInteger)roundf(slider.value) + amount;
    newValue = MAX(slider.minimumValue, MIN(slider.maximumValue, newValue));
    [UIView animateWithDuration:0.1 animations:^{
        slider.value = newValue;
    }];
    
    // 更新标签（使用正确的后缀）
    UILabel *valueLabel = objc_getAssociatedObject(slider, "valueLabel");
    NSString *suffix = objc_getAssociatedObject(slider, "suffix") ?: @"%";
    valueLabel.text = [NSString stringWithFormat:@"%ld%@", (long)newValue, suffix];
    
    // 触发实时回调
    void(^onLiveChange)(NSInteger) = objc_getAssociatedObject(slider, "onLiveChange");
    if (onLiveChange) {
        onLiveChange(newValue);
    }
    
    // 触发最终回调
    void(^onChange)(NSInteger) = objc_getAssociatedObject(slider, "onChange");
    if (onChange) {
        onChange(newValue);
    }
    
    // 触觉反馈
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
}

#pragma mark - 点击数值输入

- (void)valueLabelTapped:(UITapGestureRecognizer *)gesture {
    UILabel *valueLabel = (UILabel *)gesture.view;
    UISlider *slider = objc_getAssociatedObject(valueLabel, "slider");
    NSString *title = objc_getAssociatedObject(valueLabel, "title");
    NSString *suffix = objc_getAssociatedObject(slider, "suffix") ?: @"%";
    
    NSInteger currentValue = (NSInteger)roundf(slider.value);
    NSInteger minValue = (NSInteger)slider.minimumValue;
    NSInteger maxValue = (NSInteger)slider.maximumValue;
    
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:[NSString stringWithFormat:CLL(@"请输入 %ld ~ %ld 之间的数值"), (long)minValue, (long)maxValue]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.text = [NSString stringWithFormat:@"%ld", (long)currentValue];
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.textAlignment = NSTextAlignmentCenter;
        textField.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightMedium];
        dispatch_async(dispatch_get_main_queue(), ^{
            [textField selectAll:nil];
        });
    }];
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSString *inputText = alert.textFields.firstObject.text;
        NSInteger inputValue = [inputText integerValue];
        inputValue = MAX(minValue, MIN(maxValue, inputValue));
        slider.value = inputValue;
        valueLabel.text = [NSString stringWithFormat:@"%ld%@", (long)inputValue, suffix];
        
        void(^onLiveChange)(NSInteger) = objc_getAssociatedObject(slider, "onLiveChange");
        if (onLiveChange) onLiveChange(inputValue);
        void(^onChange)(NSInteger) = objc_getAssociatedObject(slider, "onChange");
        if (onChange) onChange(inputValue);
    }]];
    
    [self.viewController presentViewController:alert animated:YES completion:nil];
}

- (void)sliderChanged:(UISlider *)sender {
    NSInteger value = (NSInteger)roundf(sender.value);
    UILabel *valueLabel = objc_getAssociatedObject(sender, "valueLabel");
    NSString *suffix = objc_getAssociatedObject(sender, "suffix") ?: @"%";
    valueLabel.text = [NSString stringWithFormat:@"%ld%@", (long)value, suffix];

    if (@available(iOS 10.0, *)) {
        NSNumber *lastValue = objc_getAssociatedObject(sender, "lastHapticValue");
        if (!lastValue || lastValue.integerValue != value) {
            NSInteger style = CLLocalIntegerForKey(@"SliderHapticStyle", 0);
            if (style < 0 || style > 3) {
                style = 2;
            }
            if (style != 0) {
                UIImpactFeedbackStyle impactStyle = UIImpactFeedbackStyleMedium;
                if (style == 1) impactStyle = UIImpactFeedbackStyleLight;
                if (style == 3) impactStyle = UIImpactFeedbackStyleHeavy;
                UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:impactStyle];
                [feedback impactOccurred];
                [feedback prepare];
            }
            objc_setAssociatedObject(sender, "lastHapticValue", @(value), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
    }
    
    // 实时更新回调（用于电池图标实时显示）
    void(^onLiveChange)(NSInteger) = objc_getAssociatedObject(sender, "onLiveChange");
    if (onLiveChange) {
        onLiveChange(value);
    }
}

- (void)sliderEnded:(UISlider *)sender {
    NSInteger value = (NSInteger)roundf(sender.value);
    sender.value = value;
    UILabel *valueLabel = objc_getAssociatedObject(sender, "valueLabel");
    NSString *suffix = objc_getAssociatedObject(sender, "suffix") ?: @"%";
    valueLabel.text = [NSString stringWithFormat:@"%ld%@", (long)value, suffix];
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
    void(^onChange)(NSInteger) = objc_getAssociatedObject(sender, "onChange");
    if (onChange) {
        onChange(value);
    }
}

- (void)addNavigationRowWithIcon:(NSString *)iconName title:(NSString *)title value:(NSString *)value color:(UIColor *)color target:(id)target action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.userInteractionEnabled = YES;
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = color ?: [UIColor systemBlueColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];
    
    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightMedium];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.tag = [title hash];
    objc_setAssociatedObject(valueLabel, kCLCardValueTitleKey, title, OBJC_ASSOCIATION_COPY_NONATOMIC);
    [row addSubview:valueLabel];
    
    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.image = CLSymbolImage(@"chevron.right", nil);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [row addSubview:chevron];
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:action];
    [row addGestureRecognizer:tap];
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:kCLCardIconLeading],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:kCLCardIconWidth],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:kCLCardIconTitleGap],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-kCLCardIconLeading],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [chevron.widthAnchor constraintEqualToConstant:10],
        [valueLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-6],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];
    
    [self.contentStack addArrangedSubview:row];
}

- (UIView *)addSeparator {
    CGFloat hairline = 1.0 / UIScreen.mainScreen.scale;
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *separator = [[UIView alloc] init];
    separator.backgroundColor = [UIColor separatorColor];
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:separator];

    [NSLayoutConstraint activateConstraints:@[
        [container.heightAnchor constraintEqualToConstant:hairline],
        // 左缘与行名对齐，右缘到卡片边
        [separator.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:kCLCardTitleLeading],
        [separator.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [separator.heightAnchor constraintEqualToConstant:hairline],
        [separator.centerYAnchor constraintEqualToAnchor:container.centerYAnchor]
    ]];
    
    [self.contentStack addArrangedSubview:container];
    return container;
}

@end

#pragma mark - 历史统计页面

typedef NS_ENUM(NSInteger, CLHistoryMode) {
    CLHistoryModeShort = 0,
    CLHistoryModeLong = 1,
};

@interface CLHistoryChartView : UIView <UIGestureRecognizerDelegate>
@property (nonatomic, assign) CLHistoryMode mode;
@property (nonatomic, strong) NSArray<NSDictionary *> *data;
@property (nonatomic, assign) BOOL showAmperage;
@property (nonatomic, assign) BOOL showVoltage;
- (void)updateWithData:(NSArray<NSDictionary *> *)data mode:(CLHistoryMode)mode showAmperage:(BOOL)showAmperage showVoltage:(BOOL)showVoltage;
@end

@interface CLHistoryChartView ()
@property (nonatomic, strong) UIView *tooltipView;
@property (nonatomic, strong) UILabel *tooltipLabel;
@property (nonatomic, assign) NSInteger highlightIndex;
@end

@implementation CLHistoryChartView

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.highlightIndex = NSNotFound;
        [self setupTooltip];
        UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(handlePan:)];
        pan.delegate = self;
        pan.maximumNumberOfTouches = 1;
        pan.cancelsTouchesInView = NO;
        [self addGestureRecognizer:pan];
        
        UILongPressGestureRecognizer *press = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        press.minimumPressDuration = 0.2;
        press.delegate = self;
        [self addGestureRecognizer:press];
    }
    return self;
}

- (void)updateWithData:(NSArray<NSDictionary *> *)data mode:(CLHistoryMode)mode showAmperage:(BOOL)showAmperage showVoltage:(BOOL)showVoltage {
    self.data = data ?: @[];
    self.mode = mode;
    self.showAmperage = showAmperage;
    self.showVoltage = showVoltage;
    [self hideTooltip];
    [self setNeedsDisplay];
}

static CGFloat clamp(CGFloat v, CGFloat minv, CGFloat maxv) {
    if (v < minv) return minv;
    if (v > maxv) return maxv;
    return v;
}

- (CGRect)chartRectForBounds:(CGRect)bounds {
    CGFloat paddingLeft = 28;
    CGFloat paddingRight = 12;
    CGFloat paddingTop = 10;
    CGFloat paddingBottom = 34;
    return CGRectMake(paddingLeft, paddingTop, bounds.size.width - paddingLeft - paddingRight, bounds.size.height - paddingTop - paddingBottom);
}

- (void)setupTooltip {
    UIView *bubble = [[UIView alloc] initWithFrame:CGRectZero];
    bubble.backgroundColor = [[UIColor labelColor] colorWithAlphaComponent:0.05];
    bubble.layer.cornerRadius = 8;
    bubble.layer.masksToBounds = NO;
    bubble.layer.borderWidth = 0.5;
    bubble.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.7].CGColor;
    bubble.layer.shadowColor = [UIColor blackColor].CGColor;
    bubble.layer.shadowOpacity = 0.18;
    bubble.layer.shadowRadius = 5;
    bubble.layer.shadowOffset = CGSizeMake(0, 2);
    bubble.alpha = 0.0;
    
    UILabel *label = [[UILabel alloc] initWithFrame:CGRectZero];
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    label.textColor = [UIColor labelColor];
    label.numberOfLines = 0;
    label.textAlignment = NSTextAlignmentLeft;
    label.translatesAutoresizingMaskIntoConstraints = NO;
    [bubble addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [label.topAnchor constraintEqualToAnchor:bubble.topAnchor constant:6],
        [label.bottomAnchor constraintEqualToAnchor:bubble.bottomAnchor constant:-6],
        [label.leadingAnchor constraintEqualToAnchor:bubble.leadingAnchor constant:8],
        [label.trailingAnchor constraintEqualToAnchor:bubble.trailingAnchor constant:-8]
    ]];
    [self addSubview:bubble];
    self.tooltipView = bubble;
    self.tooltipLabel = label;
}

- (NSInteger)indexForLocation:(CGPoint)point {
    if (self.data.count == 0) return NSNotFound;
    CGRect chartRect = [self chartRectForBounds:self.bounds];
    if (point.x < chartRect.origin.x) point.x = chartRect.origin.x;
    if (point.x > chartRect.origin.x + chartRect.size.width) point.x = chartRect.origin.x + chartRect.size.width;
    CGFloat step = chartRect.size.width / MAX(self.data.count, 1);
    NSInteger index = (NSInteger)floor((point.x - chartRect.origin.x) / step);
    if (index < 0) index = 0;
    if (index >= (NSInteger)self.data.count) index = self.data.count - 1;
    return index;
}

- (NSString *)tooltipTextForIndex:(NSInteger)index {
    if (index < 0 || index >= (NSInteger)self.data.count) return @"";
    NSDictionary *item = self.data[index];
    if (self.mode == CLHistoryModeShort) {
        NSInteger cap = [item[@"CurrentCapacity"] integerValue];
        double tempRaw = [item[@"Temperature"] doubleValue];
        if (tempRaw > 200) tempRaw = tempRaw / 100.0;
        id ampVal = item[@"InstantAmperage"] ?: item[@"Amperage"] ?: item[@"IncomingCurrent"];
        NSInteger amp = [ampVal integerValue];
        id voltVal = item[@"Voltage"] ?: item[@"IncomingVoltage"];
        double volt = [voltVal doubleValue];
        if (volt > 1000) volt = volt / 1000.0;
        NSMutableString *text = [NSMutableString stringWithFormat:CLL(@"电量 %ld%%\n温度 %.1f℃"), (long)cap, tempRaw];
        if (self.showAmperage) {
            [text appendFormat:CLL(@"\n电流 %ld mA"), (long)amp];
        }
        if (self.showVoltage) {
            [text appendFormat:CLL(@"\n电压 %.2f V"), volt];
        }
        return text;
    }
    NSInteger cap = [item[@"NominalChargeCapacity"] integerValue];
    NSInteger cycles = [item[@"CycleCount"] integerValue];
    return [NSString stringWithFormat:CLL(@"容量 %ld mAh\n循环 %ld 次"), (long)cap, (long)cycles];
}

- (void)showTooltipAtIndex:(NSInteger)index location:(CGPoint)point {
    self.highlightIndex = index;
    NSString *text = [self tooltipTextForIndex:index];
    self.tooltipLabel.text = text;
    [self.tooltipLabel sizeToFit];
    
    CGSize maxSize = CGSizeMake(self.bounds.size.width - 24, CGFLOAT_MAX);
    CGSize labelSize = [self.tooltipLabel sizeThatFits:maxSize];
    CGFloat bubbleW = MIN(maxSize.width, labelSize.width + 16);
    CGFloat bubbleH = labelSize.height + 12;
    
    CGFloat x = point.x - bubbleW / 2.0;
    x = clamp(x, 8, self.bounds.size.width - bubbleW - 8);
    CGFloat y = 8;
    self.tooltipView.frame = CGRectMake(x, y, bubbleW, bubbleH);
    if (self.tooltipView.alpha < 1.0) {
        [UIView animateWithDuration:0.15 animations:^{
            self.tooltipView.alpha = 1.0;
        }];
    }
    [self setNeedsDisplay];
}

- (void)hideTooltip {
    self.highlightIndex = NSNotFound;
    if (self.tooltipView.alpha > 0.0) {
        [UIView animateWithDuration:0.15 animations:^{
            self.tooltipView.alpha = 0.0;
        }];
    }
    [self setNeedsDisplay];
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture {
    if (self.data.count == 0) return;
    CGPoint point = [gesture locationInView:self];
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        NSInteger index = [self indexForLocation:point];
        [self showTooltipAtIndex:index location:point];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        [self hideTooltip];
    }
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture {
    if (self.data.count == 0) return;
    CGPoint point = [gesture locationInView:self];
    if (gesture.state == UIGestureRecognizerStateBegan || gesture.state == UIGestureRecognizerStateChanged) {
        NSInteger index = [self indexForLocation:point];
        [self showTooltipAtIndex:index location:point];
    } else if (gesture.state == UIGestureRecognizerStateEnded || gesture.state == UIGestureRecognizerStateCancelled) {
        [self hideTooltip];
    }
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer {
    if ([gestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]]) {
        UIPanGestureRecognizer *pan = (UIPanGestureRecognizer *)gestureRecognizer;
        CGPoint v = [pan velocityInView:self];
        return fabs(v.x) > fabs(v.y);
    }
    return YES;
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    if ([otherGestureRecognizer isKindOfClass:[UISwipeGestureRecognizer class]]) {
        return YES;
    }
    return NO;
}

- (void)drawRect:(CGRect)rect {
    CGContextRef ctx = UIGraphicsGetCurrentContext();
    if (!ctx) return;
    
    CGRect bounds = self.bounds;
    CGRect chartRect = [self chartRectForBounds:bounds];
    
    CGContextSetStrokeColorWithColor(ctx, [UIColor separatorColor].CGColor);
    CGContextSetLineWidth(ctx, 0.5);
    for (int i = 1; i <= 3; i++) {
        CGFloat y = chartRect.origin.y + chartRect.size.height * i / 4.0;
        CGContextMoveToPoint(ctx, chartRect.origin.x, y);
        CGContextAddLineToPoint(ctx, chartRect.origin.x + chartRect.size.width, y);
    }
    CGContextStrokePath(ctx);
    
    CGContextSetStrokeColorWithColor(ctx, [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.25].CGColor);
    CGContextSetLineWidth(ctx, 0.5);
    CGContextMoveToPoint(ctx, chartRect.origin.x, chartRect.origin.y + chartRect.size.height);
    CGContextAddLineToPoint(ctx, chartRect.origin.x + chartRect.size.width, chartRect.origin.y + chartRect.size.height);
    CGContextStrokePath(ctx);
    
    if (self.data.count == 0) {
        NSDictionary *attrs = @{NSFontAttributeName: [UIFont systemFontOfSize:12],
                                NSForegroundColorAttributeName: [UIColor secondaryLabelColor]};
        NSString *text = CLL(@"暂无数据");
        CGSize sz = [text sizeWithAttributes:attrs];
        CGRect tr = CGRectMake(CGRectGetMidX(bounds) - sz.width / 2.0, CGRectGetMidY(bounds) - sz.height / 2.0, sz.width, sz.height);
        [text drawInRect:tr withAttributes:attrs];
        return;
    }
    
    NSUInteger count = self.data.count;
    CGFloat step = chartRect.size.width / MAX(count, 1);
    CGFloat barWidth = step * 0.32;
    CGFloat barGap = step * 0.08;
    
    NSMutableArray<NSNumber *> *caps = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *temps = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *amps = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *volts = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *cycles = [NSMutableArray arrayWithCapacity:count];
    NSMutableArray<NSNumber *> *capsLong = [NSMutableArray arrayWithCapacity:count];
    
    for (NSDictionary *item in self.data) {
        [caps addObject:@([item[@"CurrentCapacity"] integerValue])];
        double tempRaw = [item[@"Temperature"] doubleValue];
        if (tempRaw > 200) tempRaw = tempRaw / 100.0;
        [temps addObject:@(tempRaw)];
        id ampVal = item[@"InstantAmperage"] ?: item[@"Amperage"] ?: item[@"IncomingCurrent"];
        [amps addObject:@([ampVal integerValue])];
        id voltVal = item[@"Voltage"] ?: item[@"IncomingVoltage"];
        double v = [voltVal doubleValue];
        if (v > 1000) v = v / 1000.0;
        [volts addObject:@(v)];
        [cycles addObject:@([item[@"CycleCount"] integerValue])];
        [capsLong addObject:@([item[@"NominalChargeCapacity"] integerValue])];
    }
    
    CGFloat capMin = 0, capMax = 100;
    CGFloat tempMin = 0, tempMax = 0;
    CGFloat ampMin = 0, ampMax = 0;
    CGFloat voltMin = 0, voltMax = 0;
    CGFloat cycleMin = 0, cycleMax = 0;
    CGFloat capLongMin = 0, capLongMax = 0;
    
    if (self.mode == CLHistoryModeShort) {
        tempMin = CGFLOAT_MAX; tempMax = -CGFLOAT_MAX;
        ampMin = CGFLOAT_MAX; ampMax = -CGFLOAT_MAX;
        voltMin = CGFLOAT_MAX; voltMax = -CGFLOAT_MAX;
        for (NSUInteger i = 0; i < count; i++) {
            tempMin = MIN(tempMin, temps[i].doubleValue);
            tempMax = MAX(tempMax, temps[i].doubleValue);
            ampMin = MIN(ampMin, amps[i].doubleValue);
            ampMax = MAX(ampMax, amps[i].doubleValue);
            voltMin = MIN(voltMin, volts[i].doubleValue);
            voltMax = MAX(voltMax, volts[i].doubleValue);
        }
        if (tempMax - tempMin < 1) { tempMax = tempMin + 1; }
        if (ampMax - ampMin < 1) { ampMax = ampMin + 1; }
        if (voltMax - voltMin < 0.1) { voltMax = voltMin + 0.1; }
    } else {
        cycleMin = CGFLOAT_MAX; cycleMax = -CGFLOAT_MAX;
        capLongMin = CGFLOAT_MAX; capLongMax = -CGFLOAT_MAX;
        for (NSUInteger i = 0; i < count; i++) {
            cycleMin = MIN(cycleMin, cycles[i].doubleValue);
            cycleMax = MAX(cycleMax, cycles[i].doubleValue);
            capLongMin = MIN(capLongMin, capsLong[i].doubleValue);
            capLongMax = MAX(capLongMax, capsLong[i].doubleValue);
        }
        if (cycleMax - cycleMin < 1) { cycleMax = cycleMin + 1; }
        if (capLongMax - capLongMin < 1) { capLongMax = capLongMin + 1; }
    }
    
    UIColor *capColor = [UIColor systemGreenColor];
    UIColor *tempColor = [UIColor systemOrangeColor];
    UIColor *ampColor = [UIColor systemBlueColor];
    UIColor *voltColor = [UIColor systemPurpleColor];
    UIColor *cycleColor = [UIColor systemTealColor];

    // X 轴时间标签
    NSDictionary *timeAttrs = @{NSFontAttributeName: [UIFont systemFontOfSize:10 weight:UIFontWeightSemibold],
                                NSForegroundColorAttributeName: [UIColor secondaryLabelColor]};
    CGFloat minSpacing = 52.0;
    NSInteger maxLabels = (NSInteger)floor(chartRect.size.width / minSpacing);
    if (maxLabels < 2) {
        maxLabels = 2;
    }
    NSInteger labelCount = (NSInteger)MIN((NSUInteger)maxLabels, count);
    if (labelCount >= 2) {
        CGFloat labelY = CGRectGetMaxY(chartRect) + 6;
        for (NSInteger i = 0; i < labelCount; i++) {
            CGFloat t = (CGFloat)i / (CGFloat)(labelCount - 1);
            NSInteger idx = (NSInteger)round((count - 1) * t);
            if (idx < 0) idx = 0;
            if (idx >= (NSInteger)count) idx = count - 1;
            NSDictionary *item = self.data[idx];
            NSString *timeText = item[@"DisplayTime"];
            if (![timeText isKindOfClass:[NSString class]] || timeText.length == 0) {
                id raw = item[@"UpdateTime"];
                timeText = [raw isKindOfClass:[NSString class]] ? (NSString *)raw : @"";
            }
            if (timeText.length == 0) continue;
            CGSize tSize = [timeText sizeWithAttributes:timeAttrs];
            CGFloat x = chartRect.origin.x + step * idx + step / 2.0 - tSize.width / 2.0;
            CGRect tRect = CGRectMake(clamp(x, chartRect.origin.x, chartRect.origin.x + chartRect.size.width - tSize.width),
                                      labelY,
                                      tSize.width,
                                      tSize.height);
            [timeText drawInRect:tRect withAttributes:timeAttrs];
        }
    }
    
    for (NSUInteger i = 0; i < count; i++) {
        CGFloat xCenter = chartRect.origin.x + step * i + step / 2.0;
        if (self.mode == CLHistoryModeShort) {
            CGFloat capVal = clamp(caps[i].doubleValue, capMin, capMax);
            CGFloat capH = (capVal - capMin) / (capMax - capMin) * chartRect.size.height;
            CGFloat capX = xCenter - barWidth - barGap / 2.0;
            CGRect capRect = CGRectMake(capX, chartRect.origin.y + chartRect.size.height - capH, barWidth, capH);
            UIBezierPath *capPath = [UIBezierPath bezierPathWithRoundedRect:capRect cornerRadius:2];
            [capColor setFill];
            [capPath fill];
            
            CGFloat tVal = clamp(temps[i].doubleValue, tempMin, tempMax);
            CGFloat tH = (tVal - tempMin) / (tempMax - tempMin) * chartRect.size.height;
            CGFloat tX = xCenter + barGap / 2.0;
            CGRect tempRect = CGRectMake(tX, chartRect.origin.y + chartRect.size.height - tH, barWidth, tH);
            UIBezierPath *tempPath = [UIBezierPath bezierPathWithRoundedRect:tempRect cornerRadius:2];
            [tempColor setFill];
            [tempPath fill];
        } else {
            CGFloat capVal = clamp(capsLong[i].doubleValue, capLongMin, capLongMax);
            CGFloat capH = (capVal - capLongMin) / (capLongMax - capLongMin) * chartRect.size.height;
            CGRect capRect = CGRectMake(xCenter - barWidth / 2.0, chartRect.origin.y + chartRect.size.height - capH, barWidth, capH);
            UIBezierPath *capPath = [UIBezierPath bezierPathWithRoundedRect:capRect cornerRadius:2];
            [capColor setFill];
            [capPath fill];
        }
    }
    
    if (self.mode == CLHistoryModeShort) {
        if (self.showAmperage) {
            UIBezierPath *line = [UIBezierPath bezierPath];
            for (NSUInteger i = 0; i < count; i++) {
                CGFloat val = clamp(amps[i].doubleValue, ampMin, ampMax);
                CGFloat y = chartRect.origin.y + chartRect.size.height - (val - ampMin) / (ampMax - ampMin) * chartRect.size.height;
                CGFloat x = chartRect.origin.x + step * i + step / 2.0;
                if (i == 0) {
                    [line moveToPoint:CGPointMake(x, y)];
                } else {
                    [line addLineToPoint:CGPointMake(x, y)];
                }
            }
            [ampColor setStroke];
            line.lineWidth = 1.4;
            [line stroke];
        }
        if (self.showVoltage) {
            UIBezierPath *line = [UIBezierPath bezierPath];
            for (NSUInteger i = 0; i < count; i++) {
                CGFloat val = clamp(volts[i].doubleValue, voltMin, voltMax);
                CGFloat y = chartRect.origin.y + chartRect.size.height - (val - voltMin) / (voltMax - voltMin) * chartRect.size.height;
                CGFloat x = chartRect.origin.x + step * i + step / 2.0;
                if (i == 0) {
                    [line moveToPoint:CGPointMake(x, y)];
                } else {
                    [line addLineToPoint:CGPointMake(x, y)];
                }
            }
            [voltColor setStroke];
            line.lineWidth = 1.4;
            [line stroke];
        }
    } else {
        UIBezierPath *line = [UIBezierPath bezierPath];
        for (NSUInteger i = 0; i < count; i++) {
            CGFloat val = clamp(cycles[i].doubleValue, cycleMin, cycleMax);
            CGFloat y = chartRect.origin.y + chartRect.size.height - (val - cycleMin) / (cycleMax - cycleMin) * chartRect.size.height;
            CGFloat x = chartRect.origin.x + step * i + step / 2.0;
            if (i == 0) {
                [line moveToPoint:CGPointMake(x, y)];
            } else {
                [line addLineToPoint:CGPointMake(x, y)];
            }
        }
        [cycleColor setStroke];
        line.lineWidth = 1.4;
        [line stroke];
    }
    
    if (self.highlightIndex != NSNotFound && self.highlightIndex < (NSInteger)count) {
        NSInteger idx = self.highlightIndex;
        CGFloat x = chartRect.origin.x + step * idx + step / 2.0;
        CGContextSetStrokeColorWithColor(ctx, [[UIColor systemGrayColor] colorWithAlphaComponent:0.5].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextMoveToPoint(ctx, x, chartRect.origin.y);
        CGContextAddLineToPoint(ctx, x, chartRect.origin.y + chartRect.size.height);
        CGContextStrokePath(ctx);
        
        UIColor *accent = [UIColor systemBlueColor];
        CGFloat dotY = chartRect.origin.y + chartRect.size.height * 0.5;
        if (self.mode == CLHistoryModeShort) {
            CGFloat capVal = clamp(caps[idx].doubleValue, capMin, capMax);
            dotY = chartRect.origin.y + chartRect.size.height - (capVal - capMin) / (capMax - capMin) * chartRect.size.height;
        } else {
            CGFloat val = clamp(cycles[idx].doubleValue, cycleMin, cycleMax);
            dotY = chartRect.origin.y + chartRect.size.height - (val - cycleMin) / (cycleMax - cycleMin) * chartRect.size.height;
        }
        CGContextSetStrokeColorWithColor(ctx, [accent colorWithAlphaComponent:0.25].CGColor);
        CGContextSetLineWidth(ctx, 1.0);
        CGContextStrokeEllipseInRect(ctx, CGRectMake(x - 6, dotY - 6, 12, 12));
        CGContextSetFillColorWithColor(ctx, accent.CGColor);
        CGContextFillEllipseInRect(ctx, CGRectMake(x - 2.5, dotY - 2.5, 5, 5));
    }
}

@end

static NSString *CLHistoryPolicyStateLabel(NSString *policyState) {
    if ([policyState isEqualToString:@"hold_recharge"]) {
        return CLL(@"插电保持中 · 补电");
    }
    if ([policyState isEqualToString:@"hold"]) {
        return CLL(@"插电保持中");
    }
    if ([policyState isEqualToString:@"stopped"]) {
        return CLL(@"已连接电源 · 停止充电");
    }
    if ([policyState isEqualToString:@"temp_paused"]) {
        return CLL(@"温控暂停充电");
    }
    if ([policyState isEqualToString:@"no_inflow"]) {
        return CLL(@"停充时已禁流");
    }
    if ([policyState isEqualToString:@"charging"]) {
        return CLL(@"正在充电");
    }
    if ([policyState isEqualToString:@"external_idle"]) {
        return CLL(@"已连接电源 · 未充电");
    }
    if ([policyState isEqualToString:@"battery"]) {
        return CLL(@"使用电池");
    }
    return CLL(@"未知");
}

static NSString *CLHistoryPolicyReasonLabel(NSString *reason) {
    if ([reason isEqualToString:@"daemon_boot"]) {
        return CLL(@"守护启动后的初始状态");
    }
    if ([reason isEqualToString:@"battery_idle"]) {
        return CLL(@"当前未连接外部电源");
    }
    if ([reason isEqualToString:@"external_idle"]) {
        return CLL(@"已连接电源，等待系统电流变化");
    }
    if ([reason isEqualToString:@"charging_active"]) {
        return CLL(@"系统当前正在充电");
    }
    if ([reason isEqualToString:@"critical_low_battery"]) {
        return CLL(@"低电量保护，强制恢复充电");
    }
    if ([reason isEqualToString:@"temperature_high"]) {
        return CLL(@"温度达到上限，暂停充电");
    }
    if ([reason isEqualToString:@"temperature_hysteresis"]) {
        return CLL(@"温度未恢复，暂停充电");
    }
    if ([reason isEqualToString:@"full_charge_window"]) {
        return CLL(@"满充计划窗口内，暂时解除上限");
    }
    if ([reason isEqualToString:@"hold_target_reached"]) {
        return CLL(@"达到保持目标，停止充电");
    }
    if ([reason isEqualToString:@"hold_band_lower_reached"]) {
        return CLL(@"低于保持下边界，开始补电");
    }
    if ([reason isEqualToString:@"hold_monitoring"]) {
        return CLL(@"保持区间内等待下一次检查");
    }
    if ([reason isEqualToString:@"hold_recharge_active"]) {
        return CLL(@"保持补电进行中");
    }
    if ([reason isEqualToString:@"capacity_high"]) {
        return CLL(@"达到电量上限，停止充电");
    }
    if ([reason isEqualToString:@"temperature_recovered"]) {
        return CLL(@"温度恢复到安全范围，恢复充电");
    }
    if ([reason isEqualToString:@"capacity_low"]) {
        return CLL(@"低于电量下限，恢复充电");
    }
    if ([reason isEqualToString:@"plug_mode_start"]) {
        return CLL(@"插电即充模式下检测到接入电源");
    }
    if ([reason isEqualToString:@"edge_mode_stop"]) {
        return CLL(@"检测到旧模式配置，已按插电即充处理");
    }
    if ([reason isEqualToString:@"adaptor_disconnected"]) {
        return CLL(@"检测到拔掉电源");
    }
    if ([reason isEqualToString:@"stopped_command_or_inhibit"]) {
        return CLL(@"由于停充命令或系统抑制，保持停止");
    }
    if ([reason isEqualToString:@"no_inflow_active"]) {
        return CLL(@"禁流已生效");
    }
    if ([reason isEqualToString:@"smart_charge_temporarily_disabled"]) {
        return CLL(@"当前策略进入接管范围，已临时停用系统优化充电");
    }
    if ([reason isEqualToString:@"smart_charge_restored"]) {
        return CLL(@"当前策略退出接管范围，已尝试恢复系统优化充电");
    }
    if ([reason isEqualToString:@"smart_charge_permanently_disabled"]) {
        return CLL(@"根据当前配置，已关闭系统优化充电");
    }
    if ([reason isEqualToString:@"smart_charge_session_released"]) {
        return CLL(@"系统优化充电状态已变化，本工具结束当前接管会话");
    }
    return CLL(@"未知");
}

static NSString *CLHistorySmartChargeStatusLabel(NSInteger status, BOOL managedByDaemon) {
    switch (status) {
        case 0:
            return CLL(@"已关闭");
        case 1:
            return CLL(@"已启用");
        case 2:
            return CLL(@"满充窗口");
        case 3:
            return managedByDaemon ? CLL(@"已临时停用 · 由本工具控制") : CLL(@"已临时停用");
        default:
            return CLL(@"未知");
    }
}

static NSString *CLHistoryEventTimestampLabel(NSTimeInterval timestamp) {
    if (timestamp <= 0) {
        return @"--";
    }
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm";
    });
    formatter.locale = NSLocale.autoupdatingCurrentLocale;
    formatter.timeZone = NSTimeZone.localTimeZone;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

@interface CLHistoryViewController : UIViewController
@end

@interface CLHistoryViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) UISegmentedControl *segmentControl;
@property (nonatomic, strong) CLGlassCard *hintCard;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic, strong) UIButton *ampButton;
@property (nonatomic, strong) UIButton *voltButton;
@property (nonatomic, strong) CLGlassCard *tableCard;
@property (nonatomic, strong) CLGlassCard *eventCard;
@property (nonatomic, strong) CLHistoryChartView *chartView;
@property (nonatomic, strong) UILabel *pageLabel;
@property (nonatomic, strong) UIButton *prevButton;
@property (nonatomic, strong) UIButton *nextButton;
@property (nonatomic, strong) UIStackView *legendStack;
@property (nonatomic, strong) UISwitch *historyStatsSwitch;
@property (nonatomic, assign) BOOL historyStatsEnabled;
@property (nonatomic, strong) NSArray<NSDictionary *> *historyMin5;
@property (nonatomic, strong) NSArray<NSDictionary *> *historyHour;
@property (nonatomic, strong) NSArray<NSDictionary *> *historyDay;
@property (nonatomic, strong) NSArray<NSDictionary *> *historyMonth;
@property (nonatomic, strong) NSArray<NSDictionary *> *policyEventHistory;
@property (nonatomic, assign) NSInteger policyEventLastID;
@property (nonatomic, assign) NSInteger policyEventFilterIndex;
@property (nonatomic, assign) BOOL showAmperage;
@property (nonatomic, assign) BOOL showVoltage;
// 事件卡片渲染缓存：记录上次渲染对应的 (segment 维度, 时间范围, 过滤, 取值开关)，未变时跳过重建
@property (nonatomic, strong) NSString *eventCardRenderSignature;
@property (nonatomic, strong) NSTimer *refreshTimer;
@property (nonatomic, assign) NSInteger offsetMin5;
@property (nonatomic, assign) NSInteger offsetHour;
@property (nonatomic, assign) NSInteger offsetDay;
@property (nonatomic, assign) NSInteger offsetMonth;
@property (nonatomic, assign) CGSize lastChartSize;
@end

@implementation CLHistoryViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    CLApplyLanguageFromSettings();
    self.title = CLL(@"历史统计");
    self.showAmperage = NO;
    self.showVoltage = NO;
    self.historyStatsEnabled = [CLBatteryManager shared].historyStatsEnabled;
    [self setupUI];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languageDidChange)
                                                 name:CLAppLanguageDidChangeNotification
                                               object:nil];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.historyStatsEnabled = [CLBatteryManager shared].historyStatsEnabled;
    [self updateHistoryStatsSwitchStateAnimated:NO];
    [self refreshHistoryData];
    if (!self.refreshTimer) {
        self.refreshTimer = [NSTimer scheduledTimerWithTimeInterval:60.0 target:self selector:@selector(refreshHistoryData) userInfo:nil repeats:YES];
    }
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.refreshTimer invalidate];
    self.refreshTimer = nil;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (!CGSizeEqualToSize(self.chartView.bounds.size, self.lastChartSize)) {
        self.lastChartSize = self.chartView.bounds.size;
        [self updateHistoryTable];
    }
}

- (void)languageDidChange {
    CLApplyLanguageFromSettings();
    self.title = CLL(@"历史统计");
    for (UIView *v in self.view.subviews) {
        [v removeFromSuperview];
    }
    [self setupUI];
    [self updateHistoryStatsSwitchStateAnimated:NO];
    [self updateHistoryTable];
}

- (void)setupUI {
    [self setupNavigationBarItems];
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];
    
    self.mainStack = [[UIStackView alloc] init];
    self.mainStack.axis = UILayoutConstraintAxisVertical;
    self.mainStack.spacing = 16;
    self.mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:self.mainStack];
    
    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [self.mainStack.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor constant:20],
        [self.mainStack.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor constant:16],
        [self.mainStack.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor constant:-16],
        [self.mainStack.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor constant:-40],
        [self.mainStack.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor constant:-32]
    ]];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = CLL(@"历史统计");
    titleLabel.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    titleLabel.textColor = [UIColor labelColor];
    [self.mainStack addArrangedSubview:titleLabel];
    [self.mainStack setCustomSpacing:10 afterView:titleLabel];
    
    self.segmentControl = [[UISegmentedControl alloc] initWithItems:@[CLL(@"5分钟"), CLL(@"小时"), CLL(@"天"), CLL(@"月")]];
    self.segmentControl.selectedSegmentIndex = 0;
    self.segmentControl.translatesAutoresizingMaskIntoConstraints = NO;
    [self.segmentControl addTarget:self action:@selector(segmentChanged:) forControlEvents:UIControlEventValueChanged];
    [self.mainStack addArrangedSubview:self.segmentControl];
    [self.mainStack setCustomSpacing:12 afterView:self.segmentControl];
    
    self.hintCard = [[CLGlassCard alloc] init];
    [self setupHintCard];
    [self.mainStack addArrangedSubview:self.hintCard];
    [self.mainStack setCustomSpacing:12 afterView:self.hintCard];
    
    self.tableCard = [[CLGlassCard alloc] init];
    [self setupChartCard];
    [self.mainStack addArrangedSubview:self.tableCard];
    [self.mainStack setCustomSpacing:12 afterView:self.tableCard];

    self.eventCard = [[CLGlassCard alloc] init];
    [self.mainStack addArrangedSubview:self.eventCard];
    
    [self updateHintForSegment];
    [self updateHistoryTable];
}

- (void)setupNavigationBarItems {
    UILabel *label = [[UILabel alloc] init];
    label.text = CLL(@"统计");
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = [UIColor secondaryLabelColor];

    UISwitch *toggle = [[UISwitch alloc] init];
    [toggle addTarget:self action:@selector(historyStatsSwitchChanged:) forControlEvents:UIControlEventValueChanged];
    self.historyStatsSwitch = toggle;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[label, toggle]];
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.spacing = 8;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithCustomView:stack];
}

- (void)updateHistoryStatsSwitchStateAnimated:(BOOL)animated {
    if (!self.historyStatsSwitch) {
        return;
    }
    [self.historyStatsSwitch setOn:self.historyStatsEnabled animated:animated];
}

- (void)setupChartCard {
    UIView *header = [[UIView alloc] init];
    header.translatesAutoresizingMaskIntoConstraints = NO;
    
    self.prevButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.prevButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.prevButton setImage:CLSymbolImage(@"chevron.left", nil) forState:UIControlStateNormal];
    self.prevButton.tintColor = [UIColor labelColor];
    [self.prevButton addTarget:self action:@selector(prevPage) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:self.prevButton];
    
    self.pageLabel = [[UILabel alloc] init];
    self.pageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.pageLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    self.pageLabel.textColor = [UIColor secondaryLabelColor];
    self.pageLabel.textAlignment = NSTextAlignmentCenter;
    [header addSubview:self.pageLabel];
    
    self.nextButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.nextButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.nextButton setImage:CLSymbolImage(@"chevron.right", nil) forState:UIControlStateNormal];
    self.nextButton.tintColor = [UIColor labelColor];
    [self.nextButton addTarget:self action:@selector(nextPage) forControlEvents:UIControlEventTouchUpInside];
    [header addSubview:self.nextButton];
    
    [NSLayoutConstraint activateConstraints:@[
        [header.heightAnchor constraintEqualToConstant:36],
        [self.prevButton.leadingAnchor constraintEqualToAnchor:header.leadingAnchor constant:12],
        [self.prevButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [self.prevButton.widthAnchor constraintEqualToConstant:28],
        [self.prevButton.heightAnchor constraintEqualToConstant:28],
        [self.nextButton.trailingAnchor constraintEqualToAnchor:header.trailingAnchor constant:-12],
        [self.nextButton.centerYAnchor constraintEqualToAnchor:header.centerYAnchor],
        [self.nextButton.widthAnchor constraintEqualToConstant:28],
        [self.nextButton.heightAnchor constraintEqualToConstant:28],
        [self.pageLabel.centerXAnchor constraintEqualToAnchor:header.centerXAnchor],
        [self.pageLabel.centerYAnchor constraintEqualToAnchor:header.centerYAnchor]
    ]];
    
    [self.tableCard.contentStack addArrangedSubview:header];
    [self.tableCard addSeparator];
    
    self.chartView = [[CLHistoryChartView alloc] initWithFrame:CGRectZero];
    self.chartView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.chartView.heightAnchor constraintEqualToConstant:220].active = YES;
    [self.tableCard.contentStack addArrangedSubview:self.chartView];
    
    [self.tableCard addSeparator];
    
    UISwipeGestureRecognizer *swipeLeft = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(prevPage)];
    swipeLeft.direction = UISwipeGestureRecognizerDirectionLeft;
    swipeLeft.delegate = (id<UIGestureRecognizerDelegate>)self.chartView;
    [self.chartView addGestureRecognizer:swipeLeft];
    UISwipeGestureRecognizer *swipeRight = [[UISwipeGestureRecognizer alloc] initWithTarget:self action:@selector(nextPage)];
    swipeRight.direction = UISwipeGestureRecognizerDirectionRight;
    swipeRight.delegate = (id<UIGestureRecognizerDelegate>)self.chartView;
    [self.chartView addGestureRecognizer:swipeRight];

    UIView *legendRow = [[UIView alloc] init];
    legendRow.translatesAutoresizingMaskIntoConstraints = NO;
    self.legendStack = [[UIStackView alloc] init];
    self.legendStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.legendStack.axis = UILayoutConstraintAxisHorizontal;
    self.legendStack.alignment = UIStackViewAlignmentCenter;
    self.legendStack.spacing = 12;
    [legendRow addSubview:self.legendStack];
    
    [NSLayoutConstraint activateConstraints:@[
        [legendRow.heightAnchor constraintEqualToConstant:32],
        [self.legendStack.leadingAnchor constraintEqualToAnchor:legendRow.leadingAnchor constant:12],
        [self.legendStack.trailingAnchor constraintLessThanOrEqualToAnchor:legendRow.trailingAnchor constant:-12],
        [self.legendStack.centerYAnchor constraintEqualToAnchor:legendRow.centerYAnchor]
    ]];
    
    [self.tableCard.contentStack addArrangedSubview:legendRow];
}

- (void)setupHintCard {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    
    self.hintLabel = [[UILabel alloc] init];
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.hintLabel.font = [UIFont systemFontOfSize:13];
    self.hintLabel.textColor = [UIColor secondaryLabelColor];
    self.hintLabel.numberOfLines = 0;
    [row addSubview:self.hintLabel];
    
    UIStackView *toggleStack = [[UIStackView alloc] init];
    toggleStack.translatesAutoresizingMaskIntoConstraints = NO;
    toggleStack.axis = UILayoutConstraintAxisHorizontal;
    toggleStack.spacing = 8;
    toggleStack.alignment = UIStackViewAlignmentCenter;
    [row addSubview:toggleStack];
    
    self.ampButton = [self buildToggleButtonWithTitle:CLL(@"电流") action:@selector(ampTapped)];
    self.voltButton = [self buildToggleButtonWithTitle:CLL(@"电压") action:@selector(voltTapped)];
    [toggleStack addArrangedSubview:self.ampButton];
    [toggleStack addArrangedSubview:self.voltButton];
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:50],
        [self.hintLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
        [self.hintLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [self.hintLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12],
        [toggleStack.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],
        [toggleStack.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [self.hintLabel.trailingAnchor constraintLessThanOrEqualToAnchor:toggleStack.leadingAnchor constant:-12]
    ]];
    
    [self.hintCard.contentStack addArrangedSubview:row];
    [self updateToggleButtons];
}

- (UIButton *)buildToggleButtonWithTitle:(NSString *)title action:(SEL)action {
    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    button.layer.cornerRadius = 12;
    button.layer.masksToBounds = YES;
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    [button setTitle:title forState:UIControlStateNormal];
    [button addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [NSLayoutConstraint activateConstraints:@[
        [button.widthAnchor constraintGreaterThanOrEqualToConstant:48],
        [button.heightAnchor constraintEqualToConstant:24]
    ]];
    return button;
}

- (void)segmentChanged:(UISegmentedControl *)sender {
    [self updateHintForSegment];
    [self updateHistoryTableAnimated:YES];
}

- (void)ampTapped {
    self.showAmperage = !self.showAmperage;
    [self updateToggleButtons];
    [self updateHistoryTableAnimated:YES];
}

- (void)voltTapped {
    self.showVoltage = !self.showVoltage;
    [self updateToggleButtons];
    [self updateHistoryTableAnimated:YES];
}

- (void)updateToggleButtons {
    [self applyToggleStyle:self.ampButton selected:self.showAmperage];
    [self applyToggleStyle:self.voltButton selected:self.showVoltage];
}

- (void)applyToggleStyle:(UIButton *)button selected:(BOOL)selected {
    UIColor *bg = selected ? [UIColor systemBlueColor] : [UIColor tertiarySystemFillColor];
    UIColor *fg = selected ? [UIColor whiteColor] : [UIColor labelColor];
    button.backgroundColor = bg;
    [button setTitleColor:fg forState:UIControlStateNormal];
}

- (void)updateHintForSegment {
    BOOL showToggles = self.segmentControl.selectedSegmentIndex <= 1;
    self.ampButton.hidden = !showToggles;
    self.voltButton.hidden = !showToggles;
    if (!self.historyStatsEnabled) {
        self.hintLabel.text = CLL(@"统计已关闭，当前仅展示已有历史数据");
    } else if (showToggles) {
        self.hintLabel.text = CLL(@"默认显示电量/温度，点击右侧可展开电流、电压。左右滑动切换页");
    } else {
        self.hintLabel.text = CLL(@"该维度仅显示容量与循环次数。左右滑动切换页");
    }
}

- (void)historyStatsSwitchChanged:(UISwitch *)sender {
    if (sender.isOn) {
        [self setHistoryStatsEnabled:YES clearExisting:NO];
        return;
    }
    [self presentDisableHistoryStatsPrompt];
}

- (void)presentDisableHistoryStatsPrompt {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"关闭历史统计")
                                                                   message:CLL(@"关闭后将停止继续采集历史统计。你可以保留已有记录，或同时删除已有历史统计数据。")
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"保留历史记录") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setHistoryStatsEnabled:NO clearExisting:NO];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"删除历史记录") style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setHistoryStatsEnabled:NO clearExisting:YES];
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf updateHistoryStatsSwitchStateAnimated:YES];
    }]];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        alert.popoverPresentationController.barButtonItem = self.navigationItem.rightBarButtonItem;
        alert.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setHistoryStatsEnabled:(BOOL)enabled clearExisting:(BOOL)clearExisting {
    __weak typeof(self) weakSelf = self;
    [CLBatteryManager shared].historyStatsEnabled = enabled;
    if (!clearExisting) {
        self.historyStatsEnabled = enabled;
        [self updateHistoryStatsSwitchStateAnimated:YES];
        [self updateHintForSegment];
        [self refreshHistoryData];
        return;
    }
    [[CLBatteryManager shared] clearStatisticsWithCompletion:^(BOOL success) {
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.historyStatsEnabled = enabled;
            if (success) {
                weakSelf.historyMin5 = @[];
                weakSelf.historyHour = @[];
                weakSelf.historyDay = @[];
                weakSelf.historyMonth = @[];
                weakSelf.offsetMin5 = 0;
                weakSelf.offsetHour = 0;
                weakSelf.offsetDay = 0;
                weakSelf.offsetMonth = 0;
                weakSelf.policyEventHistory = @[];
                weakSelf.policyEventLastID = 0;
            }
            [weakSelf updateHistoryStatsSwitchStateAnimated:YES];
            [weakSelf updateHintForSegment];
            [weakSelf updateHistoryTable];
        });
    }];
}

- (NSArray<NSDictionary *> *)currentVisibleHistoryData {
    NSInteger idx = self.segmentControl.selectedSegmentIndex;
    return [self visibleDataForSegment:idx
                                  data:[self dataForSegment:idx]
                                offset:[self offsetForSegment:idx]
                                window:[self windowSizeForSegment:idx]];
}

- (void)rebuildPolicyEventCardForCurrentSelection {
    [self rebuildPolicyEventCardForVisibleData:[self currentVisibleHistoryData]
                                      segment:self.segmentControl.selectedSegmentIndex];
}

- (void)policyEventFilterChanged:(UISegmentedControl *)sender {
    self.policyEventFilterIndex = sender.selectedSegmentIndex;
    [self rebuildPolicyEventCardForCurrentSelection];
}

- (void)refreshHistoryData {
    [self refreshPolicyEventHistory];
    self.historyStatsEnabled = [CLBatteryManager shared].historyStatsEnabled;
    [self updateHistoryStatsSwitchStateAnimated:NO];
    [self updateHintForSegment];
    BOOL isInitial = (self.historyMin5.count == 0 && self.historyHour.count == 0 && self.historyDay.count == 0 && self.historyMonth.count == 0);
    NSDictionary *conf = nil;
    if (isInitial) {
        conf = @{
            @"min5": @{@"n": @10000, @"last_id": @0},
            @"hour": @{@"n": @1000, @"last_id": @0},
            @"day": @{@"n": @1000, @"last_id": @0},
            @"month": @{@"n": @1000, @"last_id": @0}
        };
    } else {
        conf = @{
            @"min5": @{@"n": @300, @"last_id": @([self lastIdForData:self.historyMin5 unit:300])},
            @"hour": @{@"n": @300, @"last_id": @([self lastIdForData:self.historyHour unit:3600])},
            @"day": @{@"n": @200, @"last_id": @([self lastIdForData:self.historyDay unit:86400])},
            @"month": @{@"n": @200, @"last_id": @([self lastIdForData:self.historyMonth unit:2592000])}
        };
    }
    __weak typeof(self) weakSelf = self;
    [[CLAPIClient shared] getStatisticsWithConf:conf completion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
        if (error || response == nil || [response[@"status"] intValue] != 0) {
            [weakSelf updateHistoryTable];
            return;
        }
        NSDictionary *data = response[@"data"];
        NSArray *min5 = [data[@"min5"] isKindOfClass:[NSArray class]] ? data[@"min5"] : @[];
        NSArray *hour = [data[@"hour"] isKindOfClass:[NSArray class]] ? data[@"hour"] : @[];
        NSArray *day = [data[@"day"] isKindOfClass:[NSArray class]] ? data[@"day"] : @[];
        NSArray *month = [data[@"month"] isKindOfClass:[NSArray class]] ? data[@"month"] : @[];
        if (isInitial) {
            weakSelf.historyMin5 = min5;
            weakSelf.historyHour = hour;
            weakSelf.historyDay = day;
            weakSelf.historyMonth = month;
        } else {
            weakSelf.historyMin5 = [weakSelf appendHistory:weakSelf.historyMin5 withNew:min5];
            weakSelf.historyHour = [weakSelf appendHistory:weakSelf.historyHour withNew:hour];
            weakSelf.historyDay = [weakSelf appendHistory:weakSelf.historyDay withNew:day];
            weakSelf.historyMonth = [weakSelf appendHistory:weakSelf.historyMonth withNew:month];
        }
        [weakSelf updateHistoryTable];
    }];
}

- (void)refreshPolicyEventHistory {
    BOOL isInitial = (self.policyEventHistory.count == 0);
    NSInteger limit = isInitial ? 5000 : 500;
    NSInteger lastID = isInitial ? 0 : self.policyEventLastID;
    __weak typeof(self) weakSelf = self;
    [[CLAPIClient shared] getPolicyEventsWithLimit:limit lastID:lastID completion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
        if (error || response == nil || [response[@"status"] intValue] != 0) {
            [weakSelf rebuildPolicyEventCardForCurrentSelection];
            return;
        }
        NSArray *eventHistory = [response[@"data"] isKindOfClass:[NSArray class]] ? response[@"data"] : @[];
        if (isInitial) {
            weakSelf.policyEventHistory = eventHistory;
        } else {
            weakSelf.policyEventHistory = [weakSelf appendPolicyEvents:weakSelf.policyEventHistory withNew:eventHistory];
        }
        weakSelf.policyEventLastID = [weakSelf lastPolicyEventID];
        // 数据变化后使事件卡片签名缓存失效，确保时间窗内新到的策略事件能被重建渲染出来
        weakSelf.eventCardRenderSignature = nil;
        [weakSelf rebuildPolicyEventCardForCurrentSelection];
    }];
}

- (NSInteger)lastPolicyEventID {
    id value = self.policyEventHistory.lastObject[@"id"];
    return [value respondsToSelector:@selector(integerValue)] ? [value integerValue] : 0;
}

- (NSArray<NSDictionary *> *)appendPolicyEvents:(NSArray<NSDictionary *> *)base withNew:(NSArray<NSDictionary *> *)incoming {
    if (incoming.count == 0) {
        return base ?: @[];
    }
    if (base.count == 0) {
        return incoming;
    }
    NSMutableArray<NSDictionary *> *merged = [base mutableCopy];
    NSInteger lastID = [self lastPolicyEventID];
    for (NSDictionary *item in incoming) {
        NSInteger eventID = [item[@"id"] integerValue];
        if (eventID <= lastID) {
            continue;
        }
        [merged addObject:item];
    }
    // 与服务端 policy_events DB 上限一致，避免 UI 侧镜像无限增长：
    // 镜像过大时每次切维度都全量遍历 + 整卡重建，是历史统计页卡死的放大器。
    NSUInteger cap = 5000;
    if (merged.count > cap) {
        NSRange keep = NSMakeRange(merged.count - cap, cap);
        merged = [[merged subarrayWithRange:keep] mutableCopy];
    }
    return merged;
}

- (NSString *)policyEventRangeTextForVisibleData:(NSArray<NSDictionary *> *)visible segment:(NSInteger)segment {
    if (visible.count == 0) {
        return CLL(@"暂无数据");
    }
    NSTimeInterval startTs = [visible.firstObject[@"UpdateTime"] doubleValue];
    NSTimeInterval endTs = [visible.lastObject[@"UpdateTime"] doubleValue];
    NSString *startText = [self formatHistoryTime:@(startTs) style:(segment >= 2 ? @"day" : @"time")];
    NSString *endText = [self formatHistoryTime:@(endTs) style:(segment >= 2 ? @"day" : @"time")];
    if (segment == 1) {
        startText = CLHistoryEventTimestampLabel(startTs);
        endText = CLHistoryEventTimestampLabel(endTs);
    } else if (segment == 2) {
        startText = [self formatHistoryTime:@(startTs) style:@"day"];
        endText = [self formatHistoryTime:@(endTs) style:@"day"];
    } else if (segment == 3) {
        startText = [self formatHistoryTime:@(startTs) style:@"month"];
        endText = [self formatHistoryTime:@(endTs) style:@"month"];
    }
    if (startText.length == 0 || endText.length == 0) {
        return CLL(@"暂无数据");
    }
    return [NSString stringWithFormat:@"%@ - %@", startText, endText];
}

- (NSInteger)policyEventCategoryForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        return 3;
    }
    if ([type isEqualToString:@"thermal_event"]) {
        return 4;
    }
    if ([type isEqualToString:@"hold_event"] || [type isEqualToString:@"hold_behavior_event"]) {
        return 2;
    }
    return 1;
}

- (BOOL)policyEventMatchesCurrentFilter:(NSDictionary *)item {
    NSInteger filterIndex = self.policyEventFilterIndex;
    if (filterIndex <= 0) {
        return YES;
    }
    return [self policyEventCategoryForItem:item] == filterIndex;
}

- (NSArray<NSDictionary *> *)policyEventSourceForCurrentFilter {
    NSArray<NSDictionary *> *source = self.policyEventHistory ?: @[];
    if (source.count == 0 || self.policyEventFilterIndex <= 0) {
        return source;
    }
    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    for (NSDictionary *item in source) {
        if ([self policyEventMatchesCurrentFilter:item]) {
            [filtered addObject:item];
        }
    }
    return filtered;
}

- (NSArray<NSDictionary *> *)policyEventsForVisibleData:(NSArray<NSDictionary *> *)visible fallbackUsed:(BOOL *)fallbackUsed {
    if (fallbackUsed) {
        *fallbackUsed = NO;
    }
    NSArray<NSDictionary *> *source = [self policyEventSourceForCurrentFilter];
    if (source.count == 0) {
        return @[];
    }

    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    if (visible.count > 0) {
        NSTimeInterval startTs = [visible.firstObject[@"UpdateTime"] doubleValue];
        NSTimeInterval endTs = [visible.lastObject[@"UpdateTime"] doubleValue];
        if (startTs > 0 && endTs > 0) {
            for (NSDictionary *item in source) {
                NSTimeInterval ts = [item[@"ts"] doubleValue];
                if (ts >= startTs && ts <= endTs) {
                    [filtered addObject:item];
                }
            }
        }
    }

    NSArray<NSDictionary *> *display = filtered;
    if (display.count == 0) {
        if (fallbackUsed) {
            *fallbackUsed = YES;
        }
        NSInteger limit = MIN((NSInteger)source.count, 8);
        if (limit <= 0) {
            return @[];
        }
        NSRange range = NSMakeRange(source.count - limit, limit);
        display = [source subarrayWithRange:range];
    }

    return [[display reverseObjectEnumerator] allObjects];
}

- (NSString *)policyEventTypeLabelForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        return CLL(@"接管");
    }
    if ([type isEqualToString:@"thermal_event"]) {
        return CLL(@"温控");
    }
    if ([type isEqualToString:@"hold_behavior_event"]) {
        return CLL(@"保持");
    }
    if ([type isEqualToString:@"hold_event"]) {
        return CLL(@"保持");
    }
    return CLL(@"状态");
}

- (NSString *)policyEventIconNameForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        return @"battery.100.circle";
    }
    if ([type isEqualToString:@"thermal_event"]) {
        return @"thermometer.medium";
    }
    if ([type isEqualToString:@"hold_behavior_event"]) {
        return @"timer";
    }
    if ([type isEqualToString:@"hold_event"]) {
        return @"arrow.triangle.2.circlepath";
    }
    return @"list.bullet.rectangle";
}

- (UIColor *)policyEventTintColorForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        return [UIColor systemBlueColor];
    }
    if ([type isEqualToString:@"thermal_event"]) {
        return [UIColor systemOrangeColor];
    }
    if ([type isEqualToString:@"hold_behavior_event"]) {
        return [UIColor systemGreenColor];
    }
    if ([type isEqualToString:@"hold_event"]) {
        return [UIColor systemGreenColor];
    }
    return [UIColor systemPurpleColor];
}

- (NSString *)policyEventDisplayTextForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        NSInteger fromStatus = [item[@"smart_charge_from"] integerValue];
        NSInteger toStatus = [item[@"smart_charge_to"] integerValue];
        NSString *fromLabel = CLHistorySmartChargeStatusLabel(fromStatus, fromStatus == 3);
        NSString *toLabel = CLHistorySmartChargeStatusLabel(toStatus, toStatus == 3);
        NSString *resolvedLabel = toLabel.length > 0 ? toLabel : fromLabel;
        if (fromLabel.length > 0 && toLabel.length > 0 && fromStatus != toStatus) {
            return [NSString stringWithFormat:@"%@  %@ -> %@", CLL(@"系统优化充电"), fromLabel, toLabel];
        }
        return [NSString stringWithFormat:@"%@  %@", CLL(@"系统优化充电"), resolvedLabel.length > 0 ? resolvedLabel : CLL(@"未知")];
    }
    if ([type isEqualToString:@"hold_behavior_event"]) {
        return CLL(@"插电保持配置已更新");
    }
    NSString *fromState = [item[@"from"] isKindOfClass:[NSString class]] ? item[@"from"] : @"";
    NSString *toState = [item[@"to"] isKindOfClass:[NSString class]] ? item[@"to"] : @"";
    NSString *toLabel = CLHistoryPolicyStateLabel(toState);
    if (fromState.length > 0 && ![fromState isEqualToString:toState]) {
        return [NSString stringWithFormat:@"%@ -> %@", CLHistoryPolicyStateLabel(fromState), toLabel];
    }
    return toLabel;
}

- (NSString *)policyEventTitleForItem:(NSDictionary *)item {
    return [NSString stringWithFormat:@"%@  [%@] %@",
            CLHistoryEventTimestampLabel([item[@"ts"] doubleValue]),
            [self policyEventTypeLabelForItem:item],
            [self policyEventDisplayTextForItem:item]];
}

- (NSString *)policyEventDetailForItem:(NSDictionary *)item {
    NSMutableArray<NSString *> *segments = [NSMutableArray array];
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    NSString *reason = [item[@"reason"] isKindOfClass:[NSString class]] ? item[@"reason"] : @"unknown";
    [segments addObject:CLHistoryPolicyReasonLabel(reason)];

    NSInteger capacity = [item[@"capacity"] integerValue];
    if (capacity > 0) {
        [segments addObject:[NSString stringWithFormat:@"%ld%%", (long)capacity]];
    }

    NSInteger current = [item[@"current"] integerValue];
    if (current != 0) {
        [segments addObject:[NSString stringWithFormat:@"%ld mA", (long)current]];
    }

    NSInteger temperature = [item[@"temperature"] integerValue];
    if (temperature > 0) {
        [segments addObject:[NSString stringWithFormat:@"%.1f°C", temperature / 100.0]];
    }

    NSNumber *holdCheckInterval = [item[@"hold_check_interval_minutes"] respondsToSelector:@selector(integerValue)] ? item[@"hold_check_interval_minutes"] : nil;
    if (holdCheckInterval != nil) {
        [segments addObject:[NSString stringWithFormat:@"%@ %@",
                             CLL(@"检查间隔"),
                             [NSString stringWithFormat:CLL(@"%ld 分钟"), (long)MAX(holdCheckInterval.integerValue, 1)]]];
    }

    NSInteger smartChargeStatus = [item[@"smart_charge_status"] integerValue];
    BOOL smartChargeManaged = [item[@"smart_charge_managed"] boolValue];
    if (![type isEqualToString:@"smart_charge_event"] && (smartChargeManaged || smartChargeStatus == 3)) {
        [segments addObject:CLHistorySmartChargeStatusLabel(smartChargeStatus, smartChargeManaged)];
    }

    return [segments componentsJoinedByString:@" · "];
}

- (UIView *)policyEventFilterRow {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UISegmentedControl *control = [[UISegmentedControl alloc] initWithItems:@[
        CLL(@"全部"),
        CLL(@"状态"),
        CLL(@"保持"),
        CLL(@"接管"),
        CLL(@"温控")
    ]];
    control.translatesAutoresizingMaskIntoConstraints = NO;
    control.selectedSegmentIndex = MAX(0, MIN(self.policyEventFilterIndex, (NSInteger)control.numberOfSegments - 1));
    control.selectedSegmentTintColor = [UIColor systemBlueColor];
    [control setTitleTextAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor labelColor]
    } forState:UIControlStateNormal];
    [control setTitleTextAttributes:@{
        NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
        NSForegroundColorAttributeName: [UIColor whiteColor]
    } forState:UIControlStateSelected];
    [control addTarget:self action:@selector(policyEventFilterChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:control];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [control.topAnchor constraintEqualToAnchor:row.topAnchor constant:6],
        [control.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-6],
        [control.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [control.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16]
    ]];
    return row;
}

- (UIView *)policyEventInfoRowWithText:(NSString *)text {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = [UIColor secondaryLabelColor];
    iconView.image = CLSymbolImage(@"clock", [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightMedium]);
    [row addSubview:iconView];

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text ?: @"";
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = 2;
    [row addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:38],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
        [iconView.widthAnchor constraintEqualToConstant:18],
        [iconView.heightAnchor constraintEqualToConstant:18],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [label.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10],
        [label.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:10],
        [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16]
    ]];

    return row;
}

- (UIView *)policyEventRowWithItem:(NSDictionary *)item {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = [self policyEventTintColorForItem:item];
    iconView.image = CLSymbolImage([self policyEventIconNameForItem:item], [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightMedium]);
    [row addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = [self policyEventTitleForItem:item];
    titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 2;
    [row addSubview:titleLabel];

    UILabel *detailLabel = [[UILabel alloc] init];
    detailLabel.translatesAutoresizingMaskIntoConstraints = NO;
    detailLabel.text = [self policyEventDetailForItem:item];
    detailLabel.font = [UIFont systemFontOfSize:12];
    detailLabel.textColor = [UIColor secondaryLabelColor];
    detailLabel.numberOfLines = 0;
    [row addSubview:detailLabel];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:56],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.topAnchor constraintEqualToAnchor:row.topAnchor constant:14],
        [iconView.widthAnchor constraintEqualToConstant:20],
        [iconView.heightAnchor constraintEqualToConstant:20],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:12],
        [titleLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [detailLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:4],
        [detailLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [detailLabel.trailingAnchor constraintEqualToAnchor:titleLabel.trailingAnchor],
        [detailLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10]
    ]];

    return row;
}

- (void)rebuildPolicyEventCardForVisibleData:(NSArray<NSDictionary *> *)visible segment:(NSInteger)segment {
    if (self.eventCard == nil) {
        return;
    }

    // 变化签名：segment 维度 + 可见时间范围 + 过滤 + 数据源是否相同。
    // 快速点击“同维度/同页/同过滤”时内容未变，跳过整卡重建，避免反复销毁重建一堆视图 + 整页重布局。
    NSTimeInterval visStart = [visible.firstObject[@"UpdateTime"] doubleValue];
    NSTimeInterval visEnd   = [visible.lastObject[@"UpdateTime"] doubleValue];
    NSString *signature = [NSString stringWithFormat:@"%ld|%.0f|%.0f|%ld|%d|%d",
                           (long)segment, floor(visStart), floor(visEnd),
                           (long)self.policyEventFilterIndex,
                           self.showAmperage, self.showVoltage];
    if ([self.eventCardRenderSignature isEqualToString:signature]) {
        return;
    }
    self.eventCardRenderSignature = signature;

    for (UIView *view in self.eventCard.contentStack.arrangedSubviews) {
        [self.eventCard.contentStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }

    BOOL fallbackUsed = NO;
    NSArray<NSDictionary *> *events = [self policyEventsForVisibleData:visible fallbackUsed:&fallbackUsed];
    UIView *header = [self historyCardHeaderWithTitle:CLL(@"策略事件时间线") count:events.count];
    [self.eventCard.contentStack addArrangedSubview:header];
    [self.eventCard addSeparator];
    [self.eventCard.contentStack addArrangedSubview:[self policyEventFilterRow]];
    [self.eventCard addSeparator];

    NSString *rangeText = [self policyEventRangeTextForVisibleData:visible segment:segment];
    NSString *infoText = nil;
    if (visible.count == 0 && events.count > 0) {
        infoText = [NSString stringWithFormat:CLL(@"当前暂无历史曲线数据，已显示最近 %ld 条持久化事件"), (long)events.count];
    } else if (events.count == 0) {
        infoText = [NSString stringWithFormat:CLL(@"当前页时间范围 %@ · 暂无策略事件"), rangeText];
    } else if (fallbackUsed) {
        infoText = [NSString stringWithFormat:CLL(@"当前页时间范围 %@ · 当前页无匹配事件，已显示最近 %ld 条持久化事件"),
                    rangeText,
                    (long)events.count];
    } else {
        infoText = [NSString stringWithFormat:CLL(@"当前页时间范围 %@ · 共 %ld 条策略事件"),
                    rangeText,
                    (long)events.count];
    }
    [self.eventCard.contentStack addArrangedSubview:[self policyEventInfoRowWithText:infoText]];

    if (events.count == 0) {
        [self.eventCard addSeparator];
        [self.eventCard.contentStack addArrangedSubview:[self historyRowWithValues:@[CLL(@"暂无数据")] header:NO]];
        return;
    }

    // 渲染封顶：最多展示时间窗内最近 kPolicyEventCardMaxRows 条，避免事件多时一次点击创建几十上百个行视图 + 约束。
    const NSUInteger kPolicyEventCardMaxRows = 8;
    NSUInteger renderCount = MIN(events.count, kPolicyEventCardMaxRows);
    [self.eventCard addSeparator];
    for (NSUInteger i = 0; i < renderCount; i++) {
        UIView *row = [self policyEventRowWithItem:events[i]];
        if (i % 2 == 1) {
            row.backgroundColor = [[UIColor secondarySystemGroupedBackgroundColor] colorWithAlphaComponent:0.5];
        }
        [self.eventCard.contentStack addArrangedSubview:row];
        if (i < renderCount - 1) {
            [self.eventCard addSeparator];
        }
    }
}

- (void)updateHistoryTable {
    [self updateHistoryTableAnimated:NO];
}

- (void)updateHistoryTableAnimated:(BOOL)animated {
    if (animated) {
        [UIView transitionWithView:self.chartView duration:0.18 options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction animations:^{
            [self updateHistoryTableInternal];
        } completion:nil];
    } else {
        [self updateHistoryTableInternal];
    }
}

- (void)updateHistoryTableInternal {
    NSInteger idx = self.segmentControl.selectedSegmentIndex;
    NSArray<NSDictionary *> *data = [self dataForSegment:idx];
    NSInteger windowSize = [self windowSizeForSegment:idx];
    NSInteger maxOffset = [self maxOffsetForSegment:idx totalCount:data.count window:windowSize];
    NSInteger offset = [self offsetForSegment:idx];
    if (offset > maxOffset) {
        [self setOffset:maxOffset forSegment:idx];
        offset = maxOffset;
    }
    NSArray<NSDictionary *> *visible = [self visibleDataForSegment:idx data:data offset:offset window:windowSize];
    CLHistoryMode mode = (idx <= 1) ? CLHistoryModeShort : CLHistoryModeLong;
    BOOL showAmp = (idx <= 1) ? self.showAmperage : NO;
    BOOL showVolt = (idx <= 1) ? self.showVoltage : NO;
    NSString *timeStyle;
    switch (idx) {
        case 0:
        case 1:
            timeStyle = @"time";
            break;
        case 2:
            timeStyle = @"day";
            break;
        default:
            timeStyle = @"month";
            break;
    }
    NSArray<NSDictionary *> *chartData = [self chartDataWithDisplayTimeFrom:visible style:timeStyle];
    [self.chartView updateWithData:chartData mode:mode showAmperage:showAmp showVoltage:showVolt];
    [self updateLegend];
    [self updatePageLabelWithTotal:data.count window:windowSize offset:offset maxOffset:maxOffset];
    [self rebuildPolicyEventCardForVisibleData:visible segment:idx];
}

- (void)prevPage {
    NSInteger idx = self.segmentControl.selectedSegmentIndex;
    NSInteger offset = [self offsetForSegment:idx];
    NSInteger maxOffset = [self maxOffsetForSegment:idx totalCount:[self dataForSegment:idx].count window:[self windowSizeForSegment:idx]];
    if (offset < maxOffset) {
        [self setOffset:offset + 1 forSegment:idx];
        [self updateHistoryTableAnimated:YES];
    }
}

- (void)nextPage {
    NSInteger idx = self.segmentControl.selectedSegmentIndex;
    NSInteger offset = [self offsetForSegment:idx];
    if (offset > 0) {
        [self setOffset:offset - 1 forSegment:idx];
        [self updateHistoryTableAnimated:YES];
    }
}

- (NSArray<NSDictionary *> *)dataForSegment:(NSInteger)idx {
    switch (idx) {
        case 0: return self.historyMin5 ?: @[];
        case 1: return self.historyHour ?: @[];
        case 2: return self.historyDay ?: @[];
        default: return self.historyMonth ?: @[];
    }
}

- (NSInteger)offsetForSegment:(NSInteger)idx {
    switch (idx) {
        case 0: return self.offsetMin5;
        case 1: return self.offsetHour;
        case 2: return self.offsetDay;
        default: return self.offsetMonth;
    }
}

- (void)setOffset:(NSInteger)offset forSegment:(NSInteger)idx {
    switch (idx) {
        case 0: self.offsetMin5 = offset; break;
        case 1: self.offsetHour = offset; break;
        case 2: self.offsetDay = offset; break;
        default: self.offsetMonth = offset; break;
    }
}

- (NSInteger)windowSizeForSegment:(NSInteger)idx {
    CGFloat width = self.chartView.bounds.size.width;
    NSInteger base = (NSInteger)floor(width / 14.0);
    if (base < 16) {
        base = 16;
    }
    if (idx >= 2) {
        return MAX(12, base - 2);
    }
    return base;
}

- (NSInteger)maxOffsetForSegment:(NSInteger)idx totalCount:(NSInteger)count window:(NSInteger)window {
    if (count <= 0 || window <= 0) {
        return 0;
    }
    NSInteger pages = (count + window - 1) / window;
    return MAX(0, pages - 1);
}

- (NSArray<NSDictionary *> *)visibleDataForSegment:(NSInteger)idx data:(NSArray<NSDictionary *> *)data offset:(NSInteger)offset window:(NSInteger)window {
    if (data.count == 0 || window <= 0) {
        return @[];
    }
    NSInteger end = data.count - offset * window;
    if (end <= 0) {
        return @[];
    }
    NSInteger start = MAX(0, end - window);
    NSRange range = NSMakeRange((NSUInteger)start, (NSUInteger)(end - start));
    return [data subarrayWithRange:range];
}

- (void)updatePageLabelWithTotal:(NSInteger)total window:(NSInteger)window offset:(NSInteger)offset maxOffset:(NSInteger)maxOffset {
    if (total <= 0 || window <= 0) {
        self.pageLabel.text = CLL(@"暂无数据");
        self.prevButton.enabled = NO;
        self.nextButton.enabled = NO;
        return;
    }
    NSInteger page = offset + 1;
    NSInteger pages = maxOffset + 1;
    NSInteger visibleCount = MIN(window, total - offset * window);
    self.pageLabel.text = [NSString stringWithFormat:CLL(@"%ld/%ld · %ld条"), (long)page, (long)pages, (long)visibleCount];
    self.prevButton.enabled = (offset < maxOffset);
    self.nextButton.enabled = (offset > 0);
}

- (void)updateLegend {
    for (UIView *view in self.legendStack.arrangedSubviews) {
        [self.legendStack removeArrangedSubview:view];
        [view removeFromSuperview];
    }
    NSInteger idx = self.segmentControl.selectedSegmentIndex;
    if (idx <= 1) {
        [self addLegendItemWithColor:[UIColor systemGreenColor] text:CLL(@"电量")];
        [self addLegendItemWithColor:[UIColor systemOrangeColor] text:CLL(@"温度")];
        if (self.showAmperage) {
            [self addLegendItemWithColor:[UIColor systemBlueColor] text:CLL(@"电流")];
        }
        if (self.showVoltage) {
            [self addLegendItemWithColor:[UIColor systemPurpleColor] text:CLL(@"电压")];
        }
    } else {
        [self addLegendItemWithColor:[UIColor systemGreenColor] text:CLL(@"容量")];
        [self addLegendItemWithColor:[UIColor systemTealColor] text:CLL(@"循环")];
    }
}

- (void)addLegendItemWithColor:(UIColor *)color text:(NSString *)text {
    UIView *dot = [[UIView alloc] init];
    dot.translatesAutoresizingMaskIntoConstraints = NO;
    dot.backgroundColor = color;
    dot.layer.cornerRadius = 4;
    [dot.widthAnchor constraintEqualToConstant:8].active = YES;
    [dot.heightAnchor constraintEqualToConstant:8].active = YES;
    
    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text;
    label.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    label.textColor = [UIColor secondaryLabelColor];
    
    UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[dot, label]];
    item.translatesAutoresizingMaskIntoConstraints = NO;
    item.axis = UILayoutConstraintAxisHorizontal;
    item.spacing = 4;
    item.alignment = UIStackViewAlignmentCenter;
    [self.legendStack addArrangedSubview:item];
}

- (int)lastIdForData:(NSArray<NSDictionary *> *)data unit:(int)unit {
    if (data.count == 0 || unit <= 0) {
        return 0;
    }
    id tsVal = data.lastObject[@"UpdateTime"];
    if (![tsVal respondsToSelector:@selector(doubleValue)]) {
        return 0;
    }
    double ts = [tsVal doubleValue];
    if (ts <= 0) {
        return 0;
    }
    return (int)floor(ts / unit);
}

- (NSArray<NSDictionary *> *)appendHistory:(NSArray<NSDictionary *> *)base withNew:(NSArray<NSDictionary *> *)incoming {
    if (incoming.count == 0) {
        return base ?: @[];
    }
    if (base.count == 0) {
        return incoming;
    }
    NSMutableArray *merged = [base mutableCopy];
    [merged addObjectsFromArray:incoming];
    return merged;
}

- (NSArray<NSDictionary *> *)chartDataWithDisplayTimeFrom:(NSArray<NSDictionary *> *)data style:(NSString *)style {
    if (data.count == 0) {
        return @[];
    }
    NSMutableArray *out = [NSMutableArray arrayWithCapacity:data.count];
    for (NSDictionary *item in data) {
        NSMutableDictionary *mut = [item mutableCopy];
        NSString *time = [self formatHistoryTime:item[@"UpdateTime"] style:style];
        if (time.length > 0) {
            mut[@"DisplayTime"] = time;
        }
        [out addObject:mut];
    }
    return out;
}

- (UIView *)historyCardHeaderWithTitle:(NSString *)title count:(NSUInteger)count {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];
    
    UILabel *countLabel = [[UILabel alloc] init];
    countLabel.translatesAutoresizingMaskIntoConstraints = NO;
    countLabel.text = [NSString stringWithFormat:CLL(@"最近 %lu 条"), (unsigned long)count];
    countLabel.font = [UIFont systemFontOfSize:12];
    countLabel.textColor = [UIColor secondaryLabelColor];
    [row addSubview:countLabel];
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:36],
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [countLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [countLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];
    return row;
}

- (UIView *)historyRowWithValues:(NSArray<NSString *> *)values header:(BOOL)header {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.layoutMargins = UIEdgeInsetsMake(6, 12, 6, 12);
    if (header) {
        row.backgroundColor = [UIColor tertiarySystemFillColor];
    }
    
    UIStackView *stack = [[UIStackView alloc] init];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisHorizontal;
    stack.spacing = 6;
    stack.alignment = UIStackViewAlignmentCenter;
    stack.distribution = UIStackViewDistributionFillEqually;
    [row addSubview:stack];
    
    for (NSString *text in values) {
        UILabel *label = [[UILabel alloc] init];
        label.text = text;
        label.font = header ? [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold]
                            : [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightRegular];
        label.textColor = header ? [UIColor secondaryLabelColor] : [UIColor labelColor];
        label.textAlignment = NSTextAlignmentCenter;
        label.numberOfLines = 1;
        [stack addArrangedSubview:label];
    }
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:28],
        [stack.leadingAnchor constraintEqualToAnchor:row.layoutMarginsGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:row.layoutMarginsGuide.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:row.layoutMarginsGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:row.layoutMarginsGuide.bottomAnchor]
    ]];
    return row;
}

- (NSString *)formatHistoryTime:(id)val style:(NSString *)style {
    if (![val respondsToSelector:@selector(doubleValue)]) {
        return @"--";
    }
    NSTimeInterval ts = [val doubleValue];
    NSDate *date = [NSDate dateWithTimeIntervalSince1970:ts];
    static NSDateFormatter *fmtShort;
    static NSDateFormatter *fmtLong;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        fmtShort = [[NSDateFormatter alloc] init];
        fmtShort.dateFormat = @"HH:mm";
        fmtLong = [[NSDateFormatter alloc] init];
        fmtLong.dateFormat = @"MM-dd";
    });
    if ([style isEqualToString:@"day"] || [style isEqualToString:@"long"]) {
        return [fmtLong stringFromDate:date] ?: @"--";
    }
    if ([style isEqualToString:@"month"]) {
        static NSDateFormatter *fmtMonth;
        static dispatch_once_t onceTokenMonth;
        dispatch_once(&onceTokenMonth, ^{
            fmtMonth = [[NSDateFormatter alloc] init];
            fmtMonth.dateFormat = @"MM";
        });
        return [fmtMonth stringFromDate:date] ?: @"--";
    }
    return [fmtShort stringFromDate:date] ?: @"--";
}

@end

typedef NS_ENUM(NSInteger, CLUpdateCheckState) {
    CLUpdateCheckStateUnknown = 0,
    CLUpdateCheckStateChecking,
    CLUpdateCheckStateUpToDate,
    CLUpdateCheckStateUpdateAvailable,
    CLUpdateCheckStateFailed,
};

typedef void (^CLUpdateReleaseFetchCompletion)(NSString *latestVersion,
                                               NSString *releaseURLString,
                                               NSString *releaseNotes,
                                               NSString *errorMessage);

static NSString * const CLUpdateCheckStatusDidChangeNotification = @"CLUpdateCheckStatusDidChangeNotification";
static NSString * const CLUpdateCheckLastDateKey = @"CLUpdateCheckLastDate";
static NSString * const CLUpdateCheckLatestVersionKey = @"CLUpdateCheckLatestVersion";
static NSString * const CLUpdateCheckLatestURLKey = @"CLUpdateCheckLatestURL";
static NSString * const CLUpdateCheckLatestNotesKey = @"CLUpdateCheckLatestNotes";
static NSString * const CLUpdateCheckLastErrorKey = @"CLUpdateCheckLastError";
static NSString * const CLUpdateCheckStateKey = @"CLUpdateCheckState";
static NSString * const CLUpdateCheckLastAlertedVersionKey = @"CLUpdateCheckLastAlertedVersion";
static NSString * const CLUpdateCheckAPIURLString = @"https://api.github.com/repos/tunecc/ChargeLimiter/releases/latest";
static NSString * const CLUpdateCheckFallbackReleaseURLString = @"https://github.com/tunecc/ChargeLimiter/releases/latest";
static NSTimeInterval const CLUpdateCheckAutoInterval = 24 * 60 * 60;
static NSTimeInterval const CLUpdateCheckFailureRetryInterval = 15 * 60;

static NSString *CLCurrentAppVersion(void) {
    NSString *version = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if (![version isKindOfClass:[NSString class]]) {
        return @"";
    }
    return version;
}

static NSString *CLNormalizeVersionString(NSString *version) {
    if (![version isKindOfClass:[NSString class]]) {
        return @"";
    }
    NSString *trimmed = [version stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    while ([trimmed hasPrefix:@"v"] || [trimmed hasPrefix:@"V"]) {
        trimmed = [trimmed substringFromIndex:1];
    }
    return trimmed;
}

static NSComparisonResult CLCompareVersionStrings(NSString *lhs, NSString *rhs) {
    NSString *normalizedLHS = CLNormalizeVersionString(lhs);
    NSString *normalizedRHS = CLNormalizeVersionString(rhs);
    return [normalizedLHS compare:normalizedRHS options:NSNumericSearch];
}

static NSString *CLCompactReleaseNotes(NSString *notes) {
    if (![notes isKindOfClass:[NSString class]]) {
        return @"";
    }
    NSArray<NSString *> *lines = [notes componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    NSUInteger totalLength = 0;
    for (NSString *line in lines) {
        NSString *trimmed = [line stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length == 0) {
            continue;
        }
        [kept addObject:trimmed];
        totalLength += trimmed.length;
        if (kept.count >= 6 || totalLength >= 260) {
            break;
        }
    }
    NSString *summary = [kept componentsJoinedByString:@"\n"];
    if (summary.length > 320) {
        summary = [[summary substringToIndex:320] stringByAppendingString:@"…"];
    }
    return summary;
}

static NSString *CLGitHubReleaseVersionFromURL(NSURL *url) {
    if (![url isKindOfClass:[NSURL class]]) {
        return @"";
    }
    NSString *host = [url.host.lowercaseString stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if (host.length == 0 || [host rangeOfString:@"github.com"].location == NSNotFound) {
        return @"";
    }

    NSArray<NSString *> *pathComponents = url.pathComponents ?: @[];
    NSUInteger tagIndex = [pathComponents indexOfObject:@"tag"];
    if (tagIndex == NSNotFound || tagIndex + 1 >= pathComponents.count) {
        return @"";
    }

    return CLNormalizeVersionString(pathComponents[tagIndex + 1]);
}

static NSString *CLCombineUpdateCheckErrorMessages(NSString *primary, NSString *secondary) {
    NSString *trimmedPrimary = [primary isKindOfClass:[NSString class]]
        ? [primary stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";
    NSString *trimmedSecondary = [secondary isKindOfClass:[NSString class]]
        ? [secondary stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]]
        : @"";

    if (trimmedPrimary.length == 0) {
        return trimmedSecondary;
    }
    if (trimmedSecondary.length == 0 || [trimmedPrimary isEqualToString:trimmedSecondary]) {
        return trimmedPrimary;
    }
    return [NSString stringWithFormat:@"%@\n%@", trimmedPrimary, trimmedSecondary];
}

static UIWindow *CLActiveKeyWindow(void) {
    UIApplication *application = UIApplication.sharedApplication;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in application.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) {
                continue;
            }
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            if (windowScene.activationState != UISceneActivationStateForegroundActive &&
                windowScene.activationState != UISceneActivationStateForegroundInactive) {
                continue;
            }
            for (UIWindow *window in windowScene.windows) {
                if (window.isKeyWindow) {
                    return window;
                }
            }
        }
    }
    return application.keyWindow;
}

static UIViewController *CLVisibleViewControllerFromRoot(UIViewController *rootViewController) {
    UIViewController *current = rootViewController;
    while (current) {
        if ([current isKindOfClass:[UINavigationController class]]) {
            UINavigationController *nav = (UINavigationController *)current;
            current = nav.visibleViewController ?: nav.topViewController ?: current;
            continue;
        }
        if ([current isKindOfClass:[UITabBarController class]]) {
            UITabBarController *tab = (UITabBarController *)current;
            current = tab.selectedViewController ?: current;
            continue;
        }
        if (current.presentedViewController && ![current.presentedViewController isKindOfClass:[UIAlertController class]]) {
            current = current.presentedViewController;
            continue;
        }
        break;
    }
    return current;
}

static UIViewController *CLTopVisibleViewController(void) {
    UIWindow *window = CLActiveKeyWindow();
    if (!window) {
        return nil;
    }
    return CLVisibleViewControllerFromRoot(window.rootViewController);
}

@interface CLUpdateCheckManager : NSObject
@property (nonatomic, assign, readonly) CLUpdateCheckState state;
+ (instancetype)sharedManager;
- (NSString *)statusText;
- (void)performAutomaticCheck;
- (void)performManualCheckFromPresenter:(UIViewController *)presenter;
- (void)presentPendingAlertIfNeeded;
@end

@interface CLUpdateCheckManager ()
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, assign, readwrite) CLUpdateCheckState state;
@property (nonatomic, strong) NSDate *lastCheckDate;
@property (nonatomic, copy) NSString *latestVersion;
@property (nonatomic, copy) NSString *latestReleaseURLString;
@property (nonatomic, copy) NSString *latestReleaseNotes;
@property (nonatomic, copy) NSString *lastErrorMessage;
@property (nonatomic, copy) NSString *lastAlertedVersion;
@property (nonatomic, assign) BOOL checking;
- (NSTimeInterval)automaticCheckInterval;
- (void)fetchLatestReleaseFromAPIWithCompletion:(CLUpdateReleaseFetchCompletion)completion;
- (void)fetchLatestReleaseFromFallbackPageWithCompletion:(CLUpdateReleaseFetchCompletion)completion;
- (void)finishCheckWithLatestVersion:(NSString *)latestVersion
                    releaseURLString:(NSString *)releaseURLString
                        releaseNotes:(NSString *)releaseNotes
                        errorMessage:(NSString *)errorMessage
                       previousState:(CLUpdateCheckState)previousState
               previousLatestVersion:(NSString *)previousLatestVersion
                           presenter:(UIViewController *)presenter
                       userInitiated:(BOOL)userInitiated;
@end

@implementation CLUpdateCheckManager

+ (instancetype)sharedManager {
    static CLUpdateCheckManager *manager = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        manager = [[CLUpdateCheckManager alloc] init];
    });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
        config.timeoutIntervalForRequest = 10.0;
        config.timeoutIntervalForResource = 15.0;
        _session = [NSURLSession sessionWithConfiguration:config];
        [self loadPersistedState];
        [self normalizePersistedStateIfNeeded];
    }
    return self;
}

- (void)loadPersistedState {
    NSUserDefaults *defaults = getAppUserDefaults();
    id savedDate = [defaults objectForKey:CLUpdateCheckLastDateKey];
    if ([savedDate isKindOfClass:[NSDate class]]) {
        self.lastCheckDate = savedDate;
    }
    self.latestVersion = CLNormalizeVersionString([defaults stringForKey:CLUpdateCheckLatestVersionKey]);
    self.latestReleaseURLString = [defaults stringForKey:CLUpdateCheckLatestURLKey] ?: CLUpdateCheckFallbackReleaseURLString;
    self.latestReleaseNotes = [defaults stringForKey:CLUpdateCheckLatestNotesKey] ?: @"";
    self.lastErrorMessage = [defaults stringForKey:CLUpdateCheckLastErrorKey] ?: @"";
    self.lastAlertedVersion = CLNormalizeVersionString([defaults stringForKey:CLUpdateCheckLastAlertedVersionKey]);
    NSInteger savedState = [defaults integerForKey:CLUpdateCheckStateKey];
    if (savedState < CLUpdateCheckStateUnknown || savedState > CLUpdateCheckStateFailed) {
        savedState = CLUpdateCheckStateUnknown;
    }
    self.state = (CLUpdateCheckState)savedState;
}

- (void)normalizePersistedStateIfNeeded {
    NSString *currentVersion = CLNormalizeVersionString(CLCurrentAppVersion());
    if (self.state == CLUpdateCheckStateChecking) {
        self.state = CLUpdateCheckStateUnknown;
    }
    if (self.latestVersion.length == 0 && self.state == CLUpdateCheckStateUpdateAvailable) {
        self.state = CLUpdateCheckStateUnknown;
    }
    if (self.latestVersion.length > 0 &&
        CLCompareVersionStrings(self.latestVersion, currentVersion) != NSOrderedDescending &&
        self.state == CLUpdateCheckStateUpdateAvailable) {
        self.state = CLUpdateCheckStateUpToDate;
    }
    [self persistState];
}

- (void)persistState {
    NSUserDefaults *defaults = getAppUserDefaults();
    if (self.lastCheckDate) {
        [defaults setObject:self.lastCheckDate forKey:CLUpdateCheckLastDateKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLastDateKey];
    }
    if (self.latestVersion.length > 0) {
        [defaults setObject:self.latestVersion forKey:CLUpdateCheckLatestVersionKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLatestVersionKey];
    }
    if (self.latestReleaseURLString.length > 0) {
        [defaults setObject:self.latestReleaseURLString forKey:CLUpdateCheckLatestURLKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLatestURLKey];
    }
    if (self.latestReleaseNotes.length > 0) {
        [defaults setObject:self.latestReleaseNotes forKey:CLUpdateCheckLatestNotesKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLatestNotesKey];
    }
    if (self.lastErrorMessage.length > 0) {
        [defaults setObject:self.lastErrorMessage forKey:CLUpdateCheckLastErrorKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLastErrorKey];
    }
    if (self.lastAlertedVersion.length > 0) {
        [defaults setObject:self.lastAlertedVersion forKey:CLUpdateCheckLastAlertedVersionKey];
    } else {
        [defaults removeObjectForKey:CLUpdateCheckLastAlertedVersionKey];
    }
    [defaults setInteger:self.state forKey:CLUpdateCheckStateKey];
    [defaults synchronize];
}

- (void)postStatusDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [[NSNotificationCenter defaultCenter] postNotificationName:CLUpdateCheckStatusDidChangeNotification object:self];
    });
}

- (BOOL)shouldPerformAutomaticCheck {
    if (!self.lastCheckDate) {
        return YES;
    }
    return [[NSDate date] timeIntervalSinceDate:self.lastCheckDate] >= [self automaticCheckInterval];
}

- (NSTimeInterval)automaticCheckInterval {
    return self.state == CLUpdateCheckStateFailed ? CLUpdateCheckFailureRetryInterval : CLUpdateCheckAutoInterval;
}

- (NSString *)statusText {
    switch (self.state) {
        case CLUpdateCheckStateChecking:
            return CLL(@"检查中...");
        case CLUpdateCheckStateUpdateAvailable:
            return self.latestVersion.length > 0
                ? [NSString stringWithFormat:CLL(@"发现新版本 %@"), self.latestVersion]
                : CLL(@"发现新版本");
        case CLUpdateCheckStateUpToDate:
            return CLL(@"已是最新版本");
        case CLUpdateCheckStateFailed:
            return CLL(@"更新检查失败");
        default:
            return CLL(@"未检查更新");
    }
}

- (void)fetchLatestReleaseFromAPIWithCompletion:(CLUpdateReleaseFetchCompletion)completion {
    NSURL *url = [NSURL URLWithString:CLUpdateCheckAPIURLString];
    if (!url) {
        if (completion) {
            completion(@"", CLUpdateCheckFallbackReleaseURLString, @"", CLL(@"无法获取最新版本信息。"));
        }
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 10.0;
    [request setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    [request setValue:@"2022-11-28" forHTTPHeaderField:@"X-GitHub-Api-Version"];
    [request setValue:@"ChargeLimiter/1.0" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
                                                 completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSString *latestVersion = @"";
        NSString *releaseURLString = CLUpdateCheckFallbackReleaseURLString;
        NSString *releaseNotes = @"";
        NSString *errorMessage = @"";

        if (!error && httpResponse && (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300)) {
            errorMessage = [NSString stringWithFormat:@"HTTP %ld", (long)httpResponse.statusCode];
        }

        if (!error && errorMessage.length == 0) {
            NSError *jsonError = nil;
            id jsonObject = [NSJSONSerialization JSONObjectWithData:data ?: [NSData data] options:0 error:&jsonError];
            if (![jsonObject isKindOfClass:[NSDictionary class]]) {
                errorMessage = jsonError.localizedDescription ?: CLL(@"无法获取最新版本信息。");
            } else {
                NSDictionary *release = (NSDictionary *)jsonObject;
                latestVersion = CLNormalizeVersionString(release[@"tag_name"] ?: release[@"name"]);
                releaseURLString = [release[@"html_url"] isKindOfClass:[NSString class]] ? release[@"html_url"] : CLUpdateCheckFallbackReleaseURLString;
                releaseNotes = CLCompactReleaseNotes(release[@"body"]);
                if (latestVersion.length == 0) {
                    errorMessage = CLL(@"无法获取最新版本信息。");
                }
            }
        }

        if (error && errorMessage.length == 0) {
            errorMessage = error.localizedDescription ?: CLL(@"更新检查失败");
        }

        if (completion) {
            completion(latestVersion, releaseURLString, releaseNotes, errorMessage);
        }
    }];
    [task resume];
}

- (void)fetchLatestReleaseFromFallbackPageWithCompletion:(CLUpdateReleaseFetchCompletion)completion {
    NSURL *url = [NSURL URLWithString:CLUpdateCheckFallbackReleaseURLString];
    if (!url) {
        if (completion) {
            completion(@"", CLUpdateCheckFallbackReleaseURLString, @"", CLL(@"无法从 GitHub Releases 页面解析最新版本信息。"));
        }
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"GET";
    request.timeoutInterval = 10.0;
    [request setValue:@"text/html,application/xhtml+xml" forHTTPHeaderField:@"Accept"];
    [request setValue:@"ChargeLimiter/1.0" forHTTPHeaderField:@"User-Agent"];

    NSURLSessionDataTask *task = [self.session dataTaskWithRequest:request
                                                 completionHandler:^(NSData * _Nullable data, NSURLResponse * _Nullable response, NSError * _Nullable error) {
        NSHTTPURLResponse *httpResponse = [response isKindOfClass:[NSHTTPURLResponse class]] ? (NSHTTPURLResponse *)response : nil;
        NSString *latestVersion = @"";
        NSString *releaseURLString = CLUpdateCheckFallbackReleaseURLString;
        NSString *errorMessage = @"";

        if (!error && httpResponse && (httpResponse.statusCode < 200 || httpResponse.statusCode >= 300)) {
            errorMessage = [NSString stringWithFormat:@"HTTP %ld", (long)httpResponse.statusCode];
        }

        if (!error && errorMessage.length == 0) {
            NSURL *finalURL = response.URL ?: url;
            releaseURLString = finalURL.absoluteString.length > 0 ? finalURL.absoluteString : CLUpdateCheckFallbackReleaseURLString;
            latestVersion = CLGitHubReleaseVersionFromURL(finalURL);
            if (latestVersion.length == 0) {
                errorMessage = CLL(@"无法从 GitHub Releases 页面解析最新版本信息。");
            }
        }

        if (error && errorMessage.length == 0) {
            errorMessage = error.localizedDescription ?: CLL(@"更新检查失败");
        }

        if (completion) {
            completion(latestVersion, releaseURLString, @"", errorMessage);
        }
    }];
    [task resume];
}

- (void)finishCheckWithLatestVersion:(NSString *)latestVersion
                    releaseURLString:(NSString *)releaseURLString
                        releaseNotes:(NSString *)releaseNotes
                        errorMessage:(NSString *)errorMessage
                       previousState:(CLUpdateCheckState)previousState
               previousLatestVersion:(NSString *)previousLatestVersion
                           presenter:(UIViewController *)presenter
                       userInitiated:(BOOL)userInitiated {
    dispatch_async(dispatch_get_main_queue(), ^{
        self.checking = NO;
        self.lastCheckDate = [NSDate date];

        if (errorMessage.length > 0) {
            BOOL keepKnownUpdate = previousLatestVersion.length > 0 &&
                CLCompareVersionStrings(previousLatestVersion, CLCurrentAppVersion()) == NSOrderedDescending &&
                (previousState == CLUpdateCheckStateUpdateAvailable || previousState == CLUpdateCheckStateFailed || previousState == CLUpdateCheckStateChecking);
            self.state = keepKnownUpdate ? CLUpdateCheckStateUpdateAvailable : CLUpdateCheckStateFailed;
            self.lastErrorMessage = errorMessage;
            [self persistState];
            [self postStatusDidChange];
            if (userInitiated) {
                [self presentFailureAlertFromPresenter:(presenter ?: CLTopVisibleViewController())];
            }
            return;
        }

        self.latestVersion = CLNormalizeVersionString(latestVersion);
        self.latestReleaseURLString = releaseURLString.length > 0 ? releaseURLString : CLUpdateCheckFallbackReleaseURLString;
        self.latestReleaseNotes = releaseNotes ?: @"";
        self.lastErrorMessage = @"";

        if (CLCompareVersionStrings(self.latestVersion, CLCurrentAppVersion()) == NSOrderedDescending) {
            self.state = CLUpdateCheckStateUpdateAvailable;
        } else {
            self.state = CLUpdateCheckStateUpToDate;
        }
        [self persistState];
        [self postStatusDidChange];

        if (self.state == CLUpdateCheckStateUpdateAvailable) {
            UIViewController *alertPresenter = presenter ?: CLTopVisibleViewController();
            if (userInitiated) {
                [self presentUpdateAlertFromPresenter:alertPresenter];
            } else {
                [self presentPendingAlertIfNeeded];
            }
        } else if (userInitiated) {
            [self presentUpToDateAlertFromPresenter:(presenter ?: CLTopVisibleViewController())];
        }
    });
}

- (void)performAutomaticCheck {
    if (self.checking) {
        return;
    }
    if (![self shouldPerformAutomaticCheck]) {
        [self presentPendingAlertIfNeeded];
        [self postStatusDidChange];
        return;
    }
    [self startCheckForced:NO presenter:nil userInitiated:NO];
}

- (void)performManualCheckFromPresenter:(UIViewController *)presenter {
    if (self.checking) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"检查更新")
                                                                       message:CLL(@"正在检查更新，请稍候。")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [presenter presentViewController:alert animated:YES completion:nil];
        return;
    }
    [self startCheckForced:YES presenter:presenter userInitiated:YES];
}

- (void)startCheckForced:(BOOL)forced presenter:(UIViewController *)presenter userInitiated:(BOOL)userInitiated {
    if (!forced && ![self shouldPerformAutomaticCheck]) {
        [self presentPendingAlertIfNeeded];
        return;
    }
    CLUpdateCheckState previousState = self.state;
    NSString *previousLatestVersion = self.latestVersion ?: @"";
    self.checking = YES;
    self.state = CLUpdateCheckStateChecking;
    self.lastErrorMessage = @"";
    [self persistState];
    [self postStatusDidChange];

    __weak typeof(self) weakSelf = self;
    [self fetchLatestReleaseFromAPIWithCompletion:^(NSString *latestVersion, NSString *releaseURLString, NSString *releaseNotes, NSString *errorMessage) {
        CLUpdateCheckManager *strongSelf = weakSelf;
        if (!strongSelf) {
            return;
        }

        if (errorMessage.length == 0) {
            [strongSelf finishCheckWithLatestVersion:latestVersion
                                    releaseURLString:releaseURLString
                                        releaseNotes:releaseNotes
                                        errorMessage:@""
                                       previousState:previousState
                               previousLatestVersion:previousLatestVersion
                                           presenter:presenter
                                       userInitiated:userInitiated];
            return;
        }

        [strongSelf fetchLatestReleaseFromFallbackPageWithCompletion:^(NSString *fallbackVersion, NSString *fallbackReleaseURLString, NSString *fallbackReleaseNotes, NSString *fallbackErrorMessage) {
            NSString *finalErrorMessage = @"";
            NSString *finalLatestVersion = fallbackVersion;
            NSString *finalReleaseURLString = fallbackReleaseURLString;
            NSString *finalReleaseNotes = fallbackReleaseNotes;

            if (fallbackVersion.length == 0) {
                finalErrorMessage = CLCombineUpdateCheckErrorMessages(errorMessage, fallbackErrorMessage);
                finalReleaseURLString = CLUpdateCheckFallbackReleaseURLString;
                finalReleaseNotes = @"";
            }

            [strongSelf finishCheckWithLatestVersion:finalLatestVersion
                                    releaseURLString:finalReleaseURLString
                                        releaseNotes:finalReleaseNotes
                                        errorMessage:finalErrorMessage
                                       previousState:previousState
                               previousLatestVersion:previousLatestVersion
                                           presenter:presenter
                                       userInitiated:userInitiated];
        }];
    }];
}

- (BOOL)shouldPresentAutoAlert {
    if (self.state != CLUpdateCheckStateUpdateAvailable || self.latestVersion.length == 0) {
        return NO;
    }
    NSString *alertedVersion = CLNormalizeVersionString(self.lastAlertedVersion);
    return alertedVersion.length == 0 || ![alertedVersion isEqualToString:self.latestVersion];
}

- (void)presentPendingAlertIfNeeded {
    if (self.checking || ![self shouldPresentAutoAlert]) {
        return;
    }
    UIViewController *presenter = CLTopVisibleViewController();
    if (!presenter) {
        return;
    }
    if ([presenter isKindOfClass:[UIAlertController class]] ||
        [presenter.presentedViewController isKindOfClass:[UIAlertController class]]) {
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [weakSelf presentPendingAlertIfNeeded];
        });
        return;
    }
    [self presentUpdateAlertFromPresenter:presenter];
}

- (void)presentUpToDateAlertFromPresenter:(UIViewController *)presenter {
    if (!presenter) {
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"检查更新")
                                                                   message:[NSString stringWithFormat:CLL(@"当前已是最新版本 %@"), CLCurrentAppVersion()]
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)presentFailureAlertFromPresenter:(UIViewController *)presenter {
    if (!presenter) {
        return;
    }
    NSString *message = self.lastErrorMessage.length > 0 ? self.lastErrorMessage : CLL(@"更新检查失败");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"更新检查失败")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

- (void)presentUpdateAlertFromPresenter:(UIViewController *)presenter {
    if (!presenter || self.latestVersion.length == 0) {
        return;
    }
    self.lastAlertedVersion = self.latestVersion;
    [self persistState];

    NSMutableString *message = [NSMutableString stringWithFormat:CLL(@"当前版本：%@\n最新版本：%@"),
                                CLCurrentAppVersion(),
                                self.latestVersion];
    if (self.latestReleaseNotes.length > 0) {
        [message appendFormat:@"\n\n%@", [NSString stringWithFormat:CLL(@"更新说明：\n%@"), self.latestReleaseNotes]];
    }
    [message appendFormat:@"\n\n%@", CLL(@"是否前往 GitHub Releases 查看更新？")];

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:CLL(@"发现新版本 %@"), self.latestVersion]
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"稍后") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"查看更新")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSURL *url = [NSURL URLWithString:weakSelf.latestReleaseURLString.length > 0 ? weakSelf.latestReleaseURLString : CLUpdateCheckFallbackReleaseURLString];
        if (!url) {
            return;
        }
        if (@available(iOS 10.0, *)) {
            [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            [UIApplication.sharedApplication openURL:url];
#pragma clang diagnostic pop
        }
    }]];
    [presenter presentViewController:alert animated:YES completion:nil];
}

@end

@implementation CLBatteryStatusView

// 电池尺寸常量
#define BATTERY_BODY_WIDTH 110.0
#define BATTERY_BODY_HEIGHT 46.0
#define BATTERY_BODY_PADDING 4.0
#define BATTERY_FILL_PADDING 3.0
#define BATTERY_USABLE_WIDTH (BATTERY_BODY_WIDTH - 2*BATTERY_BODY_PADDING - 2*BATTERY_FILL_PADDING)
#define BATTERY_USABLE_HEIGHT (BATTERY_BODY_HEIGHT - 2*BATTERY_BODY_PADDING - 2*BATTERY_FILL_PADDING)

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        _chargeBelow = 20;
        _chargeAbove = 80;
        _percentage = 75;
        _showLowMarker = YES;
        _visualState = CLBatteryVisualStateIdleNormal;
        [self setupView];
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(accessibilitySettingsDidChange)
                                                     name:UIAccessibilityReduceMotionStatusDidChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setupView {
    // ===== 精致的3D电池图标 =====
    
    // 电池主体外壳 - 带阴影和高级圆角
    self.batteryBody = [[UIView alloc] init];
    self.batteryBody.translatesAutoresizingMaskIntoConstraints = NO;
    self.batteryBody.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traitCollection) {
        if (traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithWhite:0.25 alpha:1.0];
        }
        return [UIColor colorWithWhite:0.85 alpha:1.0];
    }];
    self.batteryBody.layer.cornerRadius = 10;
    self.batteryBody.layer.cornerCurve = kCACornerCurveContinuous;
    // 添加精致阴影
    self.batteryBody.layer.shadowColor = [UIColor blackColor].CGColor;
    self.batteryBody.layer.shadowOffset = CGSizeMake(0, 2);
    self.batteryBody.layer.shadowRadius = 4;
    self.batteryBody.layer.shadowOpacity = 0.15;
    [self addSubview:self.batteryBody];
    
    // 电池内部区域
    self.batteryInner = [[UIView alloc] init];
    self.batteryInner.translatesAutoresizingMaskIntoConstraints = NO;
    self.batteryInner.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traitCollection) {
        if (traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithWhite:0.12 alpha:1.0];
        }
        return [UIColor colorWithWhite:0.95 alpha:1.0];
    }];
    self.batteryInner.layer.cornerRadius = 7;
    self.batteryInner.layer.cornerCurve = kCACornerCurveContinuous;
    self.batteryInner.clipsToBounds = YES;
    [self.batteryBody addSubview:self.batteryInner];
    
    // 电池头 - 更精致的圆角
    self.batteryTip = [[UIView alloc] init];
    self.batteryTip.translatesAutoresizingMaskIntoConstraints = NO;
    self.batteryTip.backgroundColor = [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traitCollection) {
        if (traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
            return [UIColor colorWithWhite:0.35 alpha:1.0];
        }
        return [UIColor colorWithWhite:0.75 alpha:1.0];
    }];
    self.batteryTip.layer.cornerRadius = 2.5;
    self.batteryTip.layer.maskedCorners = kCALayerMaxXMinYCorner | kCALayerMaxXMaxYCorner;
    [self addSubview:self.batteryTip];
    
    // 填充视图 - 带渐变
    self.fillView = [[UIView alloc] init];
    self.fillView.translatesAutoresizingMaskIntoConstraints = NO;
    self.fillView.layer.cornerRadius = 5;
    self.fillView.layer.cornerCurve = kCACornerCurveContinuous;
    self.fillView.clipsToBounds = YES;
    [self.batteryInner addSubview:self.fillView];
    
    // 渐变层
    self.fillGradient = [CAGradientLayer layer];
    self.fillGradient.colors = @[(id)[UIColor systemGreenColor].CGColor, (id)[[UIColor systemGreenColor] colorWithAlphaComponent:0.7].CGColor];
    self.fillGradient.startPoint = CGPointMake(0, 0);
    self.fillGradient.endPoint = CGPointMake(0, 1);
    [self.fillView.layer addSublayer:self.fillGradient];

    self.flowOverlayLayer = [CAGradientLayer layer];
    self.flowOverlayLayer.colors = @[
        (id)[UIColor clearColor].CGColor,
        (id)[[UIColor whiteColor] colorWithAlphaComponent:0.7].CGColor,
        (id)[UIColor clearColor].CGColor
    ];
    self.flowOverlayLayer.startPoint = CGPointMake(0, 0.5);
    self.flowOverlayLayer.endPoint = CGPointMake(1, 0.5);
    self.flowOverlayLayer.locations = @[@(-1.0), @(-0.45), @(0.1)];
    self.flowOverlayLayer.opacity = 0.0;
    [self.fillView.layer addSublayer:self.flowOverlayLayer];

    self.temperatureGlowLayer = [CAGradientLayer layer];
    self.temperatureGlowLayer.colors = @[
        (id)[[UIColor systemOrangeColor] colorWithAlphaComponent:0.6].CGColor,
        (id)[[UIColor systemRedColor] colorWithAlphaComponent:0.16].CGColor,
        (id)[UIColor clearColor].CGColor
    ];
    self.temperatureGlowLayer.startPoint = CGPointMake(0.5, 0);
    self.temperatureGlowLayer.endPoint = CGPointMake(0.5, 1);
    self.temperatureGlowLayer.opacity = 0.0;
    [self.fillView.layer addSublayer:self.temperatureGlowLayer];
    
    // 光泽效果
    self.glossView = [[UIView alloc] init];
    self.glossView.translatesAutoresizingMaskIntoConstraints = NO;
    self.glossView.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.3];
    self.glossView.layer.cornerRadius = 3;
    [self.fillView addSubview:self.glossView];
    
    // 下限标记线 - 更精致
    self.lowMarker = [[UIView alloc] init];
    self.lowMarker.backgroundColor = [UIColor systemBlueColor];
    self.lowMarker.layer.cornerRadius = 1.5;
    self.lowMarker.layer.shadowColor = [UIColor systemBlueColor].CGColor;
    self.lowMarker.layer.shadowOffset = CGSizeZero;
    self.lowMarker.layer.shadowRadius = 2;
    self.lowMarker.layer.shadowOpacity = 0.5;
    [self.batteryInner addSubview:self.lowMarker];
    
    // 上限标记线 - 更精致
    self.highMarker = [[UIView alloc] init];
    self.highMarker.backgroundColor = [UIColor systemGreenColor];
    self.highMarker.layer.cornerRadius = 1.5;
    self.highMarker.layer.shadowColor = [UIColor systemGreenColor].CGColor;
    self.highMarker.layer.shadowOffset = CGSizeZero;
    self.highMarker.layer.shadowRadius = 2;
    self.highMarker.layer.shadowOpacity = 0.5;
    [self.batteryInner addSubview:self.highMarker];
    
    // 百分比标签
    self.percentLabel = [[UILabel alloc] init];
    self.percentLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.percentLabel.font = [UIFont monospacedDigitSystemFontOfSize:42 weight:UIFontWeightBold];
    self.percentLabel.textColor = [UIColor labelColor];
    self.percentLabel.text = @"75%";
    [self addSubview:self.percentLabel];
    
    // 充电图标
    self.chargingIcon = [[UIImageView alloc] init];
    self.chargingIcon.translatesAutoresizingMaskIntoConstraints = NO;
    self.chargingIcon.contentMode = UIViewContentModeScaleAspectFit;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:20 weight:UIImageSymbolWeightSemibold];
    self.chargingIcon.image = CLSymbolImage(@"bolt.fill", config);
    self.chargingIcon.tintColor = [UIColor systemGreenColor];
    self.chargingIcon.hidden = YES;
    [self addSubview:self.chargingIcon];
    
    // 状态标签
    self.statusLabel = [[UILabel alloc] init];
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.font = [UIFont systemFontOfSize:15];
    self.statusLabel.textColor = [UIColor secondaryLabelColor];
    self.statusLabel.text = CLL(@"使用电池");
    [self addSubview:self.statusLabel];
    
    [NSLayoutConstraint activateConstraints:@[
        // 百分比在左边
        [self.percentLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [self.percentLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor constant:-10],
        
        // 充电图标
        [self.chargingIcon.leadingAnchor constraintEqualToAnchor:self.percentLabel.trailingAnchor constant:4],
        [self.chargingIcon.centerYAnchor constraintEqualToAnchor:self.percentLabel.centerYAnchor],
        
        // 状态标签
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:self.percentLabel.leadingAnchor],
        [self.statusLabel.topAnchor constraintEqualToAnchor:self.percentLabel.bottomAnchor constant:2],
        
        // 电池主体
        [self.batteryBody.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-10],
        [self.batteryBody.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.batteryBody.widthAnchor constraintEqualToConstant:110],
        [self.batteryBody.heightAnchor constraintEqualToConstant:46],
        
        // 电池内部
        [self.batteryInner.leadingAnchor constraintEqualToAnchor:self.batteryBody.leadingAnchor constant:4],
        [self.batteryInner.trailingAnchor constraintEqualToAnchor:self.batteryBody.trailingAnchor constant:-4],
        [self.batteryInner.topAnchor constraintEqualToAnchor:self.batteryBody.topAnchor constant:4],
        [self.batteryInner.bottomAnchor constraintEqualToAnchor:self.batteryBody.bottomAnchor constant:-4],
        
        // 电池头
        [self.batteryTip.leadingAnchor constraintEqualToAnchor:self.batteryBody.trailingAnchor constant:-1],
        [self.batteryTip.centerYAnchor constraintEqualToAnchor:self.batteryBody.centerYAnchor],
        [self.batteryTip.widthAnchor constraintEqualToConstant:5],
        [self.batteryTip.heightAnchor constraintEqualToConstant:18],
        
        // 填充
        [self.fillView.leadingAnchor constraintEqualToAnchor:self.batteryInner.leadingAnchor constant:3],
        [self.fillView.topAnchor constraintEqualToAnchor:self.batteryInner.topAnchor constant:3],
        [self.fillView.bottomAnchor constraintEqualToAnchor:self.batteryInner.bottomAnchor constant:-3],
        
        // 光泽
        [self.glossView.leadingAnchor constraintEqualToAnchor:self.fillView.leadingAnchor constant:2],
        [self.glossView.trailingAnchor constraintEqualToAnchor:self.fillView.trailingAnchor constant:-2],
        [self.glossView.topAnchor constraintEqualToAnchor:self.fillView.topAnchor constant:2],
        [self.glossView.heightAnchor constraintEqualToConstant:8],
    ]];

    self.fillWidthConstraint = [self.fillView.widthAnchor constraintEqualToConstant:MAX(BATTERY_USABLE_WIDTH * (self.percentage / 100.0), 4)];
    self.fillWidthConstraint.active = YES;

    self.fillPrimaryColor = [UIColor systemGreenColor];
    self.fillSecondaryColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.6];
    self.statusAccentColor = [UIColor systemGreenColor];
    [self updateFillWidth];
    [self applyVisualStateAnimated:NO forceAnimationRestart:YES];
    [self updateMarkersAnimated:NO];
}

- (void)updateFillWidth {
    CGFloat fillWidth = BATTERY_USABLE_WIDTH * (self.percentage / 100.0);

    self.fillWidthConstraint.constant = MAX(fillWidth, 4);
    [self setNeedsLayout];
}

- (void)setPercentage:(CGFloat)percentage {
    _percentage = MAX(0.0, MIN(percentage, 100.0));
    self.percentLabel.text = [NSString stringWithFormat:@"%.0f%%", _percentage];
    [self updateFillWidth];
}

- (void)setChargeBelow:(NSInteger)chargeBelow {
    _chargeBelow = chargeBelow;
    [self updateMarkersAnimated:YES];
}

- (void)setChargeAbove:(NSInteger)chargeAbove {
    _chargeAbove = chargeAbove;
    [self updateMarkersAnimated:YES];
}

- (void)updateMarkersAnimated:(BOOL)animated {
    // 标记线在 batteryInner 内，位置应该和 fillView 对齐
    // 标记线起始位置 = BATTERY_FILL_PADDING (fillView的左边距)
    CGFloat lowX = BATTERY_FILL_PADDING + BATTERY_USABLE_WIDTH * (self.chargeBelow / 100.0);
    CGFloat highX = BATTERY_FILL_PADDING + BATTERY_USABLE_WIDTH * (self.chargeAbove / 100.0);
    // 仅限流态不画「停止充电电量」标记线（limit-only-battery-icon-leftovers）：该模式由系统
    // 负责电量上限，chargeAbove 只是 App 侧持久化的陈旧配置，不代表当前生效上限；画一条绿色
    // 标记既是完整控制模式的遗留，也会给出错误暗示。判据与填充色同读 operationMode——不另写
    // 一套模式判据，避免"填充已是限流档位色而竖杠仍按完整控制画"的分裂。
    BOOL showHighMarker = (self.chargeAbove < 100)
        && [CLBatteryManager shared].operationMode != CLOperationModeLimitOnly;
    
    void (^updateBlock)(void) = ^{
        // 标记线高度和 fillView 一致
        self.lowMarker.frame = CGRectMake(lowX - 1.5, BATTERY_FILL_PADDING, 3, BATTERY_USABLE_HEIGHT);
        self.lowMarker.alpha = self.showLowMarker ? 1.0 : 0.0;
        self.highMarker.frame = CGRectMake(highX - 1.5, BATTERY_FILL_PADDING, 3, BATTERY_USABLE_HEIGHT);
        self.highMarker.alpha = showHighMarker ? 1.0 : 0.0;
    };
    
    if (animated) {
        [UIView animateWithDuration:0.15 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:updateBlock completion:nil];
    } else {
        updateBlock();
    }
}

- (void)setShowLowMarker:(BOOL)showLowMarker {
    _showLowMarker = showLowMarker;
    [UIView animateWithDuration:0.25 animations:^{
        self.lowMarker.alpha = showLowMarker ? 1.0 : 0.0;
    }];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    self.fillGradient.frame = self.fillView.bounds;
    self.flowOverlayLayer.frame = self.fillView.bounds;
    self.temperatureGlowLayer.frame = self.fillView.bounds;
    self.flowOverlayLayer.cornerRadius = self.fillView.layer.cornerRadius;
    self.temperatureGlowLayer.cornerRadius = self.fillView.layer.cornerRadius;
    [self updateMarkersAnimated:NO];
}

- (void)didMoveToWindow {
    [super didMoveToWindow];
    [self applyVisualStateAnimated:NO forceAnimationRestart:YES];
}

- (void)accessibilitySettingsDidChange {
    [self applyVisualStateAnimated:NO forceAnimationRestart:YES];
}

- (BOOL)shouldReduceMotion {
    return UIAccessibilityIsReduceMotionEnabled() || self.window == nil;
}

- (CLBatteryVisualState)visualStateForManager:(CLBatteryManager *)manager {
    // 仅限流态优先于 daemon 推导链（limit-only-battery-icon-visuals）：该模式下 daemon 不驻留，
    // policyState / amperage 停在切模式前的陈旧值，走下面这条链只会复读旧态。
    if (manager.operationMode == CLOperationModeLimitOnly) {
        return [self limitOnlyVisualStateForManager:manager];
    }
    NSString *policyState = CLDisplayedPowerStateForManager(manager);
    if ([policyState isEqualToString:@"temp_paused"]) {
        return CLBatteryVisualStateTempPaused;
    }
    if ([policyState isEqualToString:@"hold_recharge"]) {
        return CLBatteryVisualStateHoldRecharge;
    }
    if ([policyState isEqualToString:@"hold"]) {
        return CLBatteryVisualStateHold;
    }
    if ([policyState isEqualToString:@"no_inflow"]) {
        return CLBatteryVisualStateNoInflow;
    }
    if ([policyState isEqualToString:@"charging"] || manager.holdCharging) {
        return CLBatteryVisualStateCharging;
    }
    if ([policyState isEqualToString:@"stopped"] || [policyState isEqualToString:@"external_idle"]) {
        return CLBatteryVisualStatePaused;
    }
    if (manager.currentCapacity <= 20) {
        return CLBatteryVisualStateLowBattery;
    }
    return CLBatteryVisualStateIdleNormal;
}

// 仅限流态判据（limit-only-battery-icon-visuals）：只取仅限流模式的自有事实源。
// 时段与档位读 limitOnlyActiveScope / limitOnlyActiveLevel——与主页「当前生效」行同一处实现，
// 不另写一套判据，避免图标与状态行互相矛盾。
// 刻意不读 amperage / instantAmperage / policyState：仅限流模式下这三者已停止更新。
- (CLBatteryVisualState)limitOnlyVisualStateForManager:(CLBatteryManager *)manager {
    if (manager.limitOnlyActiveScope == CLLimitOnlyScopeOff) {
        return CLBatteryVisualStateLimitOnlyOff;
    }
    NSString *level = manager.limitOnlyActiveLevel;
    if ([level isEqualToString:@"nominal"]) {
        return CLBatteryVisualStateLimitOnlyNominal;
    }
    if ([level isEqualToString:@"light"]) {
        return CLBatteryVisualStateLimitOnlyLight;
    }
    if ([level isEqualToString:@"moderate"]) {
        return CLBatteryVisualStateLimitOnlyModerate;
    }
    if ([level isEqualToString:@"heavy"]) {
        return CLBatteryVisualStateLimitOnlyHeavy;
    }
    // 档位名无法识别（理论上不会发生：limitOnlyActiveLevel 只返回上述五值之一）时
    // 落到关闭态，而不是猜一个档位给图标上色。
    return CLBatteryVisualStateLimitOnlyOff;
}

- (NSString *)limitOnlyStatusTextForManager:(CLBatteryManager *)manager {
    if (manager.limitOnlyActiveScope == CLLimitOnlyScopeOff) {
        return CLL(@"限流未开启");
    }
    NSString *levelName = [self limitOnlyLevelNameForManager:manager];
    return [NSString stringWithFormat:CLL(@"限流中 · %@"), levelName];
}

// 档位名查表：与主页仅限流卡片 limitOnlyModeText:fallback: 的映射一致（关闭/正常/轻度/中度/重度）。
- (NSString *)limitOnlyLevelNameForManager:(CLBatteryManager *)manager {
    NSString *level = manager.limitOnlyActiveLevel;
    if ([level isEqualToString:@"nominal"]) {
        return CLL(@"正常");
    }
    if ([level isEqualToString:@"light"]) {
        return CLL(@"轻度");
    }
    if ([level isEqualToString:@"moderate"]) {
        return CLL(@"中度");
    }
    if ([level isEqualToString:@"heavy"]) {
        return CLL(@"重度");
    }
    return CLL(@"关闭");
}

- (NSString *)statusIconNameForVisualState:(CLBatteryVisualState)state {
    switch (state) {
        case CLBatteryVisualStateCharging:
        case CLBatteryVisualStateHoldRecharge:
            return @"bolt.fill";
        case CLBatteryVisualStatePaused:
            return @"pause.fill";
        case CLBatteryVisualStateHold:
            return @"pause.circle.fill";
        case CLBatteryVisualStateTempPaused:
            return @"thermometer.sun";
        case CLBatteryVisualStateNoInflow:
            return @"slash.circle.fill";
        default:
            return nil;
    }
}

// 仅限流态的状态图标（limit-only-battery-icon-visuals）：插电充电时段统一用 bolt.fill 表达
// "正在充电"——填充色已被档位占用，充电事实需要另一个可观测通道；未充电时段用档位自己的
// 温度类图标。图标 tintColor 取当前档位填充主色，颜色同样表达档位。
- (NSString *)limitOnlyIconNameForState:(CLBatteryVisualState)state manager:(CLBatteryManager *)manager {
    if ([manager limitOnlyChargingPeriodApplies]) {
        return @"bolt.fill";
    }
    switch (state) {
        case CLBatteryVisualStateLimitOnlyNominal:
            return @"thermometer.low";
        case CLBatteryVisualStateLimitOnlyLight:
            return @"thermometer.medium";
        case CLBatteryVisualStateLimitOnlyModerate:
            return @"thermometer.sun";
        case CLBatteryVisualStateLimitOnlyHeavy:
            return @"flame.fill";
        case CLBatteryVisualStateLimitOnlyOff:
        default:
            return @"tortoise.fill";
    }
}

- (void)applyBatteryManager:(CLBatteryManager *)manager statusText:(NSString *)statusText {
    if (!manager) {
        return;
    }

    // 仅限流态的状态标签换用限流专属文案（limit-only-battery-icon-visuals D5）：调用方传入的
    // statusText 来自 powerStateLabelForManager:，那一套同时喂电源路径卡的「供电状态」行，
    // 不能为图标单独改；因此替换只发生在这里，不影响其他行。
    if (manager.operationMode == CLOperationModeLimitOnly) {
        self.statusLabel.text = [self limitOnlyStatusTextForManager:manager];
    } else {
        self.statusLabel.text = statusText ?: @"";
    }
    self.percentage = manager.currentCapacity;

    CLBatteryVisualState nextState = [self visualStateForManager:manager];
    BOOL stateChanged = (nextState != (CLBatteryVisualState)self.visualState);
    self.visualState = nextState;
    [self applyVisualStateAnimated:(self.window != nil && stateChanged) forceAnimationRestart:stateChanged];
}

// 仅限流态的流动动画参数（limit-only-battery-icon-visuals D3）：档位越高流速越快、越明显。
// 减弱动态效果时不降到 0（那就和关闭档位无法区分了），按既有 Charging/HoldRecharge 的
// 同比例收敛到 40%——颜色仍然分档，只是不再"流"。
- (CFTimeInterval)limitOnlyFlowDurationForState:(CLBatteryVisualState)state {
    switch (state) {
        case CLBatteryVisualStateLimitOnlyLight:
            return 2.6;
        case CLBatteryVisualStateLimitOnlyModerate:
            return 1.8;
        case CLBatteryVisualStateLimitOnlyHeavy:
            return 1.2;
        default:
            return 2.0;
    }
}

- (CGFloat)limitOnlyFlowOpacityForState:(CLBatteryVisualState)state {
    CGFloat base = 0.0;
    switch (state) {
        case CLBatteryVisualStateLimitOnlyLight:
            base = 0.30;
            break;
        case CLBatteryVisualStateLimitOnlyModerate:
            base = 0.40;
            break;
        case CLBatteryVisualStateLimitOnlyHeavy:
            base = 0.50;
            break;
        default:
            return 0.0;
    }
    return [self shouldReduceMotion] ? base * 0.4 : base;
}

- (void)applyVisualStateAnimated:(BOOL)animated forceAnimationRestart:(BOOL)forceAnimationRestart {
    CLBatteryVisualState state = (CLBatteryVisualState)self.visualState;
    BOOL reduceMotion = [self shouldReduceMotion];
    BOOL limitOnly = (state >= CLBatteryVisualStateLimitOnlyFirst && state <= CLBatteryVisualStateLimitOnlyLast);
    UIColor *primaryColor = [UIColor systemGreenColor];
    UIColor *secondaryColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.68];
    UIColor *accentColor = primaryColor;
    UIColor *glossColor = [UIColor colorWithWhite:1.0 alpha:0.3];
    UIColor *statusColor = [UIColor secondaryLabelColor];
    // 状态标签文字保持 secondaryLabelColor：档位色（尤其黄色）作为正文颜色在浅色模式下对比度
    // 不足，档位由填充色、图标着色与动画表达即可。
    NSString *iconName = limitOnly ? [self limitOnlyIconNameForState:state manager:[CLBatteryManager shared]]
                                   : [self statusIconNameForVisualState:state];

    CGFloat fillAlpha = 1.0;
    CGFloat flowOpacity = 0.0;
    CGFloat temperatureOpacity = 0.0;

    switch (state) {
        case CLBatteryVisualStateCharging:
            primaryColor = [UIColor systemGreenColor];
            secondaryColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.72];
            accentColor = primaryColor;
            glossColor = [UIColor colorWithWhite:1.0 alpha:0.36];
            flowOpacity = reduceMotion ? 0.14 : 0.45;
            break;
        case CLBatteryVisualStateLowBattery:
            if (self.percentage <= 10) {
                primaryColor = [UIColor systemRedColor];
                secondaryColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.65];
                statusColor = [UIColor systemRedColor];
            } else {
                primaryColor = [UIColor systemOrangeColor];
                secondaryColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.42];
                statusColor = [UIColor systemOrangeColor];
            }
            accentColor = primaryColor;
            glossColor = [primaryColor colorWithAlphaComponent:0.2];
            break;
        case CLBatteryVisualStatePaused:
            primaryColor = [UIColor systemBlueColor];
            secondaryColor = [[UIColor systemIndigoColor] colorWithAlphaComponent:0.48];
            accentColor = primaryColor;
            glossColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.16];
            break;
        case CLBatteryVisualStateHold:
            primaryColor = [UIColor systemTealColor];
            secondaryColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.5];
            accentColor = primaryColor;
            glossColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.18];
            break;
        case CLBatteryVisualStateHoldRecharge:
            primaryColor = [UIColor systemGreenColor];
            secondaryColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.66];
            accentColor = primaryColor;
            glossColor = [UIColor colorWithWhite:1.0 alpha:0.34];
            flowOpacity = reduceMotion ? 0.12 : 0.3;
            break;
        case CLBatteryVisualStateTempPaused:
            primaryColor = [UIColor systemOrangeColor];
            secondaryColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.55];
            accentColor = [UIColor systemOrangeColor];
            glossColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.2];
            statusColor = [UIColor systemOrangeColor];
            temperatureOpacity = reduceMotion ? 0.2 : 0.34;
            break;
        case CLBatteryVisualStateNoInflow:
            primaryColor = [UIColor systemGrayColor];
            secondaryColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.35];
            accentColor = [UIColor systemTealColor];
            glossColor = [[UIColor systemGrayColor] colorWithAlphaComponent:0.14];
            statusColor = [UIColor tertiaryLabelColor];
            fillAlpha = 0.9;
            break;
        case CLBatteryVisualStateLimitOnlyOff:
            // 档位关闭：靛蓝、无循环动画（D4）。刻意不回绿色——模式仍是仅限流，
            // 图标要如实反映"限流模式、当前时段没有热模拟"，而不是假装回到常规态。
            primaryColor = [UIColor systemIndigoColor];
            secondaryColor = [[UIColor systemIndigoColor] colorWithAlphaComponent:0.55];
            accentColor = primaryColor;
            glossColor = [[UIColor systemIndigoColor] colorWithAlphaComponent:0.16];
            break;
        case CLBatteryVisualStateLimitOnlyNominal:
            primaryColor = [UIColor systemTealColor];
            secondaryColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.60];
            accentColor = primaryColor;
            glossColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.18];
            break;
        case CLBatteryVisualStateLimitOnlyLight:
            primaryColor = [UIColor systemYellowColor];
            secondaryColor = [[UIColor systemYellowColor] colorWithAlphaComponent:0.60];
            accentColor = primaryColor;
            glossColor = [[UIColor systemYellowColor] colorWithAlphaComponent:0.20];
            break;
        case CLBatteryVisualStateLimitOnlyModerate:
            primaryColor = [UIColor systemOrangeColor];
            secondaryColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.62];
            accentColor = primaryColor;
            glossColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.20];
            break;
        case CLBatteryVisualStateLimitOnlyHeavy:
            primaryColor = [UIColor systemRedColor];
            secondaryColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.65];
            accentColor = primaryColor;
            glossColor = [[UIColor systemRedColor] colorWithAlphaComponent:0.22];
            break;
        case CLBatteryVisualStateIdleNormal:
        default:
            primaryColor = [UIColor systemGreenColor];
            secondaryColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.62];
            accentColor = primaryColor;
            glossColor = [UIColor colorWithWhite:1.0 alpha:0.28];
            break;
    }

    self.fillPrimaryColor = primaryColor;
    self.fillSecondaryColor = secondaryColor;
    self.statusAccentColor = accentColor;
    self.statusLabel.textColor = statusColor;
    self.fillView.alpha = fillAlpha;
    self.glossView.backgroundColor = glossColor;
    if (limitOnly) {
        // 静态不透明度与动画启动参数走同一个查表，避免两处各写一份数值后漂移。
        flowOpacity = [self limitOnlyFlowOpacityForState:state];
    }
    self.flowOverlayLayer.opacity = flowOpacity;
    self.temperatureGlowLayer.opacity = temperatureOpacity;

    [self applyGradientColorsAnimated:animated];
    [self updateStatusIconWithName:iconName animated:animated];

    BOOL needsAnimation = [self needsContinuousAnimationForState:state];
    BOOL hasAnimation = [self hasContinuousAnimationForState:state];

    if (forceAnimationRestart || (!needsAnimation && hasAnimation)) {
        [self stopContinuousAnimations];
    }

    if (needsAnimation && (forceAnimationRestart || !hasAnimation)) {
        [self startContinuousAnimationIfNeeded];
    }
}

- (BOOL)needsContinuousAnimationForState:(CLBatteryVisualState)state {
    switch (state) {
        case CLBatteryVisualStateCharging:
        case CLBatteryVisualStateHoldRecharge:
        case CLBatteryVisualStateTempPaused:
            return YES;
        case CLBatteryVisualStateLowBattery:
            return (self.percentage <= 10);
        case CLBatteryVisualStateIdleNormal:
            return YES;
        case CLBatteryVisualStateLimitOnlyNominal:
        case CLBatteryVisualStateLimitOnlyLight:
        case CLBatteryVisualStateLimitOnlyModerate:
        case CLBatteryVisualStateLimitOnlyHeavy:
            return YES;
        case CLBatteryVisualStateLimitOnlyOff:
        default:
            return NO;
    }
}

- (BOOL)hasContinuousAnimationForState:(CLBatteryVisualState)state {
    switch (state) {
        case CLBatteryVisualStateCharging:
        case CLBatteryVisualStateHoldRecharge:
            return ([self.flowOverlayLayer animationForKey:@"cl.flow"] != nil);
        case CLBatteryVisualStateLowBattery:
            return ([self.fillView.layer animationForKey:@"cl.lowBatteryPulse"] != nil);
        case CLBatteryVisualStateTempPaused:
            return ([self.temperatureGlowLayer animationForKey:@"cl.temperature"] != nil);
        case CLBatteryVisualStateIdleNormal:
            return ([self.glossView.layer animationForKey:@"cl.gloss"] != nil);
        case CLBatteryVisualStateLimitOnlyNominal:
            // 微光呼吸复用光泽层动画，与 IdleNormal 同一个 key——两个状态不会同时在场，
            // 停止/启动逻辑因此可以照旧按 key 判存。
            return ([self.glossView.layer animationForKey:@"cl.gloss"] != nil);
        case CLBatteryVisualStateLimitOnlyLight:
        case CLBatteryVisualStateLimitOnlyModerate:
        case CLBatteryVisualStateLimitOnlyHeavy:
            return ([self.flowOverlayLayer animationForKey:@"cl.flow"] != nil);
        default:
            return NO;
    }
}

- (void)applyGradientColorsAnimated:(BOOL)animated {
    NSArray *targetColors = @[(id)self.fillPrimaryColor.CGColor, (id)self.fillSecondaryColor.CGColor];
    id currentColors = self.fillGradient.presentationLayer ? ((CAGradientLayer *)self.fillGradient.presentationLayer).colors : self.fillGradient.colors;
    self.fillGradient.colors = targetColors;
    self.chargingIcon.tintColor = self.statusAccentColor;

    if (animated && currentColors) {
        CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:@"colors"];
        animation.fromValue = currentColors;
        animation.toValue = targetColors;
        animation.duration = 0.22;
        animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
        [self.fillGradient addAnimation:animation forKey:@"cl.gradient.transition"];
    }
}

- (void)updateStatusIconWithName:(NSString *)iconName animated:(BOOL)animated {
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    UIImage *icon = iconName.length > 0 ? CLSymbolImage(iconName, config) : nil;
    void (^changes)(void) = ^{
        self.chargingIcon.image = icon;
        self.chargingIcon.tintColor = self.statusAccentColor;
        self.chargingIcon.alpha = icon ? 1.0 : 0.0;
    };

    if (animated && self.window != nil) {
        if (!self.chargingIcon.hidden || icon != nil) {
            self.chargingIcon.hidden = NO;
            [UIView transitionWithView:self.chargingIcon
                              duration:0.18
                               options:UIViewAnimationOptionTransitionCrossDissolve | UIViewAnimationOptionAllowUserInteraction
                            animations:changes
                            completion:^(BOOL finished) {
                                self.chargingIcon.hidden = (icon == nil);
                            }];
            return;
        }
    }

    changes();
    self.chargingIcon.hidden = (icon == nil);
}

- (void)stopContinuousAnimations {
    [self.flowOverlayLayer removeAnimationForKey:@"cl.flow"];
    [self.temperatureGlowLayer removeAnimationForKey:@"cl.temperature"];
    [self.glossView.layer removeAnimationForKey:@"cl.gloss"];
    [self.fillView.layer removeAnimationForKey:@"cl.lowBatteryPulse"];
    [self.chargingIcon.layer removeAnimationForKey:@"cl.iconPulse"];
}

- (void)startContinuousAnimationIfNeeded {
    if ([self shouldReduceMotion]) {
        return;
    }

    CLBatteryVisualState state = (CLBatteryVisualState)self.visualState;
    switch (state) {
        case CLBatteryVisualStateCharging:
            [self startFlowAnimationWithDuration:1.25 opacity:0.45];
            [self startIconPulseWithScale:1.06 duration:0.95];
            break;
        case CLBatteryVisualStateHoldRecharge:
            [self startFlowAnimationWithDuration:2.0 opacity:0.28];
            [self startIconPulseWithScale:1.04 duration:1.35];
            break;
        case CLBatteryVisualStateLowBattery:
            if (self.percentage <= 10) {
                CABasicAnimation *pulse = [CABasicAnimation animationWithKeyPath:@"opacity"];
                pulse.fromValue = @0.78;
                pulse.toValue = @1.0;
                pulse.duration = 0.9;
                pulse.autoreverses = YES;
                pulse.repeatCount = HUGE_VALF;
                pulse.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                [self.fillView.layer addAnimation:pulse forKey:@"cl.lowBatteryPulse"];
            }
            break;
        case CLBatteryVisualStateTempPaused: {
            [self startIconPulseWithScale:1.03 duration:1.45];
            CABasicAnimation *heat = [CABasicAnimation animationWithKeyPath:@"opacity"];
            heat.fromValue = @0.16;
            heat.toValue = @0.42;
            heat.duration = 1.45;
            heat.autoreverses = YES;
            heat.repeatCount = HUGE_VALF;
            heat.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
            [self.temperatureGlowLayer addAnimation:heat forKey:@"cl.temperature"];
            break;
        }
        case CLBatteryVisualStateIdleNormal:
            {
                CABasicAnimation *gloss = [CABasicAnimation animationWithKeyPath:@"opacity"];
                gloss.fromValue = @0.12;
                gloss.toValue = @0.28;
                gloss.duration = 2.6;
                gloss.autoreverses = YES;
                gloss.repeatCount = HUGE_VALF;
                gloss.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                [self.glossView.layer addAnimation:gloss forKey:@"cl.gloss"];
            }
            break;
        case CLBatteryVisualStateLimitOnlyNominal:
            // 微光呼吸：与 IdleNormal 同一段光泽层往返动画（同一 key，两个状态不会同时在场）。
            {
                CABasicAnimation *gloss = [CABasicAnimation animationWithKeyPath:@"opacity"];
                gloss.fromValue = @0.12;
                gloss.toValue = @0.28;
                gloss.duration = 2.6;
                gloss.autoreverses = YES;
                gloss.repeatCount = HUGE_VALF;
                gloss.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
                [self.glossView.layer addAnimation:gloss forKey:@"cl.gloss"];
            }
            break;
        case CLBatteryVisualStateLimitOnlyLight:
        case CLBatteryVisualStateLimitOnlyModerate:
        case CLBatteryVisualStateLimitOnlyHeavy:
            // 档位越高流速越快：时长与不透明度都由档位查表给出，一处定义。
            [self startFlowAnimationWithDuration:[self limitOnlyFlowDurationForState:state]
                                        opacity:[self limitOnlyFlowOpacityForState:state]];
            break;
        case CLBatteryVisualStateLimitOnlyOff:
        default:
            break;
    }
}

- (void)startFlowAnimationWithDuration:(CFTimeInterval)duration opacity:(CGFloat)opacity {
    self.flowOverlayLayer.opacity = opacity;
    CABasicAnimation *animation = [CABasicAnimation animationWithKeyPath:@"locations"];
    animation.fromValue = @[@(-1.0), @(-0.45), @(0.1)];
    animation.toValue = @[@(0.9), @(1.35), @(1.8)];
    animation.duration = duration;
    animation.repeatCount = HUGE_VALF;
    animation.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut];
    [self.flowOverlayLayer addAnimation:animation forKey:@"cl.flow"];
}

- (void)startIconPulseWithScale:(CGFloat)scale duration:(CFTimeInterval)duration {
    if (self.chargingIcon.hidden) {
        return;
    }
    CAKeyframeAnimation *pulse = [CAKeyframeAnimation animationWithKeyPath:@"transform.scale"];
    pulse.values = @[@1.0, @(scale), @1.0];
    pulse.duration = duration;
    pulse.repeatCount = HUGE_VALF;
    pulse.timingFunctions = @[
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut],
        [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseInEaseOut]
    ];
    [self.chargingIcon.layer addAnimation:pulse forKey:@"cl.iconPulse"];
}

@end

#pragma mark - 软件设置页面

static const NSInteger CLSoftwareNotificationSwitchTag = 4201;

static NSString *CLDaemonLanguageValueForLocaleIdentifier(NSString *identifier) {
    NSString *lang = [identifier isKindOfClass:[NSString class]] ? identifier.lowercaseString : @"";
    if ([lang hasPrefix:@"zh-hans"] || [lang hasPrefix:@"zh-cn"] || [lang hasPrefix:@"zh-sg"]) {
        return @"zh_CN";
    }
    if ([lang hasPrefix:@"zh-hant"] || [lang hasPrefix:@"zh-tw"] || [lang hasPrefix:@"zh-hk"] || [lang hasPrefix:@"zh-mo"]) {
        return @"zh_TW";
    }
    if ([lang hasPrefix:@"ar"]) {
        return @"ar";
    }
    if ([lang hasPrefix:@"vi"]) {
        return @"vi";
    }
    return @"en";
}

static NSString * const CLStopChargePresetDefaultsKey = @"StopChargePresetValue";

// App 四键走共享 plist（getlocalKV_C / setlocalKV_C → CLSettingsStore）。
// setlocalKV_C 内部 apply 失败时已 post CLConfigWriteFailedNotification，此处不要再 post 一次。
static NSInteger CLLocalIntegerForKey(NSString *key, NSInteger defaultValue) {
    id val = getlocalKV_C(key);
    if ([val isKindOfClass:[NSNumber class]]) {
        return [val integerValue];
    }
    return defaultValue;
}

static void CLSetLocalIntegerForKey(NSString *key, NSInteger value) {
    setlocalKV_C(key, @(value));
}

static NSInteger CLNormalizedStopChargePresetValue(NSInteger value) {
    if (value <= 0) {
        return 0;
    }
    if (value < 15) {
        return 15;
    }
    if (value > 100) {
        return 100;
    }
    return value;
}

static NSInteger CLStoredStopChargePresetValue(void) {
    return CLNormalizedStopChargePresetValue(CLLocalIntegerForKey(CLStopChargePresetDefaultsKey, 0));
}

static void CLStoreStopChargePresetValue(NSInteger value) {
    CLSetLocalIntegerForKey(CLStopChargePresetDefaultsKey, CLNormalizedStopChargePresetValue(value));
}

static NSString *CLStopChargePresetSettingsText(NSInteger value) {
    NSInteger normalized = CLNormalizedStopChargePresetValue(value);
    if (normalized <= 0) {
        return CLL(@"未设置");
    }
    return [NSString stringWithFormat:@"%ld%%", (long)normalized];
}

static NSString *CLStopChargePresetButtonTitle(NSInteger value) {
    NSInteger normalized = CLNormalizedStopChargePresetValue(value);
    if (normalized <= 0) {
        return CLL(@"预设");
    }
    return [NSString stringWithFormat:@"%ld", (long)normalized];
}

static UIColor *CLStopChargePresetAccentColor(void) {
    UIColor *lightColor = [UIColor colorWithRed:0.64 green:0.79 blue:0.20 alpha:1.0];
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor * _Nonnull(UITraitCollection * _Nonnull traitCollection) {
            if (traitCollection.userInterfaceStyle == UIUserInterfaceStyleDark) {
                return [UIColor colorWithRed:0.76 green:0.90 blue:0.34 alpha:1.0];
            }
            return lightColor;
        }];
    }
    return lightColor;
}

static void CLPresentStopChargePresetEditor(UIViewController *presenter,
                                            NSInteger currentPreset,
                                            NSInteger suggestedValue,
                                            void (^saveHandler)(NSInteger value),
                                            dispatch_block_t clearHandler) {
    NSInteger normalizedPreset = CLNormalizedStopChargePresetValue(currentPreset);
    NSInteger normalizedSuggested = CLNormalizedStopChargePresetValue(suggestedValue);
    if (normalizedSuggested <= 0) {
        normalizedSuggested = 80;
    }

    NSString *message = normalizedPreset > 0
        ? CLL(@"输入 15 到 100 的预设电量。主页按钮点击即可一键应用，长按可再次调整。")
        : CLL(@"输入 15 到 100 的预设电量。保存后，主页按钮会显示该电量，并可一键应用。");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"设置停充预设")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.placeholder = @"15-100";
        NSInteger initialValue = normalizedPreset > 0 ? normalizedPreset : normalizedSuggested;
        textField.text = [NSString stringWithFormat:@"%ld", (long)initialValue];
        textField.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];

    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];

    if (normalizedPreset > 0 && clearHandler) {
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"清除预设")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction * _Nonnull action) {
            clearHandler();
        }]];
    }

    if (saveHandler) {
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"保存")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            UITextField *textField = alert.textFields.firstObject;
            NSInteger inputValue = CLNormalizedStopChargePresetValue(textField.text.integerValue);
            if (inputValue <= 0) {
                inputValue = normalizedSuggested;
            }
            saveHandler(inputValue);
        }]];
    }

    [presenter presentViewController:alert animated:YES completion:nil];
}

@interface CLSoftwareSettingsViewController : UIViewController
@end

@interface CLSoftwareSettingsViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) CLGlassCard *settingsCard;
@property (nonatomic, strong) UISlider *hapticTestSlider;
@property (nonatomic, strong) UILabel *hapticValueLabelView;
@property (nonatomic, strong) UIView *hapticRow;
@property (nonatomic, strong) UIView *hapticDetailView;
@property (nonatomic, strong) UIImageView *hapticChevron;
@property (nonatomic, strong) UISegmentedControl *hapticSegment;
@property (nonatomic, assign) BOOL hapticExpanded;
- (void)configDidUpdate;
- (UISwitch *)switchInCard:(CLGlassCard *)card tag:(NSInteger)tag;
- (NSString *)daemonLanguageValueForAppLanguage:(CLAppLanguage)language;
- (void)syncDaemonLanguageWithAppLanguage:(CLAppLanguage)language;
- (void)promptLegacyResidualCleanupWithPaths:(NSArray<NSString *> *)paths completion:(dispatch_block_t)completion;
- (void)showLegacyResidualCleanupResult:(NSDictionary *)result;
- (NSString *)softwareLogLevelText;
- (void)softwareLogLevelTapped:(UITapGestureRecognizer *)tap;
- (void)softwarePolicyDiagnosticsTapped;
@end

@implementation CLSoftwareSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    CLApplyLanguageFromSettings();
    self.title = CLL(@"软件设置");
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    [self setupUI];
    // 日志级别：旧版本未设置时默认 normal
    NSString *logLevel = getlocalKV_C(@"log_level");
    if (!logLevel || logLevel.length == 0) {
        [[CLAPIClient shared] setConfigWithKey:@"log_level" value:@"normal" completion:nil];
    }
    [self syncDaemonLanguageWithAppLanguage:CLGetAppLanguage()];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languageDidChange)
                                                 name:CLAppLanguageDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(updateCheckStatusDidChange)
                                                 name:CLUpdateCheckStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(configDidUpdate)
                                                 name:CLConfigDidUpdateNotification
                                               object:nil];
}

- (void)setupUI {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    [self.view addSubview:self.scrollView];
    
    self.mainStack = [[UIStackView alloc] init];
    self.mainStack.axis = UILayoutConstraintAxisVertical;
    self.mainStack.spacing = 16;
    self.mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:containerView];
    [containerView addSubview:self.mainStack];
    
    NSLayoutConstraint *widthConstraint = [self.mainStack.widthAnchor constraintEqualToAnchor:containerView.widthAnchor constant:-32];
    widthConstraint.priority = UILayoutPriorityDefaultHigh;
    // 列宽硬上限（required）= 容器-32：防止英文长文案把 750 等宽约束打破、
    // 列被撑到 600pt 上限（iPad 布局）。与主页 maxWidthConstraint 同一修复。
    NSLayoutConstraint *maxWidthConstraint = [self.mainStack.widthAnchor constraintLessThanOrEqualToAnchor:containerView.widthAnchor constant:-32];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [containerView.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [containerView.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [containerView.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [containerView.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
        [containerView.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor],

        [self.mainStack.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:20],
        [self.mainStack.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-40],
        [self.mainStack.centerXAnchor constraintEqualToAnchor:containerView.centerXAnchor],
        widthConstraint,
        maxWidthConstraint,
        [self.mainStack.widthAnchor constraintLessThanOrEqualToConstant:600],
    ]];
    
    [self setupSettingsCard];
}

- (void)setupSettingsCard {
    self.settingsCard = [[CLGlassCard alloc] init];
    
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSString *freqValue = [self frequencyString:manager.updateFrequency];
    
    [self.settingsCard addSwitchRowWithIcon:@"bell.badge.fill" title:CLL(@"通知") isOn:manager.notificationEnabled color:[UIColor systemOrangeColor] tag:CLSoftwareNotificationSwitchTag onChange:^(BOOL isOn) {
        [manager setNotificationEnabled:isOn];
    }];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"clock.arrow.circlepath" title:CLL(@"刷新频率") value:freqValue color:[UIColor systemTealColor] target:self action:@selector(frequencyTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"globe" title:CLL(@"语言") value:[self languageValueLabel] color:[UIColor systemBlueColor] target:self action:@selector(languageTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"moon.fill" title:CLL(@"深色模式") value:[self appearanceValueLabel] color:[UIColor systemGrayColor] target:self action:@selector(darkModeTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"tag.fill" title:CLL(@"停充预设") value:[self chargeAbovePresetValueLabel] color:CLStopChargePresetAccentColor() target:self action:@selector(stopChargePresetTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"waveform.path.ecg" title:CLL(@"策略诊断") value:CLL(@"查看") color:[UIColor systemTealColor] target:self action:@selector(softwarePolicyDiagnosticsTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"doc.text" title:CLL(@"日志级别") value:self.softwareLogLevelText color:[UIColor systemPurpleColor] target:self action:@selector(softwareLogLevelTapped:)];
    [self.settingsCard addSeparator];
    [self.settingsCard.contentStack addArrangedSubview:[self buildHapticRow]];
    [self.settingsCard addSeparator];
    [self.settingsCard.contentStack addArrangedSubview:[self buildHapticDetailRow]];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"folder" title:CLL(@"应用数据目录") value:@"" color:[UIColor systemTealColor] target:self action:@selector(configFolderTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"doc.badge.gearshape" title:CLL(@"配置文件") value:@"" color:[UIColor systemBlueColor] target:self action:@selector(configDirectoryTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"arrow.triangle.swap" title:CLL(@"迁移/删除旧版数据") value:@"" color:[UIColor systemOrangeColor] target:self action:@selector(migrateLegacyDataTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"arrow.triangle.2.circlepath" title:CLL(@"检查更新") value:[self updateStatusValue] color:[UIColor systemIndigoColor] target:self action:@selector(checkUpdateTapped)];
    [self.settingsCard addSeparator];
    [self.settingsCard addNavigationRowWithIcon:@"questionmark.circle" title:CLL(@"帮助") value:@"" color:[UIColor systemBlueColor] target:self action:@selector(helpTapped)];
    
    [self.mainStack addArrangedSubview:self.settingsCard];
}

- (NSString *)updateStatusValue {
    return [[CLUpdateCheckManager sharedManager] statusText];
}

- (NSString *)frequencyString:(NSInteger)freq {
    return CLFrequencyString(freq);
}

- (NSString *)chargeAbovePresetValueLabel {
    return CLStopChargePresetSettingsText(CLStoredStopChargePresetValue());
}

- (void)updateCardValue:(CLGlassCard *)card title:(NSString *)title value:(NSString *)value {
    NSInteger tag = [title hash];
    for (UIView *row in card.contentStack.arrangedSubviews) {
        UILabel *label = [row viewWithTag:tag];
        if ([label isKindOfClass:[UILabel class]]) {
            label.text = value;
            return;
        }
    }
}

- (UIAlertAction *)checkedActionWithTitle:(NSString *)title checked:(BOOL)checked handler:(void (^)(UIAlertAction *action))handler {
    UIAlertAction *action = [UIAlertAction actionWithTitle:title style:UIAlertActionStyleDefault handler:handler];
    @try {
        [action setValue:@(checked) forKey:@"checked"];
    } @catch (NSException *exception) {
    }
    return action;
}

- (void)frequencyTapped {
    NSString *message = CLL(@"影响主页面电池状态/适配器/电池信息等数据的刷新频率，不影响后台守护策略。");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"刷新频率") message:message preferredStyle:UIAlertControllerStyleActionSheet];
    NSInteger current = [CLBatteryManager shared].updateFrequency;
    
    __weak typeof(self) weakSelf = self;
    [alert addAction:[self checkedActionWithTitle:CLL(@"1 秒") checked:(current == 1) handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setUpdateFrequency:1];
    }]];
    [alert addAction:[self checkedActionWithTitle:CLL(@"20 秒") checked:(current == 20) handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setUpdateFrequency:20];
    }]];
    [alert addAction:[self checkedActionWithTitle:CLL(@"1 分钟") checked:(current == 60) handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setUpdateFrequency:60];
    }]];
    [alert addAction:[self checkedActionWithTitle:CLL(@"10 分钟") checked:(current == 600) handler:^(UIAlertAction * _Nonnull action) {
        [weakSelf setUpdateFrequency:600];
    }]];
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        alert.popoverPresentationController.sourceView = self.view;
        alert.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 0, 0);
        alert.popoverPresentationController.permittedArrowDirections = 0;
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setUpdateFrequency:(NSInteger)freq {
    [CLBatteryManager shared].updateFrequency = freq;
    [self updateCardValue:self.settingsCard title:CLL(@"刷新频率") value:[self frequencyString:freq]];
}

- (void)languageTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"语言") message:nil preferredStyle:UIAlertControllerStyleActionSheet];
    CLAppLanguage current = CLGetAppLanguage();

    void (^applyLanguage)(CLAppLanguage) = ^(CLAppLanguage language) {
        NSError *error = nil;
        if (CLSetAppLanguage(language, &error)) {
            [self syncDaemonLanguageWithAppLanguage:language];
        }
        // 写失败：setlocalKVChecked/apply 已 post CLConfigWriteFailedNotification，勿双重弹窗。
        // error 仅用于调试；UI 合法入口不会触发 range 校验失败。
        (void)error;
    };

    [alert addAction:[self checkedActionWithTitle:CLL(@"跟随系统") checked:(current == CLAppLanguageSystem) handler:^(UIAlertAction * _Nonnull action) {
        applyLanguage(CLAppLanguageSystem);
    }]];
    [alert addAction:[self checkedActionWithTitle:CLL(@"English") checked:(current == CLAppLanguageEnglish) handler:^(UIAlertAction * _Nonnull action) {
        applyLanguage(CLAppLanguageEnglish);
    }]];
    [alert addAction:[self checkedActionWithTitle:CLL(@"简体中文") checked:(current == CLAppLanguageChineseSimplified) handler:^(UIAlertAction * _Nonnull action) {
        applyLanguage(CLAppLanguageChineseSimplified);
    }]];
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
        alert.popoverPresentationController.sourceView = self.view;
        alert.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 0, 0);
        alert.popoverPresentationController.permittedArrowDirections = 0;
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)darkModeTapped {
    if (@available(iOS 13.0, *)) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"深色模式") message:nil preferredStyle:UIAlertControllerStyleActionSheet];
        
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"跟随系统") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [self setAppearanceMode:0 label:CLL(@"跟随系统")];
        }]];
        
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"深色") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [self setAppearanceMode:2 label:CLL(@"深色")];
        }]];
        
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"浅色") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [self setAppearanceMode:1 label:CLL(@"浅色")];
        }]];
        
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
        if (UIDevice.currentDevice.userInterfaceIdiom == UIUserInterfaceIdiomPad) {
            alert.popoverPresentationController.sourceView = self.view;
            alert.popoverPresentationController.sourceRect = CGRectMake(self.view.bounds.size.width / 2, self.view.bounds.size.height / 2, 0, 0);
            alert.popoverPresentationController.permittedArrowDirections = 0;
        }
        [self presentViewController:alert animated:YES completion:nil];
    } else {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"深色模式") message:CLL(@"iOS 13+ 才支持深色模式") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

- (void)stopChargePresetTapped {
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSInteger currentPreset = CLStoredStopChargePresetValue();
    NSInteger suggestedValue = currentPreset > 0 ? currentPreset : manager.chargeAbove;
    __weak typeof(self) weakSelf = self;
    CLPresentStopChargePresetEditor(self,
                                    currentPreset,
                                    suggestedValue,
                                    ^(NSInteger value) {
        CLStoreStopChargePresetValue(value);
        [weakSelf updateCardValue:weakSelf.settingsCard title:CLL(@"停充预设") value:[weakSelf chargeAbovePresetValueLabel]];
    }, ^{
        CLStoreStopChargePresetValue(0);
        [weakSelf updateCardValue:weakSelf.settingsCard title:CLL(@"停充预设") value:[weakSelf chargeAbovePresetValueLabel]];
    });
}

- (NSString *)daemonLanguageValueForAppLanguage:(CLAppLanguage)language {
    switch (language) {
        case CLAppLanguageEnglish:
            return @"en";
        case CLAppLanguageChineseSimplified:
            return @"zh_CN";
        case CLAppLanguageSystem:
        default: {
            NSString *preferred = NSLocale.preferredLanguages.firstObject ?: @"en";
            return CLDaemonLanguageValueForLocaleIdentifier(preferred);
        }
    }
}

- (void)syncDaemonLanguageWithAppLanguage:(CLAppLanguage)language {
    NSString *langValue = [self daemonLanguageValueForAppLanguage:language];
    if (langValue.length == 0) {
        return;
    }
    [[CLAPIClient shared] setConfigWithKey:@"lang" value:langValue completion:nil];
}

- (NSInteger)hapticStyleValue {
    NSInteger style = CLLocalIntegerForKey(@"SliderHapticStyle", 0);
    if (style < 0 || style > 3) {
        return 2;
    }
    return style;
}

- (NSString *)hapticValueText {
    switch ([self hapticStyleValue]) {
        case 0: return CLL(@"关闭");
        case 1: return CLL(@"轻");
        case 3: return CLL(@"强");
        default: return CLL(@"中");
    }
}

- (UIView *)buildHapticRow {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.userInteractionEnabled = YES;
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = [UIColor systemOrangeColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIFontWeightMedium];
    iconView.image = CLSymbolImage(@"waveform.path.ecg", config);
    [row addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = CLL(@"滑动震动");
    titleLabel.font = [UIFont systemFontOfSize:15];
    titleLabel.textColor = [UIColor labelColor];
    [row addSubview:titleLabel];
    
    self.hapticValueLabelView = [[UILabel alloc] init];
    self.hapticValueLabelView.translatesAutoresizingMaskIntoConstraints = NO;
    self.hapticValueLabelView.text = [self hapticValueText];
    self.hapticValueLabelView.font = [UIFont systemFontOfSize:15];
    self.hapticValueLabelView.textColor = [UIColor secondaryLabelColor];
    self.hapticValueLabelView.textAlignment = NSTextAlignmentRight;
    [row addSubview:self.hapticValueLabelView];
    
    self.hapticChevron = [[UIImageView alloc] init];
    self.hapticChevron.translatesAutoresizingMaskIntoConstraints = NO;
    self.hapticChevron.image = CLSymbolImage(@"chevron.right", nil);
    self.hapticChevron.tintColor = [UIColor tertiaryLabelColor];
    [row addSubview:self.hapticChevron];
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleHapticExpanded)];
    [row addGestureRecognizer:tap];
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:44],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:22],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:12],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [self.hapticChevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [self.hapticChevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [self.hapticChevron.widthAnchor constraintEqualToConstant:10],
        [self.hapticValueLabelView.trailingAnchor constraintEqualToAnchor:self.hapticChevron.leadingAnchor constant:-6],
        [self.hapticValueLabelView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];
    
    self.hapticRow = row;
    return row;
}

- (UIView *)buildHapticDetailRow {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.alpha = 0.0;
    row.hidden = YES;
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = CLL(@"滑动震动强度");
    titleLabel.font = [UIFont systemFontOfSize:12];
    titleLabel.textColor = [UIColor secondaryLabelColor];
    titleLabel.numberOfLines = 1;
    [row addSubview:titleLabel];
    
    self.hapticSegment = [[UISegmentedControl alloc] initWithItems:@[CLL(@"关闭"), CLL(@"轻"), CLL(@"中"), CLL(@"强")]];
    self.hapticSegment.translatesAutoresizingMaskIntoConstraints = NO;
    self.hapticSegment.selectedSegmentIndex = [self hapticStyleValue];
    self.hapticSegment.apportionsSegmentWidthsByContent = YES;
    [self.hapticSegment setTitleTextAttributes:@{NSFontAttributeName: [UIFont systemFontOfSize:13 weight:UIFontWeightMedium]} forState:UIControlStateNormal];
    [self.hapticSegment addTarget:self action:@selector(hapticSegmentChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:self.hapticSegment];
    
    self.hapticTestSlider = [[UISlider alloc] init];
    self.hapticTestSlider.translatesAutoresizingMaskIntoConstraints = NO;
    self.hapticTestSlider.minimumValue = 0;
    self.hapticTestSlider.maximumValue = 100;
    self.hapticTestSlider.continuous = YES;
    self.hapticTestSlider.value = 0;
    self.hapticTestSlider.tintColor = [UIColor systemOrangeColor];
    [self.hapticTestSlider addTarget:self action:@selector(hapticSliderChanged:) forControlEvents:UIControlEventValueChanged];
    [row addSubview:self.hapticTestSlider];
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintEqualToConstant:124],
        [titleLabel.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [titleLabel.heightAnchor constraintEqualToConstant:16],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-16],
        [self.hapticSegment.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [self.hapticSegment.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [self.hapticSegment.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:10],
        [self.hapticSegment.heightAnchor constraintEqualToConstant:30],
        [self.hapticTestSlider.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [self.hapticTestSlider.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [self.hapticTestSlider.topAnchor constraintEqualToAnchor:self.hapticSegment.bottomAnchor constant:16],
        [self.hapticTestSlider.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12]
    ]];
    
    self.hapticDetailView = row;
    return row;
}

- (void)toggleHapticExpanded {
    self.hapticExpanded = !self.hapticExpanded;
    CGFloat angle = self.hapticExpanded ? (M_PI_2) : 0;
    if (self.hapticExpanded) {
        self.hapticDetailView.hidden = NO;
    }
    [UIView animateWithDuration:0.2 animations:^{
        self.hapticChevron.transform = CGAffineTransformMakeRotation(angle);
        self.hapticDetailView.alpha = self.hapticExpanded ? 1.0 : 0.0;
    } completion:^(BOOL finished) {
        if (!self.hapticExpanded) {
            self.hapticDetailView.hidden = YES;
        }
    }];
}

- (void)updateHapticSliderUI {
    NSInteger style = [self hapticStyleValue];
    if (self.hapticValueLabelView) {
        self.hapticValueLabelView.text = [self hapticValueText];
    }
    if (self.hapticSegment) {
        self.hapticSegment.selectedSegmentIndex = style;
    }
}

- (void)hapticSliderChanged:(UISlider *)sender {
    if (@available(iOS 10.0, *)) {
        NSInteger styleValue = [self hapticStyleValue];
        if (styleValue == 0) return;
        UIImpactFeedbackStyle style = UIImpactFeedbackStyleMedium;
        if (styleValue == 1) style = UIImpactFeedbackStyleLight;
        if (styleValue == 3) style = UIImpactFeedbackStyleHeavy;
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:style];
        [feedback impactOccurred];
        [feedback prepare];
    }
}

- (void)hapticSegmentChanged:(UISegmentedControl *)sender {
    NSInteger value = sender.selectedSegmentIndex;
    CLSetLocalIntegerForKey(@"SliderHapticStyle", value);
    [self updateHapticSliderUI];
}

- (void)setAppearanceMode:(NSInteger)style label:(NSString *)label {
    UIWindow *window = self.view.window;
    if (@available(iOS 13.0, *)) {
        window.overrideUserInterfaceStyle = (UIUserInterfaceStyle)style;
    }
    CLSetLocalIntegerForKey(@"AppAppearance", style);
    [self updateCardValue:self.settingsCard title:CLL(@"深色模式") value:label];
}

- (void)configFolderTapped {
    NSString *dirPath = getRuntimeDataRootPath_C() ?: @"";
    if (dirPath.length == 0) {
        dirPath = getAppDocumentsPath_C() ?: @"";
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *targetPath = @"";

    if (dirPath.length > 0) {
        BOOL isDir = NO;
        if ([fm fileExistsAtPath:dirPath isDirectory:&isDir] && isDir) {
            targetPath = dirPath;
        }
    }

    if (targetPath.length == 0) {
        targetPath = dirPath;
    }

    if (targetPath.length == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"无法打开") message:CLL(@"未能定位应用数据目录") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    CLOpenPathInFilza(self, targetPath);
}

- (void)configDirectoryTapped {
    NSString *confPath = getConfPath_C() ?: @"";
    if (confPath.length == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"无法打开") message:CLL(@"未能定位配置文件") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dirPath = [confPath stringByDeletingLastPathComponent];
    BOOL isDir = NO;
    if (dirPath.length > 0 && (![fm fileExistsAtPath:dirPath isDirectory:&isDir] || !isDir)) {
        NSError *error = nil;
        if (![fm createDirectoryAtPath:dirPath withIntermediateDirectories:YES attributes:nil error:&error]) {
            NSString *message = error.localizedDescription.length > 0 ? error.localizedDescription : CLL(@"未能定位配置文件");
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"无法打开") message:message preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
    }

    if (![fm fileExistsAtPath:confPath]) {
        NSError *ensureError = nil;
        NSString *ensuredPath = nil;
        if (!ensureLocalConfigFileExists_C(&ensuredPath, &ensureError)) {
            NSString *message = ensureError.localizedDescription.length > 0 ? ensureError.localizedDescription : CLL(@"未能定位配置文件");
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"无法打开") message:message preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
            return;
        }
        if (ensuredPath.length > 0) {
            confPath = ensuredPath;
        }
    }

    CLOpenPathInFilza(self, confPath);
}

- (void)helpTapped {
    Class vcClass = NSClassFromString(@"CLHelpViewController");
    if (vcClass) {
        UIViewController *vc = [[vcClass alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    } else {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"帮助") message:CLL(@"ChargeLimiter 是一款电池充电限制工具。\n\n设置充电上下限来保护电池健康度。") preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
    }
}

- (void)checkUpdateTapped {
    [[CLUpdateCheckManager sharedManager] performManualCheckFromPresenter:self];
}

- (void)migrateLegacyDataTapped {
    reloadLocalKVFromDisk_C();
    NSArray<NSString*> *legacyDirs = getLegacyConfigDirsWithData_C();
    NSArray<NSString*> *residualFiles = getLegacyResidualFiles_C();
    if (legacyDirs.count == 0 && residualFiles.count == 0) {
        UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"未发现旧版数据")
                                                                       message:CLL(@"当前未检测到可迁移的旧版配置文件。")
                                                                preferredStyle:UIAlertControllerStyleAlert];
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        [self presentViewController:alert animated:YES completion:nil];
        return;
    }
    if (legacyDirs.count == 0) {
        [self promptLegacyResidualCleanupWithPaths:residualFiles completion:nil];
        return;
    }

    NSString *displayLegacyDir = CLNumberedPathsText(legacyDirs);
    NSMutableString *message = [NSMutableString stringWithFormat:
                                CLL(@"检测到旧版本配置文件可能在：\n%@\n\n是否迁移到当前版本的 Documents 目录？\n\n提示：迁移会覆盖当前同名文件，并删除旧目录中的原文件。"),
                                displayLegacyDir];
    if (residualFiles.count > 0) {
        NSString *displayResidualFiles = CLNumberedPathsText(residualFiles);
        [message appendFormat:CLL(@"\n\n同时检测到旧版残留文件，可先删除残留再迁移：\n%@"), displayResidualFiles];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"迁移/删除旧版数据")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    if (residualFiles.count > 0) {
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"删除残留")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction * _Nonnull action) {
            [weakSelf promptLegacyResidualCleanupWithPaths:residualFiles completion:nil];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"立即迁移")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSDictionary *result = migrateLegacyConfigFiles_C();
        NSInteger migrated = [result[@"migrated"] integerValue];
        NSInteger replaced = [result[@"replaced"] integerValue];
        NSInteger missing = [result[@"missing"] integerValue];
        NSInteger failed = [result[@"failed"] integerValue];
        NSString *resultMessage = [NSString stringWithFormat:
                                   CLL(@"迁移完成。\n新建: %ld\n已覆盖: %ld\n未找到: %ld\n失败: %ld"),
                                   (long)migrated, (long)replaced, (long)missing, (long)failed];
        NSArray *errors = result[@"errors"];
        if ([errors isKindOfClass:[NSArray class]] && errors.count > 0) {
            NSString *firstError = [errors.firstObject description];
            resultMessage = [resultMessage stringByAppendingFormat:CLL(@"\n\n首个错误：%@"), firstError];
        }
        NSString *failedPath = CLFirstFailedRemovePathFromResult(result);
        UIAlertController *done = [UIAlertController alertControllerWithTitle:CLL(@"迁移结果")
                                                                      message:resultMessage
                                                               preferredStyle:UIAlertControllerStyleAlert];
        [done addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
        if (failedPath.length > 0) {
            [done addAction:[UIAlertAction actionWithTitle:CLL(@"跳转目录手动删除")
                                                     style:UIAlertActionStyleDefault
                                                   handler:^(UIAlertAction * _Nonnull action) {
                CLOpenPathInFilza(weakSelf, failedPath);
            }]];
        }
        [weakSelf presentViewController:done animated:YES completion:nil];
        [[CLAPIClient shared] sendRequest:@{@"api": @"reload_conf"} completion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
            [[CLAPIClient shared] applyNowWithCompletion:^(NSDictionary * _Nullable response2, NSError * _Nullable error2) {
                [[CLBatteryManager shared] refreshAll];
            }];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptLegacyResidualCleanupWithPaths:(NSArray<NSString *> *)paths completion:(dispatch_block_t)completion {
    NSString *displayPaths = CLNumberedPathsText(paths);
    NSString *message = [NSString stringWithFormat:
                         CLL(@"检测到旧版残留文件：\n%@\n\n这些文件不满足迁移条件，是否直接删除？"),
                         displayPaths];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"检测到旧版残留文件")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"暂不处理")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (completion) completion();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"删除残留")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSDictionary *result = cleanupLegacyResidualFiles_C();
        [weakSelf showLegacyResidualCleanupResult:result];
        if (completion) completion();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showLegacyResidualCleanupResult:(NSDictionary *)result {
    NSInteger removed = [result[@"removed"] integerValue];
    NSInteger failed = [result[@"failed"] integerValue];
    NSString *message = [NSString stringWithFormat:
                         CLL(@"残留清理完成。\n已删除: %ld\n失败: %ld"),
                         (long)removed, (long)failed];
    NSArray *errors = result[@"errors"];
    if ([errors isKindOfClass:[NSArray class]] && errors.count > 0) {
        NSString *firstError = [errors.firstObject description];
        message = [message stringByAppendingFormat:CLL(@"\n\n首个错误：%@"), firstError];
    }

    NSString *failedPath = CLFirstFailedRemovePathFromResult(result);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"残留清理结果")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定")
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    if (failedPath.length > 0) {
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"跳转目录手动删除")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            CLOpenPathInFilza(weakSelf, failedPath);
        }]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (NSString *)languageValueLabel {
    CLAppLanguage lang = CLGetAppLanguage();
    switch (lang) {
        case CLAppLanguageEnglish: return CLL(@"English");
        case CLAppLanguageChineseSimplified: return CLL(@"简体中文");
        default: return CLL(@"跟随系统");
    }
}

- (NSString *)appearanceValueLabel {
    NSInteger style = CLLocalIntegerForKey(@"AppAppearance", 0);
    switch (style) {
        case 1: return CLL(@"浅色");
        case 2: return CLL(@"深色");
        default: return CLL(@"跟随系统");
    }
}

- (void)languageDidChange {
    CLApplyLanguageFromSettings();
    self.title = CLL(@"软件设置");
    __weak typeof(self) weakSelf = self;
    void (^rebuildContent)(void) = ^{
        if (!weakSelf) { return; }
        [weakSelf.mainStack.arrangedSubviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
        [weakSelf setupSettingsCard];
    };
    if (self.presentedViewController) {
        [self dismissViewControllerAnimated:NO completion:rebuildContent];
    } else {
        rebuildContent();
    }
}

- (void)updateCheckStatusDidChange {
    [self updateCardValue:self.settingsCard title:CLL(@"检查更新") value:[self updateStatusValue]];
}

- (void)configDidUpdate {
    UISwitch *switchControl = [self switchInCard:self.settingsCard tag:CLSoftwareNotificationSwitchTag];
    if (!switchControl) {
        return;
    }
    BOOL enabled = [CLBatteryManager shared].notificationEnabled;
    [switchControl setOn:enabled animated:YES];
    UIImageView *iconView = objc_getAssociatedObject(switchControl, "iconView");
    UIColor *iconColor = objc_getAssociatedObject(switchControl, "iconColor");
    if (iconView) {
        iconView.tintColor = enabled ? (iconColor ?: [UIColor systemOrangeColor])
                                     : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7];
    }
    [self updateCardValue:self.settingsCard title:CLL(@"停充预设") value:[self chargeAbovePresetValueLabel]];
    [self updateCardValue:self.settingsCard title:CLL(@"日志级别") value:self.softwareLogLevelText];
}

- (NSString *)softwareLogLevelText {
    NSString *level = getlocalKV_C(@"log_level");
    if ([level isEqualToString:@"error"]) {
        return CLL(@"仅错误");
    }
    return CLL(@"标准");
}

- (void)softwareLogLevelTapped:(UITapGestureRecognizer *)tap {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"日志级别") message:nil preferredStyle:UIAlertControllerStyleAlert];

    __weak typeof(self) weakSelf = self;
    UIAlertAction *normalAction = [UIAlertAction actionWithTitle:CLL(@"标准") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [[CLAPIClient shared] setConfigWithKey:@"log_level" value:@"normal" completion:^(NSDictionary * _Nullable res, NSError * _Nullable err) {
            [weakSelf updateCardValue:weakSelf.settingsCard title:CLL(@"日志级别") value:weakSelf.softwareLogLevelText];
        }];
    }];
    [alert addAction:normalAction];

    UIAlertAction *errorAction = [UIAlertAction actionWithTitle:CLL(@"仅错误") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        [[CLAPIClient shared] setConfigWithKey:@"log_level" value:@"error" completion:^(NSDictionary * _Nullable res, NSError * _Nullable err) {
            [weakSelf updateCardValue:weakSelf.settingsCard title:CLL(@"日志级别") value:weakSelf.softwareLogLevelText];
        }];
    }];
    [alert addAction:errorAction];

    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)softwarePolicyDiagnosticsTapped {
    Class cls = NSClassFromString(@"CLPolicyDiagnosticsViewController");
    UIViewController *vc = [[cls alloc] init];
    if (vc) {
        [self.navigationController pushViewController:vc animated:YES];
    }
}

- (UISwitch *)switchInCard:(CLGlassCard *)card tag:(NSInteger)tag {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        UISwitch *switchControl = [row viewWithTag:tag];
        if ([switchControl isKindOfClass:[UISwitch class]]) {
            return switchControl;
        }
    }
    return nil;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end

#pragma mark - 主控制器

@interface CLSettingsViewController ()
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) UIView *contentContainerView;
@property (nonatomic, strong) CLBatteryStatusView *batteryStatus;
@property (nonatomic, strong) CLGlassCard *controlCard;
@property (nonatomic, strong) CLGlassCard *limitCard;
@property (nonatomic, strong) CLGlassCard *tempCard;       // 温度控制卡片
@property (nonatomic, strong) CLGlassCard *adapterCard;    // 适配器信息卡片
@property (nonatomic, strong) CLGlassCard *powerPathCard;  // 电源路径卡片
@property (nonatomic, strong) UIView *powerPathHoldSectionSeparator;
@property (nonatomic, strong) UIView *powerPathHoldCheckIntervalRow;
@property (nonatomic, strong) UIView *powerPathHoldRangeSeparator;
@property (nonatomic, strong) UIView *powerPathHoldRangeRow;
@property (nonatomic, strong) CLGlassCard *infoCard;
@property (nonatomic, strong) CLGlassCard *softwareSettingsEntryCard;
@property (nonatomic, strong) CLGlassCard *historyEntryCard;
@property (nonatomic, strong) CLGlassCard *compatTestEntryCard;
@property (nonatomic, strong) CLGlassCard *moreCard;
@property (nonatomic, strong) UIButton *refreshButton;
@property (nonatomic, strong) UILabel *softwareSettingsSubtitleLabel;
@property (nonatomic, strong) UILabel *historyEntrySubtitleLabel;
@property (nonatomic, assign) NSInteger chargeBelow;
@property (nonatomic, assign) NSInteger chargeAbove;
@property (nonatomic, strong) UIView *chargeBelowRow;
@property (nonatomic, strong) UIView *chargeAboveRow;      // 停止充电行
@property (nonatomic, strong) UIButton *chargeAbovePresetButton;
@property (nonatomic, strong) UIButton *setChargeAboveCurrentButton;
@property (nonatomic, strong) UIView *chargeBelowSeparator;
@property (nonatomic, strong) UIView *tempBelowRow;        // 温度下限行
@property (nonatomic, strong) UIView *tempAboveRow;        // 温度上限行
@property (nonatomic, strong) UIView *tempSeparator1;
@property (nonatomic, strong) UIView *tempSeparator2;
@property (nonatomic, assign) NSInteger chargeTempBelow;
@property (nonatomic, assign) NSInteger chargeTempAbove;
@property (nonatomic, strong) UIView *systemControlHintView;
@property (nonatomic, strong) UILabel *systemControlHintLabel;
@property (nonatomic, strong) NSTimer *systemControlHintTimer;
@property (nonatomic, strong) UIView *smartChargeRestoreBanner;
@property (nonatomic, strong) UIView *limitOnlyBanner;      // 仅限流常驻状态条（spec B5）
@property (nonatomic, strong) CLGlassCard *limitOnlyCard;   // 仅限流卡片：档位/会话状态/生效验证
@property (nonatomic, assign) NSInteger lastChargeAboveForHint;
@property (nonatomic, assign) BOOL lastSystemCapacityControlActiveForHint;
@property (nonatomic, assign) BOOL didCheckLegacyMigrationPrompt;
@property (nonatomic, assign) BOOL tempControlsShouldBeVisible;
- (void)promptLegacyMigrationIfNeeded;
- (void)showLegacyMigrationResult:(NSDictionary *)result;
- (void)promptLegacyResidualCleanupWithPaths:(NSArray<NSString *> *)paths completion:(dispatch_block_t)completion;
- (void)showLegacyResidualCleanupResult:(NSDictionary *)result;
- (void)setupSystemControlHintFloating;
- (void)updateSystemControlHintForChargeAbove:(NSInteger)newValue;
- (void)showSystemControlHintWithText:(NSString *)text;
- (BOOL)usesSystemCapacityControlForManager:(CLBatteryManager *)manager chargeAbove:(NSInteger)chargeAbove;
- (BOOL)isHoldSuppressedBySystemCapacityControlForManager:(CLBatteryManager *)manager;
- (void)updatePowerPathHoldVisibilityForManager:(CLBatteryManager *)manager;
- (void)setupLimitOnlyBanner;
- (void)setupLimitOnlyCard;
- (void)applyLimitOnlyUIGating;
- (void)updateLimitOnlyRows;
- (void)presentOperationModePicker;
- (void)presentLimitOnlyChargeLevelPicker;
- (void)presentLimitOnlyIdleLevelPicker;
- (void)presentLimitOnlyLevelPickerForScope:(CLLimitOnlyActiveScope)scope;
- (void)switchToOperationMode:(CLOperationMode)mode;
- (NSString *)operationModeText;
- (NSString *)limitOnlyModeText:(NSString *)level fallback:(NSString *)fallback;
- (NSString *)limitOnlyLevelText;
- (NSString *)limitOnlyIdleLevelText;
- (NSString *)limitOnlyActiveScopeText;
@end

@implementation CLSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    CLApplyLanguageFromSettings();
    (void)getAppDocumentsPath_C();
    self.chargeBelow = 20;
    self.chargeAbove = 80;
    self.lastChargeAboveForHint = self.chargeAbove;
    self.lastSystemCapacityControlActiveForHint = NO;
    self.chargeTempBelow = 35;  // 降温恢复温度
    self.chargeTempAbove = 40;  // 高温停充温度
    
    [self setupUI];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(batteryInfoDidUpdate)
                                                 name:CLBatteryInfoDidUpdateNotification
                                               object:nil];
    
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(configDidUpdate)
                                                 name:CLConfigDidUpdateNotification
                                               object:nil];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languageDidChange)
                                                 name:CLAppLanguageDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(updateCheckStatusDidChange)
                                                 name:CLUpdateCheckStatusDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applicationDidBecomeActive)
                                                 name:UIApplicationDidBecomeActiveNotification
                                               object:nil];

    [self updateCheckStatusDidChange];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    self.navigationController.navigationBarHidden = YES;
    [[CLBatteryManager shared] startAutoRefresh];
    // limit-only-battery-icon-visuals：setupView 给电池图标的初值是 IdleNormal（绿色）。
    // 仅限流模式下 daemon 不在场，要等首轮请求失败才补发通知，启动瞬间会闪一下绿色。
    // 这里先按当前模式立刻重算一次，不进 1s 链也不新增轮询。
    if ([CLBatteryManager shared].operationMode == CLOperationModeLimitOnly) {
        [self batteryInfoDidUpdate];
    }
    [self updateChargeAbovePresetButtonAppearance];
    if (!self.didCheckLegacyMigrationPrompt) {
        self.didCheckLegacyMigrationPrompt = YES;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self promptLegacyMigrationIfNeeded];
        });
    }
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    [[CLUpdateCheckManager sharedManager] performAutomaticCheck];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.navigationController.navigationBarHidden = NO;
    [[CLBatteryManager shared] stopAutoRefresh];
    [self.systemControlHintTimer invalidate];
    self.systemControlHintTimer = nil;
    self.systemControlHintView.alpha = 0;
    self.systemControlHintView.hidden = YES;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

#pragma mark - Legacy Migration

- (void)promptLegacyMigrationIfNeeded {
    static NSString * const kLegacyMigrationCheckedTokenKey = @"LegacyMigrationCheckedToken";
    NSUserDefaults *defaults = getAppUserDefaults();
    NSString *shortVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    NSString *buildVer = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleVersion"];
    if (![shortVer isKindOfClass:[NSString class]]) {
        shortVer = @"";
    }
    if (![buildVer isKindOfClass:[NSString class]]) {
        buildVer = @"";
    }
    NSString *currentToken = [NSString stringWithFormat:@"%@(%@)", shortVer, buildVer];
    NSString *checkedToken = [defaults stringForKey:kLegacyMigrationCheckedTokenKey];
    if ([checkedToken isKindOfClass:[NSString class]] && [checkedToken isEqualToString:currentToken]) {
        return;
    }

    reloadLocalKVFromDisk_C();
    NSArray<NSString*> *legacyDirs = getLegacyConfigDirsWithData_C();
    NSArray<NSString*> *residualFiles = getLegacyResidualFiles_C();
    if (legacyDirs.count == 0) {
        if (residualFiles.count > 0) {
            [self promptLegacyResidualCleanupWithPaths:residualFiles completion:^{
                [defaults setObject:currentToken forKey:kLegacyMigrationCheckedTokenKey];
                [defaults synchronize];
            }];
        } else {
            [defaults setObject:currentToken forKey:kLegacyMigrationCheckedTokenKey];
            [defaults synchronize];
        }
        return;
    }

    NSString *displayLegacyDir = CLNumberedPathsText(legacyDirs);
    NSMutableString *message = [NSMutableString stringWithFormat:
                                CLL(@"检测到旧版本配置文件可能在：\n%@\n\n是否迁移到当前版本的 Documents 目录？\n\n提示：新版卸载时会删除当前应用数据目录，历史记录会丢失。"),
                                displayLegacyDir];
    if (residualFiles.count > 0) {
        NSString *displayResidualFiles = CLNumberedPathsText(residualFiles);
        [message appendFormat:CLL(@"\n\n同时检测到旧版残留文件，可先删除残留再迁移：\n%@"), displayResidualFiles];
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"检测到旧版本数据")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"暂不迁移")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction * _Nonnull action) {
        [defaults setObject:currentToken forKey:kLegacyMigrationCheckedTokenKey];
        [defaults synchronize];
    }]];
    if (residualFiles.count > 0) {
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"删除残留")
                                                  style:UIAlertActionStyleDestructive
                                                handler:^(UIAlertAction * _Nonnull action) {
            [self promptLegacyResidualCleanupWithPaths:residualFiles completion:^{
                [defaults setObject:currentToken forKey:kLegacyMigrationCheckedTokenKey];
                [defaults synchronize];
            }];
        }]];
    }
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"立即迁移")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction * _Nonnull action) {
        [defaults setObject:currentToken forKey:kLegacyMigrationCheckedTokenKey];
        [defaults synchronize];
        NSDictionary *result = migrateLegacyConfigFiles_C();
        [weakSelf showLegacyMigrationResult:result];
        [[CLAPIClient shared] sendRequest:@{@"api": @"reload_conf"} completion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
            [[CLAPIClient shared] applyNowWithCompletion:^(NSDictionary * _Nullable response2, NSError * _Nullable error2) {
                [[CLBatteryManager shared] refreshAll];
            }];
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)promptLegacyResidualCleanupWithPaths:(NSArray<NSString *> *)paths completion:(dispatch_block_t)completion {
    NSString *displayPaths = CLNumberedPathsText(paths);
    NSString *message = [NSString stringWithFormat:
                         CLL(@"检测到旧版残留文件：\n%@\n\n这些文件不满足迁移条件，是否直接删除？"),
                         displayPaths];
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"检测到旧版残留文件")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"暂不处理")
                                              style:UIAlertActionStyleCancel
                                            handler:^(UIAlertAction * _Nonnull action) {
        if (completion) completion();
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"删除残留")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction * _Nonnull action) {
        NSDictionary *result = cleanupLegacyResidualFiles_C();
        [weakSelf showLegacyResidualCleanupResult:result];
        if (completion) completion();
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showLegacyMigrationResult:(NSDictionary *)result {
    NSInteger migrated = [result[@"migrated"] integerValue];
    NSInteger replaced = [result[@"replaced"] integerValue];
    NSInteger missing = [result[@"missing"] integerValue];
    NSInteger failed = [result[@"failed"] integerValue];
    NSString *message = [NSString stringWithFormat:
                         CLL(@"迁移完成。\n新建: %ld\n已覆盖: %ld\n未找到: %ld\n失败: %ld"),
                         (long)migrated, (long)replaced, (long)missing, (long)failed];
    NSArray *errors = result[@"errors"];
    if ([errors isKindOfClass:[NSArray class]] && errors.count > 0) {
        NSString *firstError = [errors.firstObject description];
        message = [message stringByAppendingFormat:CLL(@"\n\n首个错误：%@"), firstError];
    }
    message = [message stringByAppendingString:CLL(@"\n\n提示：若你之后卸载新版，历史记录会随应用数据目录一起删除。")];

    NSString *failedPath = CLFirstFailedRemovePathFromResult(result);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"迁移结果")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定")
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    if (failedPath.length > 0) {
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"跳转目录手动删除")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            CLOpenPathInFilza(weakSelf, failedPath);
        }]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)showLegacyResidualCleanupResult:(NSDictionary *)result {
    NSInteger removed = [result[@"removed"] integerValue];
    NSInteger failed = [result[@"failed"] integerValue];
    NSString *message = [NSString stringWithFormat:
                         CLL(@"残留清理完成。\n已删除: %ld\n失败: %ld"),
                         (long)removed, (long)failed];
    NSArray *errors = result[@"errors"];
    if ([errors isKindOfClass:[NSArray class]] && errors.count > 0) {
        NSString *firstError = [errors.firstObject description];
        message = [message stringByAppendingFormat:CLL(@"\n\n首个错误：%@"), firstError];
    }

    NSString *failedPath = CLFirstFailedRemovePathFromResult(result);
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"残留清理结果")
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定")
                                              style:UIAlertActionStyleDefault
                                            handler:nil]];
    if (failedPath.length > 0) {
        __weak typeof(self) weakSelf = self;
        [alert addAction:[UIAlertAction actionWithTitle:CLL(@"跳转目录手动删除")
                                                  style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction * _Nonnull action) {
            CLOpenPathInFilza(weakSelf, failedPath);
        }]];
    }
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Setup

- (void)setupUI {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.alwaysBounceVertical = YES;
    [self.view addSubview:self.scrollView];

    self.mainStack = [[UIStackView alloc] init];
    self.mainStack.axis = UILayoutConstraintAxisVertical;
    self.mainStack.spacing = 20;
    self.mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:containerView];
    [containerView addSubview:self.mainStack];
    self.contentContainerView = containerView;
    
    NSLayoutConstraint *widthConstraint = [self.mainStack.widthAnchor constraintEqualToAnchor:containerView.widthAnchor constant:-32];
    widthConstraint.priority = UILayoutPriorityDefaultHigh;
    // 列宽硬上限（required）= 容器-32：英文文案更长，内容固有宽度超屏时 Auto Layout
    // 会打破上面 750 的等宽约束、把列撑到 600pt 上限（iPad 布局），iPhone 上表现为
    // 两侧留白变大、控件被推出屏幕外。required 上限让超宽内容改为截断让位。
    NSLayoutConstraint *maxWidthConstraint = [self.mainStack.widthAnchor constraintLessThanOrEqualToAnchor:containerView.widthAnchor constant:-32];

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scrollView.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scrollView.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scrollView.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [containerView.topAnchor constraintEqualToAnchor:self.scrollView.topAnchor],
        [containerView.bottomAnchor constraintEqualToAnchor:self.scrollView.bottomAnchor],
        [containerView.leadingAnchor constraintEqualToAnchor:self.scrollView.leadingAnchor],
        [containerView.trailingAnchor constraintEqualToAnchor:self.scrollView.trailingAnchor],
        [containerView.widthAnchor constraintEqualToAnchor:self.scrollView.widthAnchor],

        [self.mainStack.topAnchor constraintEqualToAnchor:containerView.topAnchor constant:60],
        [self.mainStack.bottomAnchor constraintEqualToAnchor:containerView.bottomAnchor constant:-40],
        [self.mainStack.centerXAnchor constraintEqualToAnchor:containerView.centerXAnchor],
        widthConstraint,
        maxWidthConstraint,
        [self.mainStack.widthAnchor constraintLessThanOrEqualToConstant:600],
    ]];
    
    // 标题
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.text = CLL(@"ChargeLimiter");
    titleLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightBold];
    titleLabel.textColor = [UIColor labelColor];

    self.refreshButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.refreshButton.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *refreshConfig = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold];
    [self.refreshButton setImage:CLSymbolImage(@"arrow.clockwise", refreshConfig) forState:UIControlStateNormal];
    self.refreshButton.tintColor = [UIColor secondaryLabelColor];
    self.refreshButton.accessibilityLabel = CLL(@"立即刷新");
    [self.refreshButton addTarget:self action:@selector(refreshNowTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.refreshButton.widthAnchor constraintEqualToConstant:28].active = YES;
    [self.refreshButton.heightAnchor constraintEqualToConstant:28].active = YES;

    UIView *titleSpacer = [[UIView alloc] init];
    titleSpacer.translatesAutoresizingMaskIntoConstraints = NO;
    [titleSpacer setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [titleSpacer setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *titleStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, titleSpacer, self.refreshButton]];
    titleStack.axis = UILayoutConstraintAxisHorizontal;
    titleStack.alignment = UIStackViewAlignmentFirstBaseline;
    titleStack.spacing = 12;
    [self.mainStack addArrangedSubview:titleStack];
    
    // 标题下不再显示副标题
    
    // 电池状态
    self.batteryStatus = [[CLBatteryStatusView alloc] init];
    self.batteryStatus.translatesAutoresizingMaskIntoConstraints = NO;
    [self.batteryStatus.heightAnchor constraintEqualToConstant:80].active = YES;
    [self.mainStack addArrangedSubview:self.batteryStatus];
    [self.mainStack setCustomSpacing:12 afterView:self.batteryStatus];
    
    
    // 控制卡片
    [self setupControlCard];

    // 系统优化充电残留还原提示条（控制卡片下方，默认隐藏）
    [self setupSmartChargeRestoreBanner];

    // 充电限制卡片
    [self setupLimitCard];

    // 系统接管电量控制提示（悬浮显示在控制卡片和充电限制卡片之间）
    [self setupSystemControlHintFloating];
    
    // 温度控制卡片
    [self setupTempCard];
    
    // 适配器信息卡片
    [self setupAdapterCard];

    // 电源路径卡片
    [self setupPowerPathCard];
    
    // 电池信息卡片
    [self setupInfoCard];
    
    UILabel *toolsTitle = [[UILabel alloc] init];
    toolsTitle.text = CLL(@"更多功能");
    toolsTitle.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    toolsTitle.textColor = [UIColor secondaryLabelColor];
    [self.mainStack addArrangedSubview:toolsTitle];
    [self.mainStack setCustomSpacing:8 afterView:toolsTitle];
    
    // 历史统计入口
    [self setupHistoryEntryCard];

    // 电池兼容性测试入口（历史统计下方）
    [self setupCompatTestEntryCard];

    // 充电高级入口
    [self setupMoreCard];
    
    // 软件设置入口（放最底下）
    [self setupSoftwareSettingsEntryCard];

    // 演示模式标签
    [self setupMockBanner];
}

- (void)setupControlCard {
    self.controlCard = [[CLGlassCard alloc] init];
    self.controlCard.viewController = self;
    // 三态主开关（limit-only spec B2/D2）：关闭 / 完整控制 / 仅限流。
    // 行值显示当前模式，点按弹出模式选择——一个控件表达全部语义。
    [self.controlCard addRowWithIcon:@"bolt.fill" title:CLL(@"启用") value:[self operationModeText] color:[UIColor systemGreenColor]];
    UIView *modeRow = self.controlCard.contentStack.arrangedSubviews.lastObject;
    UITapGestureRecognizer *modeTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(presentOperationModePicker)];
    [modeRow addGestureRecognizer:modeTap];
    modeRow.userInteractionEnabled = YES;
    [self.mainStack addArrangedSubview:self.controlCard];

    [self setupLimitOnlyBanner];
    [self setupLimitOnlyCard];
}

// 仅限流常驻状态条（spec B5）：模式生效期间常驻，明示「其他控制已关、daemon 未运行」
- (void)setupLimitOnlyBanner {
    UIView *banner = [[UIView alloc] init];
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    banner.backgroundColor = [[UIColor systemIndigoColor] colorWithAlphaComponent:0.14];
    banner.layer.cornerRadius = 12;
    banner.hidden = YES;

    UIImageView *icon = [[UIImageView alloc] init];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = [UIColor systemIndigoColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIFontWeightSemibold];
    icon.image = CLSymbolImage(@"tortoise.fill", config);

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:13];
    label.textColor = [UIColor labelColor];
    label.numberOfLines = 0;
    label.text = CLL(@"仅限流模式 · 守护进程未运行\n电量上限由系统负责（优化充电 / 80% 限制）");

    [banner addSubview:icon];
    [banner addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:12],
        [icon.centerYAnchor constraintEqualToAnchor:banner.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:18],
        [icon.heightAnchor constraintEqualToConstant:18],
        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
        [label.topAnchor constraintEqualToAnchor:banner.topAnchor constant:11],
        [label.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-11],
        [label.trailingAnchor constraintLessThanOrEqualToAnchor:banner.trailingAnchor constant:-12],
    ]];
    self.limitOnlyBanner = banner;
    [self.mainStack addArrangedSubview:banner];
}

// 仅限流卡片（spec B5 + limit-only-idle-thermal-level）：两个分时段档位选择 + 当前生效 +
// 会话状态 + 生效验证——全部零 daemon 依赖。档位通道与「完整控制」的热模拟卡是同一个
// thermalSimulationMode，分时段语义一致；主页横向空间有限，行名精简并去掉副标题。
- (void)setupLimitOnlyCard {
    self.limitOnlyCard = [[CLGlassCard alloc] init];
    self.limitOnlyCard.viewController = self;
    // 卡内不放 section header：主页其他参数卡（电池信息 / 适配器 / 电源路径 / 各入口卡）
    // 都不带卡内标题带，分组标签只以卡外普通标签的形式存在。这张卡直接以参数行开头，
    // 与它们同一套缩进、行高和分隔线；跨模式引用由「充电高级」页的置灰提示承接。
    [self.limitOnlyCard addRowWithIcon:@"thermometer.sun.fill"
                                 title:CLL(@"充电档位")
                                 value:[self limitOnlyLevelText]
                                 color:[UIColor systemOrangeColor]];
    UIView *chargeRow = self.limitOnlyCard.contentStack.arrangedSubviews.lastObject;
    UITapGestureRecognizer *chargeTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(presentLimitOnlyChargeLevelPicker)];
    [chargeRow addGestureRecognizer:chargeTap];
    chargeRow.userInteractionEnabled = YES;

    [self.limitOnlyCard addSeparator];
    [self.limitOnlyCard addRowWithIcon:@"flame.fill"
                                 title:CLL(@"平时档位")
                                 value:[self limitOnlyIdleLevelText]
                                 color:[UIColor systemOrangeColor]];
    UIView *idleRow = self.limitOnlyCard.contentStack.arrangedSubviews.lastObject;
    UITapGestureRecognizer *idleTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(presentLimitOnlyIdleLevelPicker)];
    [idleRow addGestureRecognizer:idleTap];
    idleRow.userInteractionEnabled = YES;

    [self.limitOnlyCard addSeparator];
    // 「当前生效」只读状态行：与 tweak 会话同一处裁决，App 不推导第二套真相
    [self.limitOnlyCard addRowWithIcon:@"dot.radiowaves.left.and.right"
                                 title:CLL(@"当前生效")
                                 value:[self limitOnlyActiveScopeText]
                                 color:[UIColor systemTealColor]];
    [self.limitOnlyCard addSeparator];
    [self.limitOnlyCard addRowWithIcon:@"bolt.horizontal.circle" title:CLL(@"会话状态") value:@"--" color:[UIColor systemBlueColor]];
    [self.limitOnlyCard addSeparator];
    [self.limitOnlyCard addRowWithIcon:@"checkmark.seal" title:CLL(@"生效验证") value:CLL(@"未知") color:[UIColor systemGreenColor]];
    // 验证失败态点按"生效验证"行重试（fix-thermal-limit-live-loop D4；集成审查修复：
    // 挂整卡会与档位行的档位选择器手势嵌套）
    UIView *verifyRow = self.limitOnlyCard.contentStack.arrangedSubviews.lastObject;
    UITapGestureRecognizer *verifyTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(limitOnlyCardTapped)];
    [verifyRow addGestureRecognizer:verifyTap];
    verifyRow.userInteractionEnabled = YES;
    // 通道说明 tip：两行档位是同一个通道分时段使用，不是两个可叠加的功能。
    // 走 addNoteRowWithText 而不是裸 UILabel 进 contentStack——否则说明首行紧贴上方
    // 分隔线、末行直接顶到卡片下边缘；说明行左缘与行名对齐，卡内文字左缘才一致。
    [self.limitOnlyCard addNoteRowWithText:CLL(@"充电档位与平时档位共用同一个温度模拟通道：插电充电时用前者，其余时间用后者，不会同时生效。")];
    // 巨魔形态口径（spec B6 / D4）：无注入执行端，沿用充电限流既有提示
    if (getJBType_C() == 8 /* JBTYPE_TROLLSTORE */) {
        [self.limitOnlyCard addNoteRowWithText:CLL(@"巨魔环境无执行端：档位仅写入系统偏好，是否生效由系统决定")];
    }
    self.limitOnlyCard.hidden = YES;
    [self.mainStack addArrangedSubview:self.limitOnlyCard];
}

- (NSString *)operationModeText {
    switch ([CLBatteryManager shared].operationMode) {
        case CLOperationModeLimitOnly: return CLL(@"仅限流");
        case CLOperationModeFullControl: return CLL(@"完整控制");
        default: return CLL(@"关闭");
    }
}

// 档位名查表（off 是合法值：该时段不施加热模拟，如实显示「关闭」而不是偷偷改成中度）
- (NSString *)limitOnlyModeText:(NSString *)level fallback:(NSString *)fallback {
    NSString *value = level.length > 0 ? level : fallback;
    NSDictionary *map = @{@"off": CLL(@"关闭"),
                          @"nominal": CLL(@"正常"),
                          @"light": CLL(@"轻度"),
                          @"moderate": CLL(@"中度"),
                          @"heavy": CLL(@"重度")};
    return map[value] ?: value;
}

- (NSString *)limitOnlyLevelText {
    return [self limitOnlyModeText:[CLBatteryManager shared].limitOnlyLevel fallback:@"moderate"];
}

- (NSString *)limitOnlyIdleLevelText {
    return [self limitOnlyModeText:[CLBatteryManager shared].limitOnlyIdleLevel fallback:@"off"];
}

// 「当前生效」行：只陈述 tweak 会话裁决的事实，不推导第二套真相。
// 两侧档位皆关时显示未开启——这是合法状态（用户主动把两个时段都关了）。
- (NSString *)limitOnlyActiveScopeText {
    CLBatteryManager *manager = [CLBatteryManager shared];
    switch (manager.limitOnlyActiveScope) {
        case CLLimitOnlyScopeCharging:
            return [NSString stringWithFormat:@"%@ · %@", CLL(@"充电档位"), [self limitOnlyLevelText]];
        case CLLimitOnlyScopeIdle:
            return [NSString stringWithFormat:@"%@ · %@", CLL(@"平时档位"), [self limitOnlyIdleLevelText]];
        case CLLimitOnlyScopeOff:
            return CLL(@"未开启");
    }
}

- (void)presentOperationModePicker {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"运行模式")
        message:CLL(@"完整控制：守护进程常驻，全部功能。\n仅限流：守护进程不运行，只保留充电限流，电量上限交给系统（优化充电 / 80% 限制）。\n关闭：停止一切控制并还原系统状态。")
        preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    NSArray *titles = @[CLL(@"关闭"), CLL(@"完整控制"), CLL(@"仅限流")];
    NSArray *values = @[@(CLOperationModeOff), @(CLOperationModeFullControl), @(CLOperationModeLimitOnly)];
    for (NSInteger i = 0; i < titles.count; i++) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:titles[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            [weakSelf switchToOperationMode:(CLOperationMode)[values[i] integerValue]];
        }];
        [alert addAction:action];
    }
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 两个分时段档位选择器（limit-only-idle-thermal-level）：同一套五档，各写自己那一档，
// 另一档的值不被本次操作改变。off 真的落到 off——不再被归一化成中度。
- (void)presentLimitOnlyChargeLevelPicker {
    [self presentLimitOnlyLevelPickerForScope:CLLimitOnlyScopeCharging];
}

- (void)presentLimitOnlyIdleLevelPicker {
    [self presentLimitOnlyLevelPickerForScope:CLLimitOnlyScopeIdle];
}

- (void)presentLimitOnlyLevelPickerForScope:(CLLimitOnlyActiveScope)scope {
    BOOL charging = (scope == CLLimitOnlyScopeCharging);
    NSString *title = charging ? CLL(@"充电档位") : CLL(@"平时档位");
    NSString *message = charging ? CLL(@"插电充电时生效\n档位越高，充电电流越小")
                                 : CLL(@"未插电或未充电时生效\n档位越高，性能越低，发热越少");
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    NSArray *modes = @[CLL(@"关闭"), CLL(@"正常"), CLL(@"轻度"), CLL(@"中度"), CLL(@"重度")];
    NSArray *modeValues = @[@"off", @"nominal", @"light", @"moderate", @"heavy"];
    CLBatteryManager *manager = [CLBatteryManager shared];
    __weak typeof(self) weakSelf = self;
    for (NSInteger i = 0; i < modes.count; i++) {
        NSString *mode = modeValues[i];
        UIAlertAction *action = [UIAlertAction actionWithTitle:modes[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull a) {
            [manager applyLimitOnlyLevelsWithChargeMode:charging ? mode : manager.limitOnlyLevel
                                                idleMode:charging ? manager.limitOnlyIdleLevel : mode
                                              completion:^(BOOL success) {
                if (!success) {
                    [weakSelf showModeSwitchFailureAlert]; // 写入失败必须可见，不把旧值当新值
                    return;
                }
                [weakSelf updateLimitOnlyRows];
            }];
        }];
        [alert addAction:action];
    }
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)switchToOperationMode:(CLOperationMode)mode {
    __weak typeof(self) weakSelf = self;
    [[CLBatteryManager shared] switchToMode:mode completion:^(BOOL success) {
        [weakSelf updateCardValue:weakSelf.controlCard title:CLL(@"启用") value:[weakSelf operationModeText]];
        [weakSelf applyLimitOnlyUIGating];
        if (!success) {
            [weakSelf showModeSwitchFailureAlert];
        }
    }];
}

// 切换失败必须可见（fix-limit-only-restart-state M1）：一次性 CLI/daemon 写入失败不再静默
- (void)showModeSwitchFailureAlert {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"切换失败")
                                                                  message:CLL(@"充电限流配置未能写入，请确认越狱环境与守护进程权限后重试")
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 仅限流门控（spec B5）：状态条与限流卡片仅此模式可见；daemon 依赖卡片置灰禁用
- (void)applyLimitOnlyUIGating {
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL limitOnly = (manager.operationMode == CLOperationModeLimitOnly);
    self.limitOnlyBanner.hidden = !limitOnly;
    self.limitOnlyCard.hidden = !limitOnly;
    NSArray *gatedCards = @[self.limitCard ?: [NSNull null],
                            self.tempCard ?: [NSNull null],
                            self.powerPathCard ?: [NSNull null]];
    for (id card in gatedCards) {
        if (card == [NSNull null]) continue;
        ((CLGlassCard *)card).alpha = limitOnly ? 0.35 : 1.0;
        ((CLGlassCard *)card).userInteractionEnabled = !limitOnly;
    }
    self.systemControlHintView.hidden = limitOnly ? YES : self.systemControlHintView.hidden;
    if (limitOnly) {
        [manager refreshDirectSessionState];
        [self updateLimitOnlyRows];
    }
}

- (void)updateLimitOnlyRows {
    CLBatteryManager *manager = [CLBatteryManager shared];
    // 会话状态：按当前生效时段如实表述。limit-only-idle-thermal-level 起未插电也可能有
    // 生效中的档位（平时档位），"未插电 · 限流已解除"不再恒真。
    // 三个分支直接读 limitOnlyActiveScope——该枚举本身就编码了"插电 && 正在充电"，
    // 不再另判 directPlugConnected，避免出现第二套生效方真相。
    // 注意 scope=Off 只说"当前时段不施加热模拟"，不等于两个档位都关了：插电充电时
    // 充电时档位为关即 Off（平时档位是什么都不影响当前时刻），未插电时平时档位为关
    // 即 Off（充电时档位是什么都不影响）。写成"两个档位均已关闭"在出厂缺省态
    // （充电时=中度、平时=关闭、未插电）就会和档位行自相矛盾，因此必须按时段点名。
    NSString *session;
    if (manager.limitOnlyActiveScope == CLLimitOnlyScopeCharging) {
        switch (manager.limitOnlyVerifyState) {
            case CLLimitOnlyVerifyApplied:
                session = CLL(@"已插电充电 · 充电档位生效中");
                break;
            case CLLimitOnlyVerifyFailed:
                session = CLL(@"已插电充电 · 验证失败，点按重试");
                break;
            default: // Unknown / Verifying：已下发待生效或验证窗口内
                session = CLL(@"已插电充电 · 生效验证中");
                break;
        }
    } else if (manager.limitOnlyActiveScope == CLLimitOnlyScopeIdle) {
        // 未插电，或插线但系统暂停充电：生效方是平时档位
        switch (manager.limitOnlyVerifyState) {
            case CLLimitOnlyVerifyApplied:
                session = CLL(@"未充电 · 平时档位生效中");
                break;
            case CLLimitOnlyVerifyFailed:
                session = CLL(@"未充电 · 验证失败，点按重试");
                break;
            default:
                session = CLL(@"未充电 · 生效验证中");
                break;
        }
    } else if ([manager limitOnlyChargingPeriodApplies]) {
        // 插电充电中，但充电时档位为关：当前时段不施加热模拟。不说"两个档位均已关闭"——
        // 平时档位可能仍配着值，只是此刻用不上。
        session = CLL(@"已插电充电 · 充电档位已关闭");
    } else {
        // 未插电，或插线但系统暂停充电（优化充电 / 80% 限制 / 已充满）：生效方是平时档位，
        // 而它为关。不说"两个档位均已关闭"——充电时档位可能仍配着值，插上电就会生效。
        // 判据必须与 limitOnlyActiveScope 同源（limitOnlyChargingPeriodApplies）：
        // 只用 directPlugConnected 会把"插线未充电"错判成充电时段，于是这句话变成假话
        // （第 4 轮验收 A8 的根因，出厂缺省态正好落入该组合）。
        session = CLL(@"未充电 · 平时档位已关闭");
    }
    [self updateCardValue:self.limitOnlyCard title:CLL(@"会话状态") value:session];
    // 生效验证（D4 三态 + D3 污染标注——外部模拟在场时读数只作"可能"参考）。
    // Bug B1 的"未插电没有待生效对象"经 limit-only-idle-thermal-level 修订：判据从
    // "是否插电"改为"当前时段是否有档位"——平时档位非关闭时未插电同样要验证。
    NSString *verifyText;
    if (manager.limitOnlyActiveScope == CLLimitOnlyScopeOff) {
        verifyText = CLL(@"未验证");
    } else {
        switch (manager.limitOnlyVerifyState) {
            case CLLimitOnlyVerifyApplied: verifyText = CLL(@"已生效"); break;
            case CLLimitOnlyVerifyFailed: verifyText = CLL(@"验证失败"); break;
            case CLLimitOnlyVerifyVerifying: verifyText = CLL(@"验证中"); break;
            default: verifyText = CLL(@"未验证"); break;
        }
    }
    if (manager.externalSimulationSource != nil) {
        verifyText = [verifyText stringByAppendingString:CLL(@"（可能受外部模拟污染）")];
    }
    [self updateCardValue:self.limitOnlyCard title:CLL(@"生效验证") value:verifyText];
    [self updateCardValue:self.limitOnlyCard title:CLL(@"充电档位") value:[self limitOnlyLevelText]];
    [self updateCardValue:self.limitOnlyCard title:CLL(@"平时档位") value:[self limitOnlyIdleLevelText]];
    [self updateCardValue:self.limitOnlyCard title:CLL(@"当前生效") value:[self limitOnlyActiveScopeText]];
}

// 验证失败态点按卡片 → 重新下发两个档位（重开验证窗口）。
- (void)limitOnlyCardTapped {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if (manager.operationMode != CLOperationModeLimitOnly) return;
    if (manager.limitOnlyVerifyState != CLLimitOnlyVerifyFailed) return;
    [manager applyLimitOnlyLevelsWithChargeMode:manager.limitOnlyLevel
                                       idleMode:manager.limitOnlyIdleLevel
                                     completion:nil];
}

// 系统优化充电残留提示条：优化充电被留在"临时停用"且无本工具协调会话时显示，
// 点按后一键还原。不做静默自动恢复（用户已确认提示式处理）。
- (void)setupSmartChargeRestoreBanner {
    UIView *banner = [[UIView alloc] init];
    banner.translatesAutoresizingMaskIntoConstraints = NO;
    banner.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.14];
    banner.layer.cornerRadius = 12;
    banner.hidden = YES;
    banner.alpha = 0;

    UIImageView *icon = [[UIImageView alloc] init];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = [UIColor systemOrangeColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIFontWeightSemibold];
    icon.image = CLSymbolImage(@"exclamationmark.arrow.circlepath", config);

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:13];
    label.textColor = [UIColor labelColor];
    label.numberOfLines = 0;
    label.text = CLL(@"系统优化充电处于异常临时停用状态，可能无法使用系统的充电限制");

    UILabel *actionLabel = [[UILabel alloc] init];
    actionLabel.translatesAutoresizingMaskIntoConstraints = NO;
    actionLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    actionLabel.textColor = [UIColor systemOrangeColor];
    actionLabel.text = CLL(@"还原");

    [banner addSubview:icon];
    [banner addSubview:label];
    [banner addSubview:actionLabel];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:12],
        [icon.topAnchor constraintGreaterThanOrEqualToAnchor:banner.topAnchor constant:12],
        [icon.widthAnchor constraintEqualToConstant:18],
        [icon.heightAnchor constraintEqualToConstant:18],

        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
        [label.topAnchor constraintEqualToAnchor:banner.topAnchor constant:11],
        [label.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-11],

        [actionLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:label.trailingAnchor constant:8],
        [actionLabel.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-12],
        [actionLabel.centerYAnchor constraintEqualToAnchor:label.centerYAnchor]
    ]];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(smartChargeRestoreBannerTapped)];
    [banner addGestureRecognizer:tap];

    [self.mainStack addArrangedSubview:banner];
    self.smartChargeRestoreBanner = banner;
}

- (void)updateSmartChargeRestoreBannerVisibilityForManager:(CLBatteryManager *)manager {
    UIView *banner = self.smartChargeRestoreBanner;
    if (!banner) {
        return;
    }
    BOOL residue = (manager.smartChargeStatus == 3 && !manager.smartChargeManagedByDaemon);
    if (banner.hidden == !residue) {
        return;
    }
    [UIView animateWithDuration:0.25 animations:^{
        banner.hidden = !residue;
        banner.alpha = residue ? 1.0 : 0.0;
    }];
}

- (void)smartChargeRestoreBannerTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"还原系统优化充电")
                                                                  message:CLL(@"检测到系统优化充电处于异常临时停用状态（可能由本工具异常退出残留）。将清除残留状态并恢复系统优化充电，是否继续？")
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"还原") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        [[CLAPIClient shared] restoreSmartChargeWithCompletion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSDictionary *data = [response[@"data"] isKindOfClass:[NSDictionary class]] ? response[@"data"] : @{};
                NSInteger afterStatus = [data[@"after_status"] integerValue];
                BOOL ok = (error == nil && [response[@"status"] integerValue] == 0 && (afterStatus == 1 || afterStatus == 2));
                NSString *title = ok ? CLL(@"还原成功") : CLL(@"还原失败");
                NSString *message;
                if (ok) {
                    message = CLL(@"系统优化充电已恢复。若系统设置中的选项仍异常，请重启设备后再试。");
                } else if (error == nil && [response[@"status"] integerValue] == 0) {
                    message = CLL(@"还原命令已执行，但系统优化充电状态未变化，请重启设备后再试。");
                } else {
                    message = [NSString stringWithFormat:CLL(@"操作失败：%@"), error.localizedFailureReason ?: error.localizedDescription ?: CLL(@"无法连接守护进程")];
                }
                UIAlertController *resultAlert = [UIAlertController alertControllerWithTitle:title
                                                                                     message:message
                                                                              preferredStyle:UIAlertControllerStyleAlert];
                [resultAlert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:resultAlert animated:YES completion:nil];
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setupSystemControlHintFloating {
    UIView *hint = [[UIView alloc] init];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    hint.backgroundColor = [[UIColor secondarySystemBackgroundColor] colorWithAlphaComponent:0.96];
    hint.layer.cornerRadius = 10;
    hint.layer.borderWidth = 1.0 / UIScreen.mainScreen.scale;
    hint.layer.borderColor = [[UIColor separatorColor] colorWithAlphaComponent:0.55].CGColor;
    hint.layer.shadowColor = [UIColor blackColor].CGColor;
    hint.layer.shadowOpacity = 0.12;
    hint.layer.shadowRadius = 8;
    hint.layer.shadowOffset = CGSizeMake(0, 3);
    hint.userInteractionEnabled = NO;
    hint.hidden = YES;
    hint.alpha = 0;

    UIImageView *icon = [[UIImageView alloc] init];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = [UIColor systemBlueColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    icon.image = CLSymbolImage(@"info.circle.fill", config);

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    label.textColor = [UIColor labelColor];
    label.numberOfLines = 0;
    label.text = CLL(@"已切换为系统电量控制，温度控制仍生效");

    [hint addSubview:icon];
    [hint addSubview:label];
    [NSLayoutConstraint activateConstraints:@[
        [icon.leadingAnchor constraintEqualToAnchor:hint.leadingAnchor constant:12],
        [icon.centerYAnchor constraintEqualToAnchor:label.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:16],
        [icon.heightAnchor constraintEqualToConstant:16],

        [label.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:8],
        [label.trailingAnchor constraintEqualToAnchor:hint.trailingAnchor constant:-12],
        [label.topAnchor constraintEqualToAnchor:hint.topAnchor constant:10],
        [label.bottomAnchor constraintEqualToAnchor:hint.bottomAnchor constant:-10]
    ]];

    UIView *container = self.contentContainerView ?: self.view;
    [container addSubview:hint];
    UILayoutGuide *betweenGuide = [[UILayoutGuide alloc] init];
    [container addLayoutGuide:betweenGuide];
    [NSLayoutConstraint activateConstraints:@[
        [betweenGuide.topAnchor constraintEqualToAnchor:self.controlCard.bottomAnchor],
        [betweenGuide.bottomAnchor constraintEqualToAnchor:self.limitCard.topAnchor],

        [hint.centerXAnchor constraintEqualToAnchor:self.mainStack.centerXAnchor],
        [hint.centerYAnchor constraintEqualToAnchor:betweenGuide.centerYAnchor],
        [hint.widthAnchor constraintLessThanOrEqualToAnchor:self.mainStack.widthAnchor constant:-24],
        [hint.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.mainStack.leadingAnchor constant:12],
        [hint.trailingAnchor constraintLessThanOrEqualToAnchor:self.mainStack.trailingAnchor constant:-12]
    ]];
    self.systemControlHintView = hint;
    self.systemControlHintLabel = label;
}

- (void)setupLimitCard {
    self.limitCard = [[CLGlassCard alloc] init];
    self.limitCard.viewController = self;

    // 语言切换等触发重建时，旧按钮已随旧视图移除；
    // 若不先清空，attach 的防重 guard 会误判为“已存在”而早退，导致新行上按钮丢失。
    self.chargeAbovePresetButton = nil;
    self.setChargeAboveCurrentButton = nil;

    __weak typeof(self) weakSelf = self;

    // 停止充电滑块 - 保存引用以便更新
    self.chargeAboveRow = [self.limitCard addSliderRowWithTitle:CLL(@"停止充电 (电量 ≥)") value:self.chargeAbove minValue:15 maxValue:100 color:[UIColor systemGreenColor] tag:201 onChange:^(NSInteger value) {
        NSInteger adjustedAbove = value;
        NSInteger belowValue = weakSelf.chargeBelow;
        UISlider *belowSlider = [weakSelf sliderForTag:200];
        if (belowSlider) {
            belowValue = (NSInteger)roundf(belowSlider.value);
        }
        weakSelf.chargeAbove = adjustedAbove;
        weakSelf.batteryStatus.chargeAbove = adjustedAbove;
        [CLBatteryManager shared].chargeAbove = adjustedAbove;
        [weakSelf updateSystemControlHintForChargeAbove:adjustedAbove];
    } onLiveChange:^(NSInteger value) {
        // 实时更新电池图标上的标记线
        NSInteger adjustedValue = value;
        NSInteger belowValue = weakSelf.chargeBelow;
        UISlider *belowSlider = [weakSelf sliderForTag:200];
        if (belowSlider) {
            belowValue = (NSInteger)roundf(belowSlider.value);
        }
        weakSelf.batteryStatus.chargeAbove = adjustedValue;
        [weakSelf updateSystemControlHintForChargeAbove:adjustedValue];
    }];
    [self attachSetCurrentButtonToChargeAboveRow];

    // 保存分隔线引用
    self.chargeBelowSeparator = [self.limitCard addSeparator];
    
    // 开始充电滑块 - 保存引用以便隐藏
    self.chargeBelowRow = [self.limitCard addSliderRowWithTitle:CLL(@"开始充电 (电量 ≤)") value:self.chargeBelow minValue:10 maxValue:95 color:[UIColor systemBlueColor] tag:200 onChange:^(NSInteger value) {
        weakSelf.chargeBelow = value;
        weakSelf.batteryStatus.chargeBelow = value;
        [CLBatteryManager shared].chargeBelow = value;
    } onLiveChange:^(NSInteger value) {
        // 实时更新电池图标上的标记线
        weakSelf.batteryStatus.chargeBelow = value;
    }];
    
    [self.mainStack addArrangedSubview:self.limitCard];
    
    // 默认模式是插电即充，隐藏开始充电选项
    self.chargeBelowRow.hidden = YES;
    self.chargeBelowRow.alpha = 0;
    self.chargeBelowSeparator.hidden = YES;
    self.chargeBelowSeparator.alpha = 0;
}

- (void)attachSetCurrentButtonToChargeAboveRow {
    if (!self.chargeAboveRow || self.setChargeAboveCurrentButton || self.chargeAbovePresetButton) {
        return;
    }

    UILabel *valueLabel = (UILabel *)[self.chargeAboveRow viewWithTag:(201 + 10000)];
    if (![valueLabel isKindOfClass:[UILabel class]]) {
        return;
    }

    UILabel *titleLabel = nil;
    for (UIView *subview in self.chargeAboveRow.subviews) {
        if ([subview isKindOfClass:[UILabel class]] && subview != valueLabel) {
            titleLabel = (UILabel *)subview;
            break;
        }
    }

    UIButton *presetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    presetButton.translatesAutoresizingMaskIntoConstraints = NO;
    presetButton.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    presetButton.titleLabel.adjustsFontSizeToFitWidth = YES;
    presetButton.titleLabel.minimumScaleFactor = 0.85;
    presetButton.semanticContentAttribute = UISemanticContentAttributeForceLeftToRight;
    presetButton.contentEdgeInsets = UIEdgeInsetsMake(4, 10, 4, 10);
    presetButton.layer.cornerRadius = 11;
    if (@available(iOS 13.0, *)) {
        presetButton.layer.cornerCurve = kCACornerCurveContinuous;
    }
    [presetButton setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [presetButton setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [presetButton addTarget:self action:@selector(chargeAbovePresetTapped) forControlEvents:UIControlEventTouchUpInside];
    presetButton.accessibilityLabel = CLL(@"预设");
    [self applyPressEffectToControl:presetButton];
    UILongPressGestureRecognizer *longPress = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(chargeAbovePresetLongPressed:)];
    longPress.minimumPressDuration = 0.45;
    longPress.cancelsTouchesInView = YES;
    [presetButton addGestureRecognizer:longPress];
    [self.chargeAboveRow addSubview:presetButton];

    UIButton *button = [UIButton buttonWithType:UIButtonTypeSystem];
    button.translatesAutoresizingMaskIntoConstraints = NO;
    [button setTitle:CLL(@"设为当前") forState:UIControlStateNormal];
    button.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    button.titleLabel.adjustsFontSizeToFitWidth = YES;
    button.titleLabel.minimumScaleFactor = 0.85;
    button.tintColor = [UIColor systemGreenColor];
    button.backgroundColor = [[UIColor systemGreenColor] colorWithAlphaComponent:0.16];
    button.contentEdgeInsets = UIEdgeInsetsMake(4, 10, 4, 10);
    button.layer.cornerRadius = 11;
    if (@available(iOS 13.0, *)) {
        button.layer.cornerCurve = kCACornerCurveContinuous;
    }
    [button setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [button addTarget:self action:@selector(setChargeAboveToCurrentTapped) forControlEvents:UIControlEventTouchUpInside];
    button.accessibilityLabel = CLL(@"设为当前");
    [self applyPressEffectToControl:button];
    [self.chargeAboveRow addSubview:button];

    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [button.trailingAnchor constraintEqualToAnchor:valueLabel.leadingAnchor constant:-8],
        [button.centerYAnchor constraintEqualToAnchor:valueLabel.centerYAnchor],
        [button.heightAnchor constraintGreaterThanOrEqualToConstant:22],
        [presetButton.trailingAnchor constraintEqualToAnchor:button.leadingAnchor constant:-8],
        [presetButton.centerYAnchor constraintEqualToAnchor:button.centerYAnchor],
        [presetButton.heightAnchor constraintGreaterThanOrEqualToConstant:22]
    ]];
    if (titleLabel) {
        [constraints addObject:[presetButton.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:12]];
    }
    [NSLayoutConstraint activateConstraints:constraints];

    self.chargeAbovePresetButton = presetButton;
    self.setChargeAboveCurrentButton = button;
    [self updateChargeAbovePresetButtonAppearance];
    [self updateSetChargeAboveCurrentButtonState];
}

- (void)updateChargeAbovePresetButtonAppearance {
    if (!self.chargeAbovePresetButton) {
        return;
    }

    NSInteger presetValue = CLStoredStopChargePresetValue();
    NSString *title = CLStopChargePresetButtonTitle(presetValue);
    UIColor *tintColor = CLStopChargePresetAccentColor();
    self.chargeAbovePresetButton.tintColor = tintColor;
    self.chargeAbovePresetButton.backgroundColor = [tintColor colorWithAlphaComponent:(presetValue > 0 ? 0.18 : 0.12)];
    [self.chargeAbovePresetButton setImage:nil forState:UIControlStateNormal];
    [self.chargeAbovePresetButton setTitle:title forState:UIControlStateNormal];
    self.chargeAbovePresetButton.accessibilityLabel = (presetValue > 0)
        ? [NSString stringWithFormat:@"%@ %@", CLL(@"预设"), CLStopChargePresetSettingsText(presetValue)]
        : CLL(@"预设");
}

- (void)updateSetChargeAboveCurrentButtonState {
    if (!self.setChargeAboveCurrentButton) {
        return;
    }
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL enabled = manager.batteryInstalled && manager.currentCapacity > 0;
    self.setChargeAboveCurrentButton.enabled = enabled;
    self.setChargeAboveCurrentButton.alpha = enabled ? 1.0 : 0.45;
}

- (void)applyChargeAboveValue:(NSInteger)value emitFeedback:(BOOL)emitFeedback {
    self.chargeAbove = value;
    self.batteryStatus.chargeAbove = value;
    [CLBatteryManager shared].chargeAbove = value;

    [self updateSliderValue:self.chargeAboveRow value:value];
    [self updateSliderLabel:self.chargeAboveRow value:value suffix:@"%"];
    [self updateSystemControlHintForChargeAbove:value];

    if (emitFeedback) {
        if (@available(iOS 10.0, *)) {
            UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
            [feedback impactOccurred];
        }
    }
}

- (void)saveChargeAbovePresetValue:(NSInteger)value {
    CLStoreStopChargePresetValue(value);
    [self updateChargeAbovePresetButtonAppearance];
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
}

- (void)presentChargeAbovePresetEditor {
    NSInteger currentPreset = CLStoredStopChargePresetValue();
    NSInteger suggestedValue = currentPreset > 0 ? currentPreset : self.chargeAbove;
    __weak typeof(self) weakSelf = self;
    CLPresentStopChargePresetEditor(self,
                                    currentPreset,
                                    suggestedValue,
                                    ^(NSInteger value) {
        [weakSelf saveChargeAbovePresetValue:value];
    }, ^{
        CLStoreStopChargePresetValue(0);
        [weakSelf updateChargeAbovePresetButtonAppearance];
    });
}

- (void)chargeAbovePresetTapped {
    NSInteger presetValue = CLStoredStopChargePresetValue();
    if (presetValue <= 0) {
        [self presentChargeAbovePresetEditor];
        return;
    }

    UISlider *slider = [self sliderForTag:201];
    if (!slider) {
        return;
    }
    [self applyChargeAboveValue:presetValue emitFeedback:YES];
}

- (void)chargeAbovePresetLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) {
        return;
    }
    [self presentChargeAbovePresetEditor];
}

- (void)setChargeAboveToCurrentTapped {
    CLBatteryManager *manager = [CLBatteryManager shared];
    UISlider *slider = [self sliderForTag:201];
    if (!slider || !manager.batteryInstalled || manager.currentCapacity <= 0) {
        return;
    }

    NSInteger minValue = (NSInteger)roundf(slider.minimumValue);
    NSInteger maxValue = (NSInteger)roundf(slider.maximumValue);
    NSInteger clampedValue = MIN(MAX(manager.currentCapacity, minValue), maxValue);
    [self applyChargeAboveValue:clampedValue emitFeedback:YES];
}

- (void)setupTempCard {
    self.tempCard = [[CLGlassCard alloc] init];
    self.tempCard.viewController = self;
    
    __weak typeof(self) weakSelf = self;
    CLBatteryManager *manager = [CLBatteryManager shared];
    
    // 温度控制开关
    [self.tempCard addSwitchRowWithIcon:@"thermometer.sun" title:CLL(@"温度控制") isOn:manager.tempControlEnabled color:[UIColor systemOrangeColor] tag:250 onChange:^(BOOL isOn) {
        [CLBatteryManager shared].tempControlEnabled = isOn;
        [weakSelf updateTempControlVisibility:isOn];
        [weakSelf.view setNeedsLayout];
        [weakSelf.view layoutIfNeeded];
    }];
    
    self.tempSeparator1 = [self.tempCard addSeparator];
    
    // 高温停充 - 温度 ≥ X°C 时停止充电
    self.tempAboveRow = [self.tempCard addSliderRowWithTitle:CLL(@"高温停充 (温度 ≥)") value:self.chargeTempAbove minValue:30 maxValue:50 color:[UIColor systemRedColor] tag:252 suffix:@"°C" onChange:^(NSInteger value) {
        // 确保停充温度 > 恢复温度
        if (value <= weakSelf.chargeTempBelow) {
            value = weakSelf.chargeTempBelow + 1;
            [weakSelf updateSliderValue:weakSelf.tempAboveRow value:value];
            [weakSelf updateSliderLabel:weakSelf.tempAboveRow value:value suffix:@"°C"];
        }
        weakSelf.chargeTempAbove = value;
        [CLBatteryManager shared].chargeTempAbove = value;
    } onLiveChange:nil];
    
    self.tempSeparator2 = [self.tempCard addSeparator];
    
    // 降温恢复 - 温度 ≤ X°C 时恢复充电
    self.tempBelowRow = [self.tempCard addSliderRowWithTitle:CLL(@"降温恢复 (温度 ≤)") value:self.chargeTempBelow minValue:25 maxValue:49 color:[UIColor systemBlueColor] tag:251 suffix:@"°C" onChange:^(NSInteger value) {
        // 确保恢复温度 < 停充温度
        if (value >= weakSelf.chargeTempAbove) {
            value = weakSelf.chargeTempAbove - 1;
            [weakSelf updateSliderValue:weakSelf.tempBelowRow value:value];
            [weakSelf updateSliderLabel:weakSelf.tempBelowRow value:value suffix:@"°C"];
        }
        weakSelf.chargeTempBelow = value;
        [CLBatteryManager shared].chargeTempBelow = value;
    } onLiveChange:nil];
    
    [self.mainStack addArrangedSubview:self.tempCard];
    
    // 默认隐藏温度滑块（如果温度控制未开启）
    [self updateTempControlVisibility:manager.tempControlEnabled];
}

- (void)updateSliderLabel:(UIView *)row value:(NSInteger)value suffix:(NSString *)suffix {
    for (UIView *subview in row.subviews) {
        if ([subview isKindOfClass:[UILabel class]] && subview.tag >= 10000) {
            ((UILabel *)subview).text = [NSString stringWithFormat:@"%ld%@", (long)value, suffix];
            break;
        }
    }
}

- (void)updateTempControlVisibility:(BOOL)visible {
    self.tempControlsShouldBeVisible = visible;

    NSMutableArray<UIView *> *targets = [NSMutableArray array];
    if (self.tempAboveRow) [targets addObject:self.tempAboveRow];
    if (self.tempSeparator2) [targets addObject:self.tempSeparator2];
    if (self.tempBelowRow) [targets addObject:self.tempBelowRow];
    if (self.tempSeparator1) [targets addObject:self.tempSeparator1];
    if (targets.count == 0) {
        return;
    }

    for (UIView *v in targets) {
        [v.layer removeAllAnimations];
    }

    if (visible) {
        for (UIView *v in targets) {
            if (v.hidden) {
                v.alpha = 0.0;
            }
            v.hidden = NO;
        }
        [self.view layoutIfNeeded];
        [UIView animateWithDuration:0.2
                              delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            for (UIView *v in targets) {
                v.alpha = 1.0;
            }
            [self.mainStack layoutIfNeeded];
        } completion:nil];
    } else {
        [UIView animateWithDuration:0.2
                              delay:0
                            options:UIViewAnimationOptionBeginFromCurrentState
                         animations:^{
            for (UIView *v in targets) {
                v.alpha = 0.0;
            }
            [self.mainStack layoutIfNeeded];
        } completion:^(BOOL finished) {
            if (self.tempControlsShouldBeVisible) {
                return;
            }
            for (UIView *v in targets) {
                v.hidden = YES;
            }
        }];
    }
}

- (void)setupAdapterCard {
    self.adapterCard = [[CLGlassCard alloc] init];
    
    [self.adapterCard addRowWithIcon:@"powerplug.fill" title:CLL(@"适配器") value:CLL(@"未连接") color:[UIColor systemGreenColor]];
    [self.adapterCard addSeparator];
    [self.adapterCard addRowWithIcon:@"bolt.fill" title:CLL(@"输出功率") value:@"-- W" color:[UIColor systemGreenColor]];
    [self.adapterCard addSeparator];
    [self.adapterCard addRowWithIcon:@"bolt.batteryblock" title:CLL(@"输入电压") value:@"-- V" color:[UIColor systemPurpleColor]];
    
    [self.mainStack addArrangedSubview:self.adapterCard];
    self.chargeBelowSeparator.hidden = YES;
    self.chargeBelowSeparator.alpha = 0;
    self.batteryStatus.showLowMarker = NO;
}

- (void)setupPowerPathCard {
    self.powerPathCard = [[CLGlassCard alloc] init];

    [self.powerPathCard addRowWithIcon:@"point.topleft.down.curvedto.point.bottomright.up" title:CLL(@"供电状态") value:CLL(@"使用电池") color:[UIColor systemBlueColor]];
    [self.powerPathCard addSeparator];
    [self.powerPathCard addRowWithIcon:@"bolt.shield" title:CLL(@"充电命令") value:CLL(@"允许充电") color:[UIColor systemGreenColor]];
    [self.powerPathCard addSeparator];
    [self.powerPathCard addRowWithIcon:@"bolt.slash" title:CLL(@"系统停充抑制") value:CLL(@"未启用") color:[UIColor systemRedColor]];
    [self.powerPathCard addSeparator];
    [self.powerPathCard addRowWithIcon:@"battery.100.circle" title:CLL(@"系统优化充电") value:CLL(@"未知") color:[UIColor systemBlueColor]];
    self.powerPathHoldSectionSeparator = [self.powerPathCard addSeparator];
    [self.powerPathCard addRowWithIcon:@"timer" title:CLL(@"检查间隔") value:CLL(@"3 分钟") color:[UIColor systemIndigoColor]];
    self.powerPathHoldCheckIntervalRow = self.powerPathCard.contentStack.arrangedSubviews.lastObject;
    self.powerPathHoldRangeSeparator = [self.powerPathCard addSeparator];
    [self.powerPathCard addRowWithIcon:@"scope" title:CLL(@"保持范围") value:@"--" color:[UIColor systemIndigoColor]];
    self.powerPathHoldRangeRow = self.powerPathCard.contentStack.arrangedSubviews.lastObject;
    [self updatePowerPathHoldVisibilityForManager:[CLBatteryManager shared]];

    [self.mainStack addArrangedSubview:self.powerPathCard];
}

- (void)setupInfoCard {
    self.infoCard = [[CLGlassCard alloc] init];
    
    [self.infoCard addRowWithIcon:@"heart.fill" title:CLL(@"电池健康") value:@"100%" color:[UIColor systemPinkColor]];
    [self.infoCard addSeparator];
    [self.infoCard addRowWithIcon:@"thermometer" title:CLL(@"温度") value:@"25.0°C" color:[UIColor systemOrangeColor]];
    [self.infoCard addSeparator];
    [self.infoCard addRowWithIcon:@"flame.fill" title:CLL(@"高温模拟") value:@"--" color:[UIColor systemOrangeColor]];
    [self.infoCard addSeparator];
    [self.infoCard addRowWithIcon:@"bolt.horizontal" title:CLL(@"电流") value:@"0 mA" color:[UIColor systemPurpleColor]];
    [self.infoCard addSeparator];
    [self.infoCard addRowWithIcon:@"bolt.batteryblock" title:CLL(@"电压") value:@"0.00 V" color:[UIColor systemPurpleColor]];
    [self.infoCard addSeparator];
    [self.infoCard addRowWithIcon:@"arrow.triangle.2.circlepath" title:CLL(@"循环") value:@"0 次" color:[UIColor systemTealColor]];
    
    [self.mainStack addArrangedSubview:self.infoCard];
}

- (void)setupSoftwareSettingsEntryCard {
    self.softwareSettingsEntryCard = [[CLGlassCard alloc] init];
    
    UIControl *entry = [[UIControl alloc] init];
    entry.translatesAutoresizingMaskIntoConstraints = NO;
    entry.layer.cornerRadius = 12;
    entry.clipsToBounds = YES;
    entry.userInteractionEnabled = YES;
    entry.accessibilityTraits = UIAccessibilityTraitButton;
    [entry addTarget:self action:@selector(softwareSettingsTapped) forControlEvents:UIControlEventTouchUpInside];
    [self applyPressEffectToControl:entry];
    
    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    iconWrap.userInteractionEnabled = NO;
    iconWrap.backgroundColor = [[UIColor systemBlueColor] colorWithAlphaComponent:0.15];
    iconWrap.layer.cornerRadius = 18;
    [entry addSubview:iconWrap];
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *iconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    iconView.image = CLSymbolImage(@"gearshape.2.fill", iconConfig);
    iconView.tintColor = [UIColor systemBlueColor];
    [iconWrap addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.userInteractionEnabled = NO;
    titleLabel.text = CLL(@"软件设置");
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];
    
    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.userInteractionEnabled = NO;
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    subtitleLabel.numberOfLines = 2;
    self.softwareSettingsSubtitleLabel = subtitleLabel;
    [self updateSoftwareSettingsEntrySubtitle];
    
    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, subtitleLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 3;
    [entry addSubview:textStack];
    
    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *chevConfig = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    chevron.image = CLSymbolImage(@"chevron.right", chevConfig);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [entry addSubview:chevron];
    
    [NSLayoutConstraint activateConstraints:@[
        [entry.heightAnchor constraintEqualToConstant:76],
        [iconWrap.leadingAnchor constraintEqualToAnchor:entry.leadingAnchor constant:16],
        [iconWrap.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:36],
        [iconWrap.heightAnchor constraintEqualToConstant:36],
        [iconView.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [textStack.leadingAnchor constraintEqualToAnchor:iconWrap.trailingAnchor constant:12],
        [textStack.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-12],
        [chevron.trailingAnchor constraintEqualToAnchor:entry.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor]
    ]];
    
    [self.softwareSettingsEntryCard.contentStack addArrangedSubview:entry];
    [self.mainStack addArrangedSubview:self.softwareSettingsEntryCard];
}

- (NSString *)softwareSettingsSubtitleText {
    return CLL(@"刷新频率 / 语言 / 外观 / 配置");
}

- (void)updateSoftwareSettingsEntrySubtitle {
    if (!self.softwareSettingsSubtitleLabel) {
        return;
    }
    self.softwareSettingsSubtitleLabel.text = [self softwareSettingsSubtitleText];
    self.softwareSettingsSubtitleLabel.textColor = [UIColor secondaryLabelColor];
}

- (NSString *)historyEntrySubtitleText {
    return [CLBatteryManager shared].historyStatsEnabled ? CLL(@"5分钟/小时/天/月趋势图表") : CLL(@"统计已关闭，可查看已有记录");
}

- (void)updateHistoryEntrySubtitle {
    if (!self.historyEntrySubtitleLabel) {
        return;
    }
    self.historyEntrySubtitleLabel.text = [self historyEntrySubtitleText];
    self.historyEntrySubtitleLabel.textColor = [UIColor secondaryLabelColor];
}

- (void)setupHistoryEntryCard {
    self.historyEntryCard = [[CLGlassCard alloc] init];
    
    UIControl *entry = [[UIControl alloc] init];
    entry.translatesAutoresizingMaskIntoConstraints = NO;
    entry.layer.cornerRadius = 12;
    entry.clipsToBounds = YES;
    entry.userInteractionEnabled = YES;
    entry.accessibilityTraits = UIAccessibilityTraitButton;
    [entry addTarget:self action:@selector(historyTapped) forControlEvents:UIControlEventTouchUpInside];
    [self applyPressEffectToControl:entry];
    
    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    iconWrap.userInteractionEnabled = NO;
    iconWrap.backgroundColor = [[UIColor systemTealColor] colorWithAlphaComponent:0.15];
    iconWrap.layer.cornerRadius = 18;
    [entry addSubview:iconWrap];
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *iconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    iconView.image = CLSymbolImage(@"chart.line.uptrend.xyaxis", iconConfig);
    iconView.tintColor = [UIColor systemTealColor];
    [iconWrap addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.userInteractionEnabled = NO;
    titleLabel.text = CLL(@"历史统计");
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];
    
    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.userInteractionEnabled = NO;
    subtitleLabel.text = [self historyEntrySubtitleText];
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    subtitleLabel.numberOfLines = 2;
    self.historyEntrySubtitleLabel = subtitleLabel;
    
    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, subtitleLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 3;
    [entry addSubview:textStack];
    
    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *chevConfig = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    chevron.image = CLSymbolImage(@"chevron.right", chevConfig);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [entry addSubview:chevron];
    
    [NSLayoutConstraint activateConstraints:@[
        [entry.heightAnchor constraintEqualToConstant:76],
        [iconWrap.leadingAnchor constraintEqualToAnchor:entry.leadingAnchor constant:16],
        [iconWrap.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:36],
        [iconWrap.heightAnchor constraintEqualToConstant:36],
        [iconView.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [textStack.leadingAnchor constraintEqualToAnchor:iconWrap.trailingAnchor constant:12],
        [textStack.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-12],
        [chevron.trailingAnchor constraintEqualToAnchor:entry.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor]
    ]];
    
    [self.historyEntryCard.contentStack addArrangedSubview:entry];
    [self.mainStack addArrangedSubview:self.historyEntryCard];
}

- (void)setupCompatTestEntryCard {
    self.compatTestEntryCard = [[CLGlassCard alloc] init];

    UIControl *entry = [[UIControl alloc] init];
    entry.translatesAutoresizingMaskIntoConstraints = NO;
    entry.layer.cornerRadius = 12;
    entry.clipsToBounds = YES;
    entry.userInteractionEnabled = YES;
    entry.accessibilityTraits = UIAccessibilityTraitButton;
    [entry addTarget:self action:@selector(compatTestTapped) forControlEvents:UIControlEventTouchUpInside];
    [self applyPressEffectToControl:entry];

    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    iconWrap.userInteractionEnabled = NO;
    iconWrap.backgroundColor = [[UIColor systemIndigoColor] colorWithAlphaComponent:0.15];
    iconWrap.layer.cornerRadius = 18;
    [entry addSubview:iconWrap];

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *iconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    iconView.image = CLSymbolImage(@"stethoscope", iconConfig);
    iconView.tintColor = [UIColor systemIndigoColor];
    [iconWrap addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.userInteractionEnabled = NO;
    titleLabel.text = CLL(@"电池兼容性测试");
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.userInteractionEnabled = NO;
    subtitleLabel.text = CLL(@"一键检测停充 / 智能停充 / 禁流支持");
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    subtitleLabel.numberOfLines = 2;

    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, subtitleLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 3;
    [entry addSubview:textStack];

    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *chevConfig = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIImageSymbolWeightSemibold];
    chevron.image = CLSymbolImage(@"chevron.right", chevConfig);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [entry addSubview:chevron];

    [NSLayoutConstraint activateConstraints:@[
        [entry.heightAnchor constraintEqualToConstant:76],
        [iconWrap.leadingAnchor constraintEqualToAnchor:entry.leadingAnchor constant:16],
        [iconWrap.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:36],
        [iconWrap.heightAnchor constraintEqualToConstant:36],
        [iconView.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [textStack.leadingAnchor constraintEqualToAnchor:iconWrap.trailingAnchor constant:12],
        [textStack.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-12],
        [chevron.trailingAnchor constraintEqualToAnchor:entry.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor]
    ]];

    [self.compatTestEntryCard.contentStack addArrangedSubview:entry];
    [self.mainStack addArrangedSubview:self.compatTestEntryCard];
}

- (void)compatTestTapped {
    Class vcClass = NSClassFromString(@"CLBatteryCompatibilityTestViewController");
    if (vcClass) {
        UIViewController *vc = [[vcClass alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    }
}

- (NSString *)frequencyString:(NSInteger)freq {
    return CLFrequencyString(freq);
}

- (void)setupMoreCard {
    self.moreCard = [[CLGlassCard alloc] init];
    UIControl *entry = [[UIControl alloc] init];
    entry.translatesAutoresizingMaskIntoConstraints = NO;
    entry.layer.cornerRadius = 12;
    entry.clipsToBounds = YES;
    entry.userInteractionEnabled = YES;
    entry.accessibilityTraits = UIAccessibilityTraitButton;
    [entry addTarget:self action:@selector(advancedTapped) forControlEvents:UIControlEventTouchUpInside];
    [self applyPressEffectToControl:entry];
    
    UIView *iconWrap = [[UIView alloc] init];
    iconWrap.translatesAutoresizingMaskIntoConstraints = NO;
    iconWrap.userInteractionEnabled = NO;
    iconWrap.backgroundColor = [[UIColor systemOrangeColor] colorWithAlphaComponent:0.15];
    iconWrap.layer.cornerRadius = 18;
    [entry addSubview:iconWrap];
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *iconConfig = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIFontWeightSemibold];
    iconView.image = CLSymbolImage(@"slider.horizontal.3", iconConfig);
    iconView.tintColor = [UIColor systemOrangeColor];
    [iconWrap addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.userInteractionEnabled = NO;
    titleLabel.text = CLL(@"充电高级");
    titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor labelColor];
    
    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.userInteractionEnabled = NO;
    subtitleLabel.text = CLL(@"停充 / 限流 / 高温模拟");
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    
    UIStackView *textStack = [[UIStackView alloc] initWithArrangedSubviews:@[titleLabel, subtitleLabel]];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.userInteractionEnabled = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.spacing = 3;
    [entry addSubview:textStack];
    
    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.userInteractionEnabled = NO;
    UIImageSymbolConfiguration *chevConfig = [UIImageSymbolConfiguration configurationWithPointSize:14 weight:UIFontWeightSemibold];
    chevron.image = CLSymbolImage(@"chevron.right", chevConfig);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [entry addSubview:chevron];
    
    [NSLayoutConstraint activateConstraints:@[
        [entry.heightAnchor constraintEqualToConstant:76],
        [iconWrap.leadingAnchor constraintEqualToAnchor:entry.leadingAnchor constant:16],
        [iconWrap.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [iconWrap.widthAnchor constraintEqualToConstant:36],
        [iconWrap.heightAnchor constraintEqualToConstant:36],
        [iconView.centerXAnchor constraintEqualToAnchor:iconWrap.centerXAnchor],
        [iconView.centerYAnchor constraintEqualToAnchor:iconWrap.centerYAnchor],
        [textStack.leadingAnchor constraintEqualToAnchor:iconWrap.trailingAnchor constant:12],
        [textStack.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor],
        [textStack.trailingAnchor constraintLessThanOrEqualToAnchor:chevron.leadingAnchor constant:-12],
        [chevron.trailingAnchor constraintEqualToAnchor:entry.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:entry.centerYAnchor]
    ]];
    
    [self.moreCard.contentStack addArrangedSubview:entry];
    [self.mainStack addArrangedSubview:self.moreCard];
}

- (void)setupMockBanner {
#if CL_USE_MOCK_DATA
    UILabel *mockLabel = [[UILabel alloc] init];
    mockLabel.text = @"📱 演示模式 - 仅供界面测试";
    mockLabel.font = [UIFont systemFontOfSize:12];
    mockLabel.textColor = [UIColor secondaryLabelColor];
    mockLabel.textAlignment = NSTextAlignmentCenter;
    [self.mainStack addArrangedSubview:mockLabel];
#endif
}

#pragma mark - Slider Constraint

- (UISlider *)sliderForTag:(NSInteger)tag {
    for (UIView *row in self.limitCard.contentStack.arrangedSubviews) {
        UIView *maybeSlider = [row viewWithTag:tag];
        if ([maybeSlider isKindOfClass:[UISlider class]]) {
            return (UISlider *)maybeSlider;
        }
    }
    return nil;
}

static const NSInteger CLDisplayChargingThresholdmA = 120;
static const NSInteger CLDisplayDischargingThresholdmA = -120;

static NSInteger CLEffectiveBatteryCurrentForManager(CLBatteryManager *manager) {
    if (!manager) {
        return 0;
    }
    if (manager.instantAmperage != 0) {
        return manager.instantAmperage;
    }
    return manager.amperage;
}

static BOOL CLManagerLooksChargingForDisplay(CLBatteryManager *manager) {
    if (!manager) {
        return NO;
    }
    // iOS 17 上有效停充后 IsCharging 常保持 true（电流已 < 阈值）。
    // 显示层必须以电流 + daemon 命令/策略为准，不能单信系统 IsCharging。
    NSInteger current = CLEffectiveBatteryCurrentForManager(manager);
    if (current > CLDisplayChargingThresholdmA) {
        return YES;
    }
    if (manager.holdCharging) {
        return YES;
    }
    // 仅在 daemon 仍允许充电、且不在停充/保持策略时，才信 IsCharging。
    if (!manager.isCharging || !manager.chargeCommandEnabled) {
        return NO;
    }
    if (manager.holdActive || manager.predictiveChargingInhibitActive) {
        return NO;
    }
    NSString *policyState = [manager.policyState isKindOfClass:[NSString class]] ? manager.policyState : @"";
    if ([policyState isEqualToString:@"hold"]
        || [policyState isEqualToString:@"stopped"]
        || [policyState isEqualToString:@"temp_paused"]
        || [policyState isEqualToString:@"no_inflow"]) {
        return NO;
    }
    return YES;
}

static BOOL CLManagerLooksDischargingForDisplay(CLBatteryManager *manager) {
    if (!manager) {
        return NO;
    }
    return CLEffectiveBatteryCurrentForManager(manager) < CLDisplayDischargingThresholdmA;
}

static NSString *CLDisplayedPowerStateForManager(CLBatteryManager *manager) {
    if (!manager) {
        return @"battery";
    }

    NSString *policyState = [manager.policyState isKindOfClass:[NSString class]] ? manager.policyState : @"";
    if (CLManagerLooksChargingForDisplay(manager)) {
        if ([policyState isEqualToString:@"hold_recharge"] || manager.holdCharging) {
            return @"hold_recharge";
        }
        return @"charging";
    }
    if ([policyState isEqualToString:@"no_inflow"]) {
        return @"battery";
    }
    if (CLManagerLooksDischargingForDisplay(manager)) {
        return @"battery";
    }

    BOOL hasRealtimeExternalPower = manager.externalConnected
        || manager.adapterWatts > 0
        || (manager.adapterCurrent > 0 && manager.adapterVoltage > 0.1);
    if (!hasRealtimeExternalPower) {
        return @"battery";
    }
    if ([policyState isEqualToString:@"temp_paused"]) {
        return @"temp_paused";
    }
    if ([policyState isEqualToString:@"hold"] || manager.holdActive) {
        return @"hold";
    }
    if ([policyState isEqualToString:@"stopped"] || manager.predictiveChargingInhibitActive || !manager.chargeCommandEnabled) {
        return @"stopped";
    }
    return @"external_idle";
}

static BOOL CLDisplayedPowerStateUsesExternalPower(CLBatteryManager *manager) {
    return ![[CLDisplayedPowerStateForManager(manager) lowercaseString] isEqualToString:@"battery"];
}

#pragma mark - Navigation Actions

- (void)updateChargeBelowVisibility {
    [UIView animateWithDuration:0.3 animations:^{
        self.chargeBelowRow.hidden = YES;
        self.chargeBelowRow.alpha = 0;
        self.chargeBelowSeparator.hidden = YES;
        self.chargeBelowSeparator.alpha = 0;
        self.batteryStatus.showLowMarker = NO;
    }];
}

- (void)updateSystemControlHintForChargeAbove:(NSInteger)newValue {
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL oldSystemControlActive = self.lastSystemCapacityControlActiveForHint;
    BOOL newSystemControlActive = [self usesSystemCapacityControlForManager:manager chargeAbove:newValue];
    self.lastChargeAboveForHint = newValue;
    self.lastSystemCapacityControlActiveForHint = newSystemControlActive;
    if (!oldSystemControlActive && newSystemControlActive) {
        [self showSystemControlHintWithText:CLL(@"已切换为系统电量控制，温度控制仍生效，插电保持暂时停用")];
    } else if (oldSystemControlActive && !newSystemControlActive) {
        [self showSystemControlHintWithText:CLL(@"已恢复停充控制，插电保持设置已恢复可用")];
    }
}

- (void)showSystemControlHintWithText:(NSString *)text {
    if (!self.isViewLoaded) {
        return;
    }
    if (!self.systemControlHintView || !self.systemControlHintLabel) {
        return;
    }

    self.systemControlHintLabel.text = text.length > 0 ? text : CLL(@"已切换为系统电量控制，温度控制仍生效");
    [self.systemControlHintTimer invalidate];
    self.systemControlHintView.hidden = NO;
    self.systemControlHintView.transform = CGAffineTransformMakeTranslation(0, -4);
    self.systemControlHintTimer = [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:NO block:^(NSTimer * _Nonnull timer) {
        [UIView animateWithDuration:0.2 animations:^{
            self.systemControlHintView.alpha = 0;
            self.systemControlHintView.transform = CGAffineTransformMakeTranslation(0, -4);
        } completion:^(BOOL finished) {
            self.systemControlHintView.hidden = YES;
            self.systemControlHintView.transform = CGAffineTransformIdentity;
        }];
    }];

    [UIView animateWithDuration:0.2 animations:^{
        self.systemControlHintView.alpha = 1;
        self.systemControlHintView.transform = CGAffineTransformIdentity;
    }];
}

- (void)advancedTapped {
    Class vcClass = NSClassFromString(@"CLAdvancedSettingsViewController");
    if (vcClass) {
        UIViewController *vc = [[vcClass alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    }
}

#pragma mark - Touch Feedback

- (void)applyPressEffectToControl:(UIControl *)control {
    [control addTarget:self action:@selector(entryTouchDown:) forControlEvents:UIControlEventTouchDown];
    [control addTarget:self action:@selector(entryTouchUp:) forControlEvents:UIControlEventTouchUpInside];
    [control addTarget:self action:@selector(entryTouchUp:) forControlEvents:UIControlEventTouchUpOutside];
    [control addTarget:self action:@selector(entryTouchUp:) forControlEvents:UIControlEventTouchCancel];
}

- (void)entryTouchDown:(UIControl *)sender {
    [UIView animateWithDuration:0.12 animations:^{
        sender.transform = CGAffineTransformMakeScale(0.98, 0.98);
        sender.alpha = 0.88;
    }];
}

- (void)entryTouchUp:(UIControl *)sender {
    [UIView animateWithDuration:0.16 animations:^{
        sender.transform = CGAffineTransformIdentity;
        sender.alpha = 1.0;
    }];
}

- (void)softwareSettingsTapped {
    Class vcClass = NSClassFromString(@"CLSoftwareSettingsViewController");
    if (vcClass) {
        UIViewController *vc = [[vcClass alloc] init];
        [self.navigationController pushViewController:vc animated:YES];
    }
}

- (void)historyTapped {
    CLHistoryViewController *vc = [[CLHistoryViewController alloc] init];
    [self.navigationController pushViewController:vc animated:YES];
}

#pragma mark - Refresh Now

- (void)refreshNowTapped {
    self.refreshButton.enabled = NO;
    if (@available(iOS 10.0, *)) {
        UIImpactFeedbackGenerator *feedback = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
        [feedback impactOccurred];
    }
    [UIView animateWithDuration:0.2 animations:^{
        self.refreshButton.transform = CGAffineTransformMakeRotation((CGFloat)M_PI);
    } completion:^(BOOL finished) {
        self.refreshButton.transform = CGAffineTransformIdentity;
    }];

    CLAPIClient *api = [CLAPIClient shared];
    [api applyNowWithCompletion:^(NSDictionary * _Nullable resp, NSError * _Nullable err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            self.refreshButton.enabled = YES;
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [[CLBatteryManager shared] refreshAll];
        });
    }];
}

- (void)applicationDidBecomeActive {
    [[CLUpdateCheckManager sharedManager] performAutomaticCheck];
}

- (void)updateCheckStatusDidChange {
    [self updateHistoryEntrySubtitle];
    [self updateSoftwareSettingsEntrySubtitle];
}

#pragma mark - Update UI

- (void)batteryInfoDidUpdate {
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSString *powerStateLabel = [self powerStateLabelForManager:manager];
    [self updateSetChargeAboveCurrentButtonState];
    [self updatePowerPathHoldVisibilityForManager:manager];

    // 仅限流模式：直读会话状态随电池事件刷新（插拔边沿 → 会话状态行/验证行）
    if (manager.operationMode == CLOperationModeLimitOnly) {
        [manager refreshDirectSessionState];
        [self updateLimitOnlyRows];
    }

    // 更新电池状态
    [self.batteryStatus applyBatteryManager:manager statusText:powerStateLabel];
    
    // 更新信息卡片
    CGFloat health = manager.designCapacity > 0 ? (manager.nominalCapacity * 100.0 / manager.designCapacity) : 100;
    [self updateCardValue:self.infoCard title:CLL(@"电池健康") value:[NSString stringWithFormat:@"%.0f%%", health]];
    [self updateCardValue:self.infoCard title:CLL(@"温度") value:[NSString stringWithFormat:@"%.1f°C", manager.temperature]];
    [self updateCardValue:self.infoCard title:CLL(@"高温模拟") value:[self thermalModeLabel:manager.thermalSimulateMode]];
    [self updateCardValue:self.infoCard title:CLL(@"电流") value:[NSString stringWithFormat:@"%ld mA", (long)manager.amperage]];
    [self updateCardValue:self.infoCard title:CLL(@"电压") value:[NSString stringWithFormat:@"%.2f V", manager.voltage]];
    [self updateCardValue:self.infoCard title:CLL(@"循环") value:[NSString stringWithFormat:CLL(@"%ld 次"), (long)manager.cycleCount]];
    
    [self updateCardValue:self.powerPathCard title:CLL(@"供电状态") value:powerStateLabel];
    [self updateCardValue:self.powerPathCard title:CLL(@"充电命令") value:[self chargeCommandLabelForManager:manager]];
    [self updateCardValue:self.powerPathCard title:CLL(@"系统停充抑制") value:(manager.predictiveChargingInhibitActive ? CLL(@"已启用") : CLL(@"未启用"))];
    [self updateCardValue:self.powerPathCard title:CLL(@"系统优化充电") value:[self smartChargeStatusLabelForManager:manager]];
    [self updateSmartChargeRestoreBannerVisibilityForManager:manager];
    [self updateCardValue:self.powerPathCard title:CLL(@"检查间隔") value:[self holdCheckIntervalLabelForManager:manager]];
    [self updateCardValue:self.powerPathCard title:CLL(@"保持范围") value:[self holdRangeLabelForManager:manager]];

    // 更新适配器卡片
    BOOL hasExternalPower = CLDisplayedPowerStateUsesExternalPower(manager);
    if (hasExternalPower && manager.adapterName.length > 0) {
        [self updateCardValue:self.adapterCard title:CLL(@"适配器") value:manager.adapterName];
        [self updateCardValue:self.adapterCard title:CLL(@"输出功率") value:[NSString stringWithFormat:@"%ld W", (long)manager.adapterWatts]];
        [self updateCardValue:self.adapterCard title:CLL(@"输入电压") value:[NSString stringWithFormat:@"%.1f V", manager.adapterVoltage]];
    } else if (hasExternalPower) {
        [self updateCardValue:self.adapterCard title:CLL(@"适配器") value:CLL(@"已连接")];
        CGFloat watts = manager.adapterWatts > 0 ? manager.adapterWatts : ((manager.adapterVoltage * manager.adapterCurrent) / 1000.0);
        [self updateCardValue:self.adapterCard title:CLL(@"输出功率") value:[NSString stringWithFormat:@"%.1f W", watts]];
        [self updateCardValue:self.adapterCard title:CLL(@"输入电压") value:[NSString stringWithFormat:@"%.1f V", manager.adapterVoltage]];
    } else {
        [self updateCardValue:self.adapterCard title:CLL(@"适配器") value:CLL(@"未连接")];
        [self updateCardValue:self.adapterCard title:CLL(@"输出功率") value:@"-- W"];
        [self updateCardValue:self.adapterCard title:CLL(@"输入电压") value:@"-- V"];
    }
}


- (void)updateCardValue:(CLGlassCard *)card title:(NSString *)title value:(NSString *)value {
    NSInteger tag = [title hash];
    for (UIView *row in card.contentStack.arrangedSubviews) {
        for (UIView *subview in row.subviews) {
            if (![subview isKindOfClass:[UILabel class]]) {
                continue;
            }
            UILabel *label = (UILabel *)subview;
            NSString *labelTitle = objc_getAssociatedObject(label, kCLCardValueTitleKey);
            if (labelTitle.length > 0) {
                if ([labelTitle isEqualToString:title]) {
                    label.text = value;
                    return;
                }
            } else if (label.tag == tag) {
                // Fallback for legacy labels not carrying title association.
                label.text = value;
                return;
            }
        }
    }
}

- (void)updateSwitchInCard:(CLGlassCard *)card tag:(NSInteger)tag value:(BOOL)value {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        UISwitch *switchControl = [row viewWithTag:tag];
        if ([switchControl isKindOfClass:[UISwitch class]]) {
            [switchControl setOn:value animated:YES];
            UIImageView *iconView = objc_getAssociatedObject(switchControl, "iconView");
            UIColor *iconColor = objc_getAssociatedObject(switchControl, "iconColor");
            if (iconView) {
                iconView.tintColor = value ? (iconColor ?: [UIColor systemBlueColor])
                                           : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7];
            }
            return;
        }
    }
}

- (UISwitch *)switchInCard:(CLGlassCard *)card tag:(NSInteger)tag {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        UISwitch *switchControl = [row viewWithTag:tag];
        if ([switchControl isKindOfClass:[UISwitch class]]) {
            return switchControl;
        }
    }
    return nil;
}

- (NSString *)thermalModeLabel:(CLThermalMode)mode {
    switch (mode) {
        case CLThermalModeNominal: return CLL(@"正常");
        case CLThermalModeLight: return CLL(@"轻度");
        case CLThermalModeModerate: return CLL(@"中度");
        case CLThermalModeHeavy: return CLL(@"重度");
        default: return CLL(@"关闭");
    }
}

- (NSString *)powerStateLabelForManager:(CLBatteryManager *)manager {
    NSString *policyState = CLDisplayedPowerStateForManager(manager);
    if ([policyState isEqualToString:@"hold_recharge"]) {
        return CLL(@"插电保持中 · 补电");
    }
    if ([policyState isEqualToString:@"hold"]) {
        return CLL(@"插电保持中");
    }
    if ([policyState isEqualToString:@"stopped"]) {
        return CLL(@"已连接电源 · 停止充电");
    }
    if ([policyState isEqualToString:@"temp_paused"]) {
        return CLL(@"温控暂停充电");
    }
    if ([policyState isEqualToString:@"no_inflow"]) {
        return CLL(@"停充时已禁流");
    }
    if ([policyState isEqualToString:@"charging"]) {
        return CLL(@"正在充电");
    }
    if ([policyState isEqualToString:@"external_idle"]) {
        return CLL(@"已连接电源 · 未充电");
    }
    return CLL(@"使用电池");
}

- (NSString *)chargeCommandLabelForManager:(CLBatteryManager *)manager {
    return manager.chargeCommandEnabled ? CLL(@"允许充电") : CLL(@"保持停止");
}

- (NSString *)smartChargeStatusLabelForManager:(CLBatteryManager *)manager {
    switch (manager.smartChargeStatus) {
        case 0:
            return CLL(@"已关闭");
        case 1:
            return CLL(@"已启用");
        case 2:
            return CLL(@"满充窗口");
        case 3:
            return manager.smartChargeManagedByDaemon ? CLL(@"已临时停用 · 由本工具控制") : CLL(@"已临时停用");
        default:
            return CLL(@"未知");
    }
}

- (BOOL)usesSystemCapacityControlForManager:(CLBatteryManager *)manager chargeAbove:(NSInteger)chargeAbove {
    return chargeAbove >= 100 && manager.systemCapacityControlAt100Enabled;
}

- (BOOL)isHoldSuppressedBySystemCapacityControlForManager:(CLBatteryManager *)manager {
    return [self usesSystemCapacityControlForManager:manager chargeAbove:manager.chargeAbove];
}

- (void)updatePowerPathHoldVisibilityForManager:(CLBatteryManager *)manager {
    BOOL showHoldSummary = manager.holdModeEnabled;
    self.powerPathHoldSectionSeparator.hidden = !showHoldSummary;
    self.powerPathHoldCheckIntervalRow.hidden = !showHoldSummary;
    self.powerPathHoldRangeSeparator.hidden = !showHoldSummary;
    self.powerPathHoldRangeRow.hidden = !showHoldSummary;
}

- (NSString *)holdRangeLabelForManager:(CLBatteryManager *)manager {
    if ([self isHoldSuppressedBySystemCapacityControlForManager:manager]) {
        return CLL(@"系统控制");
    }
    if (!manager.holdModeEnabled || manager.holdTarget <= 0) {
        return CLL(@"关闭");
    }
    NSInteger lower = MAX(manager.holdRangeLower, 0);
    return [NSString stringWithFormat:@"%ld%% - %ld%%", (long)lower, (long)manager.holdTarget];
}

- (NSString *)holdCheckIntervalLabelForManager:(CLBatteryManager *)manager {
    if ([self isHoldSuppressedBySystemCapacityControlForManager:manager]) {
        return CLL(@"系统控制");
    }
    if (!manager.holdModeEnabled) {
        return CLL(@"关闭");
    }
    NSInteger minutes = MAX(manager.holdCheckIntervalMinutes, 1);
    return [NSString stringWithFormat:CLL(@"%ld 分钟"), (long)minutes];
}


- (void)configDidUpdate {
    CLBatteryManager *manager = [CLBatteryManager shared];
    [self updatePowerPathHoldVisibilityForManager:manager];

    // 更新控制卡片的模式行（三态主开关，limit-only spec B2）+ 门控
    [self updateCardValue:self.controlCard title:CLL(@"启用") value:[self operationModeText]];
    [self applyLimitOnlyUIGating];
    [self updateChargeBelowVisibility];
    
    // 更新充电阈值
    NSInteger chargeBelow = manager.chargeBelow;
    NSInteger chargeAbove = manager.chargeAbove;
    self.chargeBelow = chargeBelow;
    self.chargeAbove = chargeAbove;
    self.lastChargeAboveForHint = chargeAbove;
    self.lastSystemCapacityControlActiveForHint = [self usesSystemCapacityControlForManager:manager chargeAbove:chargeAbove];
    [self updateChargeAbovePresetButtonAppearance];
    [self updateSliderValue:self.chargeBelowRow value:chargeBelow];
    [self updateSliderValue:self.chargeAboveRow value:chargeAbove];
    [self updateSliderLabel:self.chargeBelowRow value:chargeBelow suffix:@"%"];
    [self updateSliderLabel:self.chargeAboveRow value:chargeAbove suffix:@"%"];
    self.batteryStatus.chargeBelow = chargeBelow;
    self.batteryStatus.chargeAbove = chargeAbove;
    [self updateCardValue:self.powerPathCard title:CLL(@"检查间隔") value:[self holdCheckIntervalLabelForManager:manager]];
    [self updateCardValue:self.powerPathCard title:CLL(@"保持范围") value:[self holdRangeLabelForManager:manager]];
    
    // 更新温度控制卡片
    [self updateSwitchInCard:self.tempCard tag:250 value:manager.tempControlEnabled];
    [self updateTempControlVisibility:manager.tempControlEnabled];
    
    // 更新高温模拟状态
    [self updateCardValue:self.infoCard title:CLL(@"高温模拟") value:[self thermalModeLabel:manager.thermalSimulateMode]];
    self.chargeTempBelow = manager.chargeTempBelow;
    self.chargeTempAbove = manager.chargeTempAbove;
    [self updateSliderValue:self.tempBelowRow value:manager.chargeTempBelow];
    [self updateSliderLabel:self.tempBelowRow value:manager.chargeTempBelow suffix:@"°C"];
    [self updateSliderValue:self.tempAboveRow value:manager.chargeTempAbove];
    [self updateSliderLabel:self.tempAboveRow value:manager.chargeTempAbove suffix:@"°C"];
    
    [self updateHistoryEntrySubtitle];
    [self updateSoftwareSettingsEntrySubtitle];
}

- (void)updateSliderValue:(UIView *)row value:(NSInteger)value {
    for (UIView *subview in row.subviews) {
        if ([subview isKindOfClass:[UISlider class]]) {
            [(UISlider *)subview setValue:value animated:YES];
            return;
        }
    }
}

- (void)languageDidChange {
    CLApplyLanguageFromSettings();
    for (UIView *v in self.view.subviews) {
        [v removeFromSuperview];
    }
    [self setupUI];
    [self batteryInfoDidUpdate];
    [self configDidUpdate];
    [self updateHistoryEntrySubtitle];
    [self updateSoftwareSettingsEntrySubtitle];
}

@end
