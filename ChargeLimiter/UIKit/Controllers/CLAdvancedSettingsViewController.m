//
//  CLAdvancedSettingsViewController.m
//  ChargeLimiter
//
//  高级设置页面
//

#import <UIKit/UIKit.h>
#import "../CLBatteryManager.h"
#import "../CLAPIClient.h"
#import "../CLSymbolImageSupport.h"
#import "../CLDiagnosticCollector.h"
#import "../../CLLocalization.h"
#import <objc/runtime.h>

extern NSDictionary *clRepairDaemonForApp_C(void);
extern int spawnDaemonCLIVerbCapture_C(NSArray<NSString*>* verbArgs, NSString** stdOut); // utils.h：一次性 root CLI，stdout 捕获（mcl-override-key-repair）

id getlocalKV_C(NSString* key);
void setlocalKV_C(NSString* key, id val);

// utils.mm 内核态只读辅助（fix-thermal-limit-live-loop D1：导出快照读 apply 通道内核态）
extern BOOL CLThermalReadApplyChannel(uint64_t *mode);
extern NSString *CLThermalModeName(uint64_t mode);

static char kCLDaemonRepairRunningKey;
static BOOL CLDaemonRepairRunning(id self) {
    return [objc_getAssociatedObject(self, &kCLDaemonRepairRunningKey) boolValue];
}
static void CLSetDaemonRepairRunning(id self, BOOL running) {
    objc_setAssociatedObject(self, &kCLDaemonRepairRunningKey, @(running), OBJC_ASSOCIATION_RETAIN_NONATOMIC);
}

static NSString *CLRedactJBRootTokens(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) {
        return @"";
    }
    NSError *error = nil;
    NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:@"\\.jbroot-[^/\\s]+"
                                                                           options:0
                                                                             error:&error];
    if (!regex || error) {
        return text;
    }
    return [regex stringByReplacingMatchesInString:text
                                           options:0
                                             range:NSMakeRange(0, text.length)
                                      withTemplate:@".jbroot-…"];
}

static NSString *CLSanitizeLaunchctlPrintOutput(NSString *text) {
    if (![text isKindOfClass:[NSString class]] || text.length == 0) {
        return @"";
    }
    NSArray<NSString *> *allowedKeys = @[
        @"state", @"path", @"program", @"pid", @"runs", @"last exit code", @"reason"
    ];
    NSMutableArray<NSString *> *kept = [NSMutableArray array];
    for (NSString *rawLine in [text componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]]) {
        NSString *line = [rawLine stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
        NSString *lowercase = line.lowercaseString;
        for (NSString *key in allowedKeys) {
            if ([lowercase hasPrefix:[key stringByAppendingString:@" ="]]) {
                [kept addObject:CLRedactJBRootTokens(line)];
                break;
            }
        }
    }
    return [kept componentsJoinedByString:@" ⏎ "];
}

#pragma mark - 毛玻璃卡片（复用）

static char kCLAdvPickerColorKey;
static char kCLAdvPickerIconViewKey;
static char kCLAdvPickerTitleLabelKey;
static char kCLAdvPickerValueLabelKey;
static char kCLAdvPickerChevronKey;
static char kCLAdvSwitchColorKey;
static char kCLAdvSwitchIconViewKey;
static char kCLAdvSwitchTitleLabelKey;
static char kCLAdvSwitchSubtitleLabelKey;
static char kCLAdvSwitchViewKey;

@interface CLAdvSettingsCard : UIView
@property (nonatomic, strong) UIStackView *contentStack;
@end

@implementation CLAdvSettingsCard

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        [self setupView];
    }
    return self;
}

- (void)setupView {
    self.layer.cornerRadius = 12;
    self.clipsToBounds = YES;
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

- (void)addSwitchRowWithIcon:(NSString *)iconName title:(NSString *)title subtitle:(NSString *)subtitle isOn:(BOOL)isOn color:(UIColor *)color tag:(NSInteger)tag target:(id)target action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;
    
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
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 0;
    [row addSubview:titleLabel];

    
    UISwitch *switchView = [[UISwitch alloc] init];
    switchView.translatesAutoresizingMaskIntoConstraints = NO;
    switchView.on = isOn;
    switchView.tag = tag;
    switchView.onTintColor = iconColor;
    [switchView addTarget:target action:action forControlEvents:UIControlEventValueChanged];
    [switchView addTarget:self action:@selector(updateSwitchIconTint:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(switchView, "iconView", iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(switchView, "iconColor", iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [switchView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [switchView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:switchView];
    
    CGFloat minimumRowHeight = 50;
    UILabel *subtitleLabel = nil;
    
    if (subtitle) {
        subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        subtitleLabel.text = subtitle;
        subtitleLabel.font = [UIFont systemFontOfSize:12];
        subtitleLabel.textColor = [UIColor secondaryLabelColor];
        subtitleLabel.numberOfLines = 0;
        [row addSubview:subtitleLabel];
        minimumRowHeight = 70;
        
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
            [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
            [subtitleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
            [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
        ]];
    }
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:minimumRowHeight],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [switchView.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [switchView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];

    objc_setAssociatedObject(row, &kCLAdvSwitchColorKey, iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchIconViewKey, iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchTitleLabelKey, titleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (subtitleLabel) {
        objc_setAssociatedObject(row, &kCLAdvSwitchSubtitleLabelKey, subtitleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(row, &kCLAdvSwitchViewKey, switchView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    [self.contentStack addArrangedSubview:row];
}

- (void)addDisclosureSwitchRowWithIcon:(NSString *)iconName
                                 title:(NSString *)title
                                subtitle:(NSString *)subtitle
                                  isOn:(BOOL)isOn
                             expanded:(BOOL)expanded
                                 color:(UIColor *)color
                                   tag:(NSInteger)tag
                                target:(id)target
                       switchAction:(SEL)switchAction
                    disclosureAction:(SEL)disclosureAction {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;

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
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 0;
    [row addSubview:titleLabel];

    UISwitch *switchView = [[UISwitch alloc] init];
    switchView.translatesAutoresizingMaskIntoConstraints = NO;
    switchView.on = isOn;
    switchView.tag = tag;
    switchView.onTintColor = iconColor;
    [switchView addTarget:target action:switchAction forControlEvents:UIControlEventValueChanged];
    [switchView addTarget:self action:@selector(updateSwitchIconTint:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(switchView, "iconView", iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(switchView, "iconColor", iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [switchView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [switchView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:switchView];

    // 倒三角 disclosure（点击展开/收起子项）
    UIImageView *disclosure = [[UIImageView alloc] init];
    disclosure.translatesAutoresizingMaskIntoConstraints = NO;
    UIImageSymbolConfiguration *disclosureConfig = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
    disclosure.image = CLSymbolImage(expanded ? @"chevron.up" : @"chevron.down", disclosureConfig);
    disclosure.tintColor = [UIColor tertiaryLabelColor];
    disclosure.contentMode = UIViewContentModeScaleAspectFit;
    [disclosure setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [disclosure setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    disclosure.userInteractionEnabled = YES;

    UIButton *disclosureButton = [UIButton buttonWithType:UIButtonTypeSystem];
    disclosureButton.translatesAutoresizingMaskIntoConstraints = NO;
    disclosureButton.backgroundColor = [UIColor clearColor];
    [disclosureButton addSubview:disclosure];
    [disclosureButton addTarget:target action:disclosureAction forControlEvents:UIControlEventTouchUpInside];
    [row addSubview:disclosureButton];

    CGFloat minimumRowHeight = 50;
    UILabel *subtitleLabel = nil;

    if (subtitle) {
        subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        subtitleLabel.text = subtitle;
        subtitleLabel.font = [UIFont systemFontOfSize:12];
        subtitleLabel.textColor = [UIColor secondaryLabelColor];
        subtitleLabel.numberOfLines = 0;
        [row addSubview:subtitleLabel];
        minimumRowHeight = 70;

        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
            [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
            [subtitleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:disclosureButton.leadingAnchor constant:-10],
            [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:disclosureButton.leadingAnchor constant:-10],
            [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:disclosureButton.leadingAnchor constant:-10],
            [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
            [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
        ]];
    }

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:minimumRowHeight],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        // 倒三角贴在开关左侧，再往左挪一点
        [disclosureButton.trailingAnchor constraintEqualToAnchor:switchView.leadingAnchor constant:-14],
        [disclosureButton.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [disclosureButton.widthAnchor constraintEqualToConstant:30],
        [disclosureButton.heightAnchor constraintEqualToConstant:30],
        [disclosure.centerXAnchor constraintEqualToAnchor:disclosureButton.centerXAnchor],
        [disclosure.centerYAnchor constraintEqualToAnchor:disclosureButton.centerYAnchor],
        [disclosure.widthAnchor constraintEqualToConstant:20],
        [disclosure.heightAnchor constraintEqualToConstant:20],
        [switchView.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [switchView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];

    objc_setAssociatedObject(row, &kCLAdvSwitchColorKey, iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchIconViewKey, iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchTitleLabelKey, titleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (subtitleLabel) {
        objc_setAssociatedObject(row, &kCLAdvSwitchSubtitleLabelKey, subtitleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(row, &kCLAdvSwitchViewKey, switchView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [self.contentStack addArrangedSubview:row];
}

- (void)addAccChargeSubRowWithIcon:(NSString *)iconName
                             title:(NSString *)title
                          subtitle:(NSString *)subtitle
                              isOn:(BOOL)isOn
                           enabled:(BOOL)enabled
                             color:(UIColor *)color
                               tag:(NSInteger)tag
                            target:(id)target
                            action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    UIColor *iconColor = color ?: [UIColor systemBlueColor];
    iconView.tintColor = enabled ? (isOn ? iconColor : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7])
                                 : [UIColor tertiaryLabelColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = enabled ? [UIColor labelColor] : [UIColor secondaryLabelColor];
    titleLabel.numberOfLines = 0;
    titleLabel.alpha = enabled ? 1.0 : 0.6;
    [row addSubview:titleLabel];

    UISwitch *switchView = [[UISwitch alloc] init];
    switchView.translatesAutoresizingMaskIntoConstraints = NO;
    switchView.on = isOn;
    switchView.tag = tag;
    switchView.onTintColor = iconColor;
    switchView.enabled = enabled;
    switchView.alpha = enabled ? 1.0 : 0.6;
    [switchView addTarget:target action:action forControlEvents:UIControlEventValueChanged];
    [switchView addTarget:self action:@selector(updateSwitchIconTint:) forControlEvents:UIControlEventValueChanged];
    objc_setAssociatedObject(switchView, "iconView", iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(switchView, "iconColor", iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [switchView setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [switchView setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:switchView];

    CGFloat minimumRowHeight = 50;
    UILabel *subtitleLabel = nil;

    if (subtitle) {
        subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        subtitleLabel.text = subtitle;
        subtitleLabel.font = [UIFont systemFontOfSize:12];
        subtitleLabel.textColor = enabled ? [UIColor secondaryLabelColor] : [UIColor tertiaryLabelColor];
        subtitleLabel.numberOfLines = 0;
        subtitleLabel.alpha = enabled ? 1.0 : 0.6;
        [row addSubview:subtitleLabel];
        minimumRowHeight = 70;

        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
            [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
            [subtitleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:switchView.leadingAnchor constant:-12],
            [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
            [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
        ]];
    }

    // 子项缩进：icon 相对主开关右移，体现上下级
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:minimumRowHeight],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:44],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [switchView.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [switchView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]
    ]];

    objc_setAssociatedObject(row, &kCLAdvSwitchColorKey, iconColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchIconViewKey, iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvSwitchTitleLabelKey, titleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    if (subtitleLabel) {
        objc_setAssociatedObject(row, &kCLAdvSwitchSubtitleLabelKey, subtitleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    objc_setAssociatedObject(row, &kCLAdvSwitchViewKey, switchView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    [self.contentStack addArrangedSubview:row];
}

- (void)addPickerRowWithIcon:(NSString *)iconName title:(NSString *)title value:(NSString *)value color:(UIColor *)color tag:(NSInteger)tag target:(id)target action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;
    UIColor *rowColor = color ?: [UIColor systemBlueColor];
    
    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = rowColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];
    
    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 0;
    [row addSubview:titleLabel];
    
    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont systemFontOfSize:16];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.numberOfLines = 0;
    valueLabel.textAlignment = NSTextAlignmentRight;
    [valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [valueLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    valueLabel.tag = tag + 10000;
    [row addSubview:valueLabel];
    
    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.image = CLSymbolImage(@"chevron.right", nil);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [chevron setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [chevron setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:chevron];
    
    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:action];
    [row addGestureRecognizer:tap];
    objc_setAssociatedObject(row, &kCLAdvPickerColorKey, rowColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerIconViewKey, iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerTitleLabelKey, titleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerValueLabelKey, valueLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerChevronKey, chevron, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    
    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:50],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
        [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10],
        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:8],
        [valueLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-8],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
        [valueLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
    ]];
    
    [self.contentStack addArrangedSubview:row];
}

- (void)addPickerRowWithIcon:(NSString *)iconName title:(NSString *)title subtitle:(NSString *)subtitle value:(NSString *)value color:(UIColor *)color tag:(NSInteger)tag target:(id)target action:(SEL)action {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;
    UIColor *rowColor = color ?: [UIColor systemBlueColor];

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = rowColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 0;
    [row addSubview:titleLabel];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont systemFontOfSize:16];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.numberOfLines = 0;
    valueLabel.textAlignment = NSTextAlignmentRight;
    [valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [valueLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    valueLabel.tag = tag + 10000;
    [row addSubview:valueLabel];

    UIImageView *chevron = [[UIImageView alloc] init];
    chevron.translatesAutoresizingMaskIntoConstraints = NO;
    chevron.image = CLSymbolImage(@"chevron.right", nil);
    chevron.tintColor = [UIColor tertiaryLabelColor];
    [chevron setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [chevron setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [row addSubview:chevron];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:target action:action];
    [row addGestureRecognizer:tap];
    objc_setAssociatedObject(row, &kCLAdvPickerColorKey, rowColor, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerIconViewKey, iconView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerTitleLabelKey, titleLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerValueLabelKey, valueLabel, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    objc_setAssociatedObject(row, &kCLAdvPickerChevronKey, chevron, OBJC_ASSOCIATION_RETAIN_NONATOMIC);

    CGFloat minimumRowHeight = 50;
    UILabel *subtitleLabel = nil;
    if (subtitle.length > 0) {
        subtitleLabel = [[UILabel alloc] init];
        subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
        subtitleLabel.text = subtitle;
        subtitleLabel.font = [UIFont systemFontOfSize:12];
        subtitleLabel.textColor = [UIColor secondaryLabelColor];
        subtitleLabel.numberOfLines = 0;
        [row addSubview:subtitleLabel];
        minimumRowHeight = 70;

        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
            [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
            [subtitleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
            [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:valueLabel.leadingAnchor constant:-12],
            [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:valueLabel.leadingAnchor constant:-12],
            [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12]
        ]];
    } else {
        [NSLayoutConstraint activateConstraints:@[
            [titleLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
            [titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
            [titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
        ]];
    }

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:minimumRowHeight],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [chevron.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [chevron.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:titleLabel.trailingAnchor constant:8],
        [valueLabel.trailingAnchor constraintEqualToAnchor:chevron.leadingAnchor constant:-8],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
        [valueLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
    ]];

    [self.contentStack addArrangedSubview:row];
}

- (UILabel *)addValueRowWithIcon:(NSString *)iconName title:(NSString *)title value:(NSString *)value color:(UIColor *)color {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = color ?: [UIColor systemBlueColor];
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];

    UIStackView *textStack = [[UIStackView alloc] init];
    textStack.translatesAutoresizingMaskIntoConstraints = NO;
    textStack.axis = UILayoutConstraintAxisVertical;
    textStack.alignment = UIStackViewAlignmentFill;
    textStack.spacing = 4;
    [row addSubview:textStack];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    titleLabel.textColor = [UIColor secondaryLabelColor];
    titleLabel.numberOfLines = 0;
    [textStack addArrangedSubview:titleLabel];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont systemFontOfSize:15];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.textAlignment = NSTextAlignmentLeft;
    valueLabel.numberOfLines = 0;
    valueLabel.lineBreakMode = NSLineBreakByWordWrapping;
    [textStack addArrangedSubview:valueLabel];

    [titleLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [valueLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:58],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.topAnchor constraintEqualToAnchor:row.topAnchor constant:14],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [iconView.heightAnchor constraintEqualToConstant:20],
        [iconView.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-12],
        [textStack.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [textStack.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [textStack.topAnchor constraintEqualToAnchor:row.topAnchor constant:10],
        [textStack.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-10]
    ]];

    [self.contentStack addArrangedSubview:row];
    return valueLabel;
}

- (void)updateSwitchIconTint:(UISwitch *)sender {
    UIImageView *iconView = objc_getAssociatedObject(sender, "iconView");
    UIColor *iconColor = objc_getAssociatedObject(sender, "iconColor");
    if (iconView) {
        if (!sender.enabled) {
            iconView.tintColor = [UIColor tertiaryLabelColor];
            return;
        }
        iconView.tintColor = sender.on ? (iconColor ?: [UIColor systemBlueColor])
                                       : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7];
    }
}

// 只读状态行（thermal-sim-settings「当前生效」）：无 chevron、无手势，只陈述事实。
- (void)addStatusRowWithIcon:(NSString *)iconName
                       title:(NSString *)title
                    subtitle:(NSString *)subtitle
                      value:(NSString *)value
                      color:(UIColor *)color
                        tag:(NSInteger)tag {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;
    row.tag = tag;
    UIColor *rowColor = color ?: [UIColor systemBlueColor];

    UIImageView *iconView = [[UIImageView alloc] init];
    iconView.translatesAutoresizingMaskIntoConstraints = NO;
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.tintColor = rowColor;
    UIImageSymbolConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
    iconView.image = CLSymbolImage(iconName, config);
    [row addSubview:iconView];

    UILabel *titleLabel = [[UILabel alloc] init];
    titleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    titleLabel.text = title;
    titleLabel.font = [UIFont systemFontOfSize:16];
    titleLabel.textColor = [UIColor labelColor];
    titleLabel.numberOfLines = 0;
    [row addSubview:titleLabel];

    UILabel *valueLabel = [[UILabel alloc] init];
    valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    valueLabel.text = value;
    valueLabel.font = [UIFont systemFontOfSize:16];
    valueLabel.textColor = [UIColor secondaryLabelColor];
    valueLabel.numberOfLines = 0;
    valueLabel.textAlignment = NSTextAlignmentRight;
    [valueLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    [valueLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    valueLabel.tag = tag + 10000;
    [row addSubview:valueLabel];

    UILabel *subtitleLabel = [[UILabel alloc] init];
    subtitleLabel.translatesAutoresizingMaskIntoConstraints = NO;
    subtitleLabel.text = subtitle ?: @"";
    subtitleLabel.font = [UIFont systemFontOfSize:12];
    subtitleLabel.textColor = [UIColor secondaryLabelColor];
    subtitleLabel.numberOfLines = 0;
    [row addSubview:subtitleLabel];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:70],
        [iconView.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [iconView.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [iconView.widthAnchor constraintEqualToConstant:26],
        [titleLabel.leadingAnchor constraintEqualToAnchor:iconView.trailingAnchor constant:14],
        [titleLabel.topAnchor constraintEqualToAnchor:row.topAnchor constant:12],
        [titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:valueLabel.leadingAnchor constant:-12],
        [subtitleLabel.leadingAnchor constraintEqualToAnchor:titleLabel.leadingAnchor],
        [subtitleLabel.topAnchor constraintEqualToAnchor:titleLabel.bottomAnchor constant:2],
        [subtitleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:valueLabel.leadingAnchor constant:-12],
        [subtitleLabel.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-12],
        [valueLabel.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16],
        [valueLabel.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [valueLabel.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],
        [valueLabel.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]
    ]];

    [self.contentStack addArrangedSubview:row];
}

- (void)addSeparator {
    CGFloat hairline = 1.0 / UIScreen.mainScreen.scale;
    UIView *separator = [[UIView alloc] init];
    separator.backgroundColor = [UIColor separatorColor];
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:separator];
    
    [NSLayoutConstraint activateConstraints:@[
        [container.heightAnchor constraintEqualToConstant:hairline],
        [separator.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:56],
        [separator.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [separator.heightAnchor constraintEqualToConstant:hairline],
        [separator.centerYAnchor constraintEqualToAnchor:container.centerYAnchor]
    ]];
    
    [self.contentStack addArrangedSubview:container];
}

@end

static NSString *CLDebugValueWithRaw(NSString *label, NSString *raw) {
    NSString *safeLabel = label.length > 0 ? label : CLL(@"未知");
    if (raw.length == 0 || [safeLabel isEqualToString:raw]) {
        return safeLabel;
    }
    return [NSString stringWithFormat:@"%@ (%@)", safeLabel, raw];
}

static BOOL CLHoldSuppressedBySystemCapacityControl(CLBatteryManager *manager) {
    return manager.chargeAbove >= 100 && manager.systemCapacityControlAt100Enabled;
}

static NSString *CLHoldUnavailableReason(CLBatteryManager *manager) {
    if (CLHoldSuppressedBySystemCapacityControl(manager)) {
        return CLL(@"停止电量=100% 且交由系统控制时停用");
    }
    if (!manager.holdModeEnabled) {
        return CLL(@"未启用");
    }
    return nil;
}

static NSString *CLPolicyStateLabel(NSString *policyState) {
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

static NSString *CLPolicyReasonLabel(NSString *reason) {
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

static NSString *CLSmartChargeStatusLabel(NSInteger status, BOOL managedByDaemon) {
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

static NSString *CLTimestampLabel(NSTimeInterval timestamp) {
    if (timestamp <= 0) {
        return CLL(@"未记录");
    }
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"yyyy-MM-dd HH:mm:ss";
    });
    formatter.locale = NSLocale.autoupdatingCurrentLocale;
    formatter.timeZone = NSTimeZone.localTimeZone;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

static NSString *CLCompactTimestampLabel(NSTimeInterval timestamp) {
    if (timestamp <= 0) {
        return @"--";
    }
    static NSDateFormatter *formatter = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        formatter = [[NSDateFormatter alloc] init];
        formatter.dateFormat = @"MM-dd HH:mm:ss";
    });
    formatter.locale = NSLocale.autoupdatingCurrentLocale;
    formatter.timeZone = NSTimeZone.localTimeZone;
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

static NSString *CLYesNoLabel(BOOL value) {
    return value ? CLL(@"是") : CLL(@"否");
}

static const NSInteger CLAdvDisableInflowTag = 301;
static const NSInteger CLAdvHoldModeTag = 302;
static const NSInteger CLAdvSystemCapacityControlAt100Tag = 315;
static const NSInteger CLAdvHoldTempDisableSmartChargeTag = 312;
static const NSInteger CLAdvDisableSmartChargeTag = 311;
static const NSInteger CLAdvRestoreSmartChargeTag = 316;
static const NSInteger CLAdvMCLCopyReportRowTag = 930;   // 复制 MCL 诊断报告（只读）
static const NSInteger CLAdvMCLRepairRowTag = 931;       // 强制修复 80% 限制（B7/D1 主开关关闭时保留）
static const NSInteger CLAdvMCLRawMeteringRowTag = 932; // 采集原始计量数据（只读）
static const NSInteger CLAdvHoldModeBandTag = 305;
static const NSInteger CLAdvHoldModeBehaviorTag = 313;
static const NSInteger CLAdvAccChargeMainTag = 399;       // 加速充电主开关（含 disclosure）
static const NSInteger CLAdvAccChargeAirModeTag = 401;
static const NSInteger CLAdvAccChargeWifiTag = 402;
static const NSInteger CLAdvAccChargeBluetoothTag = 403;
static const NSInteger CLAdvAccChargeBrightnessTag = 404;
static const NSInteger CLAdvAccChargeLPMTag = 405;

#pragma mark - 策略诊断控制器

@interface CLPolicyDiagnosticsViewController : UIViewController
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) NSMutableDictionary<NSString *, UILabel *> *valueLabels;
@property (nonatomic, assign) BOOL probeRunning;
@property (nonatomic, assign) BOOL lastProbeFailed;
@property (nonatomic, copy) NSString *lastProbeSummaryText;
@property (nonatomic, copy) NSDictionary *lastProbePayload;
@property (nonatomic, strong) UILabel *probeResultLabel;
@property (nonatomic, strong, nullable) CLDiagnosticReport *lastDiagReport;
@property (nonatomic, copy, nullable) NSDictionary *lastRepairResult;
@property (nonatomic, strong, nullable) CLAdvSettingsCard *repairCard;
@property (nonatomic, copy, nullable) NSDictionary *lastMCLDiagnostics;
@property (nonatomic, copy, nullable) NSDictionary *lastMCLRepairResult; // 最近一次 MCL 强制修复响应（复制导出附 last_repair）
@property (nonatomic, copy, nullable) NSDictionary *lastRawMeteringResult; // 最近一次原始计量采样（只读）
@property (nonatomic, strong, nullable) id lastRawMeteringDOD0;            // 上一次采样的原始 DOD0，用于对比是否变化
@end

@implementation CLPolicyDiagnosticsViewController

- (void)viewDidLoad {
    [super viewDidLoad];

    CLApplyLanguageFromSettings();
    self.title = CLL(@"策略诊断");
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    self.valueLabels = [NSMutableDictionary dictionary];

    if (@available(iOS 13.0, *)) {
        self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    }

    [self setupScrollView];
    [self setupContent];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languageDidChange)
                                                 name:CLAppLanguageDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(batteryInfoDidUpdate)
                                                 name:CLBatteryInfoDidUpdateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(configDidUpdate)
                                                 name:CLConfigDidUpdateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(daemonStatusDidChange)
                                                 name:CLDaemonStatusDidChangeNotification
                                               object:nil];

    [[CLBatteryManager shared] refreshAll];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateDiagnosticValues];
    [self refreshEnvironmentDiagnostics];
    [self refreshMCLDiagnostics];
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)setupScrollView {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.alwaysBounceHorizontal = NO;
    [self.view addSubview:self.scrollView];

    self.mainStack = [[UIStackView alloc] init];
    self.mainStack.axis = UILayoutConstraintAxisVertical;
    self.mainStack.spacing = 20;
    self.mainStack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:containerView];
    [containerView addSubview:self.mainStack];

    NSLayoutConstraint *widthConstraint = [self.mainStack.widthAnchor constraintEqualToAnchor:containerView.widthAnchor constant:-40];
    widthConstraint.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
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
        [self.mainStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:containerView.leadingAnchor constant:20],
        [self.mainStack.trailingAnchor constraintLessThanOrEqualToAnchor:containerView.trailingAnchor constant:-20],
        widthConstraint,
        [self.mainStack.widthAnchor constraintLessThanOrEqualToConstant:600],
    ]];
}

- (void)setupContent {
    [self.valueLabels removeAllObjects];

    // —— 主入口:一键复制完整诊断 ——
    CLAdvSettingsCard *copyAllCard = [[CLAdvSettingsCard alloc] init];
    self.repairCard = copyAllCard;
    [copyAllCard addPickerRowWithIcon:@"doc.on.doc.fill"
                                title:CLL(@"一键复制完整诊断")
                                value:CLL(@"复制")
                                color:[UIColor systemBlueColor]
                                  tag:920
                               target:self
                               action:@selector(copyFullDiagnosticTapped:)];
    [copyAllCard addSeparator];
    [copyAllCard addPickerRowWithIcon:@"arrow.clockwise.circle"
                                title:CLL(@"修复 daemon 启动") value:CLL(@"修复")
                                color:[UIColor systemOrangeColor] tag:926
                               target:self action:@selector(repairDaemonTapped)];
    [self addTipRowToCard:copyAllCard text:CLL(@"查电量/连通性可直接复制。查停充请先插电并运行探针后再复制。")];
    [self.mainStack addArrangedSubview:copyAllCard];

    // —— 环境与连通性 ——
    CLAdvSettingsCard *envCard = [[CLAdvSettingsCard alloc] init];
    [envCard addSectionHeader:CLL(@"环境与连通性")];
    [self addDiagnosticRowToCard:envCard key:@"diag_device" icon:@"iphone" title:CLL(@"设备") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_ios" icon:@"gear" title:CLL(@"系统版本") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_appver" icon:@"app.badge" title:CLL(@"应用版本") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_scheme" icon:@"shippingbox" title:CLL(@"包架构") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_jbtype" icon:@"lock.shield" title:CLL(@"越狱类型") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_daemon" icon:@"server.rack" title:CLL(@"守护进程") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_http" icon:@"network" title:CLL(@"HTTP 可达") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_uptime" icon:@"clock" title:CLL(@"daemon 启动时长") color:[UIColor systemGrayColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_service" icon:@"cpu" title:CLL(@"命中 service") color:[UIColor systemTealColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_key_count" icon:@"list.number" title:CLL(@"发布 key 数") color:[UIColor systemTealColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_key_capacity" icon:@"battery.50" title:CLL(@"CurrentCapacity 齐全") color:[UIColor systemTealColor]];
    [envCard addSeparator];
    [self addDiagnosticRowToCard:envCard key:@"diag_iokit" icon:@"wrench" title:CLL(@"IOKit 返回值") color:[UIColor systemTealColor]];
    [self addTipRowToCard:envCard text:CLL(@"上方按钮复制完整诊断（环境+连通性+读电量+策略）。roothide 下 libjailbreak 失败多为预期。")];
    [self.mainStack addArrangedSubview:envCard];

    // —— MCL 80% 限制诊断（Design Doc 3.5）：三层状态 + 判定徽章 + 复制导出 ——
    CLAdvSettingsCard *mclCard = [[CLAdvSettingsCard alloc] init];
    [mclCard addSectionHeader:CLL(@"MCL 80% 限制诊断")];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_verdict" icon:@"checkmark.seal" title:CLL(@"一致性判定") color:[UIColor systemBlueColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_domain" icon:@"externaldrive" title:CLL(@"偏好域") color:[UIColor systemGrayColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_l1_feature" icon:@"list.bullet" title:CLL(@"偏好层 MCLFeatureState") color:[UIColor systemTealColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_l1_token" icon:@"list.bullet" title:CLL(@"偏好层 chargeLimitToken") color:[UIColor systemTealColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_l1_limit" icon:@"list.bullet" title:CLL(@"偏好层限制值/目标") color:[UIColor systemTealColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_l2" icon:@"memorychip" title:CLL(@"代理内存层读回") color:[UIColor systemIndigoColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_l3" icon:@"waveform.path" title:CLL(@"执行层证据") color:[UIColor systemOrangeColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_gate" icon:@"gauge.with.needle" title:CLL(@"计量数据空转") color:[UIColor systemPurpleColor]];
    [mclCard addSeparator];
    [self addDiagnosticRowToCard:mclCard key:@"mcl_gate_override" icon:@"key.horizontal" title:CLL(@"中和门覆盖模式") color:[UIColor systemIndigoColor]];
    [mclCard addSeparator];
    [mclCard addPickerRowWithIcon:@"waveform.path.ecg"
                            title:CLL(@"采集原始计量数据")
                            value:CLL(@"采集")
                            color:[UIColor systemGreenColor]
                              tag:CLAdvMCLRawMeteringRowTag
                           target:self
                           action:@selector(captureRawMeteringTapped:)];
    [mclCard addSeparator];
    [mclCard addPickerRowWithIcon:@"doc.on.doc"
                            title:CLL(@"复制 MCL 诊断报告")
                            value:CLL(@"复制")
                            color:[UIColor systemBlueColor]
                              tag:CLAdvMCLCopyReportRowTag
                           target:self
                           action:@selector(copyMCLDiagnosticsTapped:)];
    [mclCard addSeparator];
    [mclCard addPickerRowWithIcon:@"wrench.and.screwdriver"
                            title:CLL(@"强制修复 80% 限制")
                            value:CLL(@"执行修复")
                            color:[UIColor systemOrangeColor]
                              tag:CLAdvMCLRepairRowTag
                           target:self
                           action:@selector(repairMCLLimitTapped:)];
    [self addTipRowToCard:mclCard text:CLL(@"「代理内存层」为系统代理读回语义，非执行层证据；判定「脱节」时可执行强制修复。修复会写入中和门覆盖键（覆盖模式生效后维持器自动兜底，真实电池数据不受影响），「还原系统优化充电」或卸载即撤销。")];
    [self.mainStack addArrangedSubview:mclCard];

    CLAdvSettingsCard *runtimeCard = [[CLAdvSettingsCard alloc] init];
    [runtimeCard addSectionHeader:CLL(@"策略运行时")];
    [self addDiagnosticRowToCard:runtimeCard key:@"policy_state" icon:@"point.topleft.down.curvedto.point.bottomright.up" title:CLL(@"守护策略") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"policy_reason" icon:@"info.circle" title:CLL(@"当前状态原因") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"last_policy_change_time" icon:@"clock" title:CLL(@"最近策略切换时间") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"last_policy_change_reason" icon:@"info.circle" title:CLL(@"最近策略切换原因") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"charge_command" icon:@"bolt.shield" title:CLL(@"充电命令") color:[UIColor systemGreenColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"last_charge_command_time" icon:@"clock" title:CLL(@"最近充电命令时间") color:[UIColor systemGreenColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"predictive_inhibit" icon:@"bolt.slash" title:CLL(@"系统停充抑制") color:[UIColor systemRedColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"smart_charge_status" icon:@"battery.100.circle" title:CLL(@"系统优化充电") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"smart_charge_managed" icon:@"gearshape.2" title:CLL(@"由本工具接管") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"smart_charge_original_status" icon:@"battery.100.circle" title:CLL(@"接管前系统状态") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"smart_charge_coordination_session" icon:@"number.square" title:CLL(@"协调会话") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"smart_charge_coordination_start_time" icon:@"clock" title:CLL(@"接管开始时间") color:[UIColor systemBlueColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"last_inflow_command_time" icon:@"clock" title:CLL(@"最近禁流/恢复时间") color:[UIColor systemRedColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"thermal_config_mode" icon:@"flame.fill" title:CLL(@"模拟配置档位") color:[UIColor systemOrangeColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"thermal_apply_status" icon:@"stethoscope" title:CLL(@"模拟应用结果") color:[UIColor systemOrangeColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"thermal_apply_source" icon:@"point.3.connected.trianglepath.dotted" title:CLL(@"应用结果来源") color:[UIColor systemTealColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"thermal_apply_checked_at" icon:@"clock" title:CLL(@"最近判定时间") color:[UIColor systemTealColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"external_simulation" icon:@"exclamationmark.triangle" title:CLL(@"外部模拟源") color:[UIColor systemYellowColor]];
    [runtimeCard addSeparator];
    [self addDiagnosticRowToCard:runtimeCard key:@"limit_only_reestablish" icon:@"arrow.triangle.2.circlepath" title:CLL(@"仅限流重建") color:[UIColor systemTealColor]];
    [runtimeCard addSeparator];
    // 导出诊断快照（fix-thermal-limit-live-loop D1：App 可观测面，不依赖 daemon）
    UIButton *exportSnapshotButton = [UIButton buttonWithType:UIButtonTypeSystem];
    exportSnapshotButton.translatesAutoresizingMaskIntoConstraints = NO;
    [exportSnapshotButton setTitle:CLL(@"导出诊断快照") forState:UIControlStateNormal];
    [exportSnapshotButton addTarget:self action:@selector(exportThermalDiagnosticsSnapshot) forControlEvents:UIControlEventTouchUpInside];
    [runtimeCard.contentStack addArrangedSubview:exportSnapshotButton];
    [self addTipRowToCard:runtimeCard text:CLL(@"仅用于观察插电保持当前状态与检查节奏，不会改变正常使用逻辑。")];
    [self.mainStack addArrangedSubview:runtimeCard];

    CLAdvSettingsCard *holdCard = [[CLAdvSettingsCard alloc] init];
    [holdCard addSectionHeader:CLL(@"保持诊断")];
    [self addDiagnosticRowToCard:holdCard key:@"hold_interval" icon:@"timer" title:CLL(@"检查间隔") color:[UIColor systemIndigoColor]];
    [holdCard addSeparator];
    [self addDiagnosticRowToCard:holdCard key:@"hold_target" icon:@"scope" title:CLL(@"保持目标") color:[UIColor systemIndigoColor]];
    [holdCard addSeparator];
    [self addDiagnosticRowToCard:holdCard key:@"hold_band" icon:@"arrow.left.arrow.right" title:CLL(@"补电阈值") color:[UIColor systemIndigoColor]];
    [holdCard addSeparator];
    [self addDiagnosticRowToCard:holdCard key:@"hold_lower_bound" icon:@"scope" title:CLL(@"保持下边界") color:[UIColor systemIndigoColor]];
    [self.mainStack addArrangedSubview:holdCard];

    CLAdvSettingsCard *signalCard = [[CLAdvSettingsCard alloc] init];
    [signalCard addSectionHeader:CLL(@"实时信号")];
    [self addDiagnosticRowToCard:signalCard key:@"current_capacity" icon:@"battery.50" title:CLL(@"当前电量") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"temperature" icon:@"thermometer" title:CLL(@"电池温度") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"amperage" icon:@"bolt.fill" title:CLL(@"电池电流") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"instant_amperage" icon:@"bolt.circle" title:CLL(@"瞬时电流") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"is_charging" icon:@"bolt" title:CLL(@"是否正在充电") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"external_connected" icon:@"power" title:CLL(@"是否连接外部电源") color:[UIColor systemTealColor]];
    [signalCard addSeparator];
    [self addDiagnosticRowToCard:signalCard key:@"external_charge_capable" icon:@"power" title:CLL(@"系统判定可充电") color:[UIColor systemTealColor]];
    [self.mainStack addArrangedSubview:signalCard];

    CLAdvSettingsCard *powerCard = [[CLAdvSettingsCard alloc] init];
    [powerCard addSectionHeader:CLL(@"供电环境")];
    [self addDiagnosticRowToCard:powerCard key:@"adapter_name" icon:@"power" title:CLL(@"适配器") color:[UIColor systemOrangeColor]];
    [powerCard addSeparator];
    [self addDiagnosticRowToCard:powerCard key:@"adapter_watts" icon:@"bolt.fill" title:CLL(@"适配器功率") color:[UIColor systemOrangeColor]];
    [powerCard addSeparator];
    [self addDiagnosticRowToCard:powerCard key:@"power_source_kind" icon:@"bolt.circle" title:CLL(@"充电方式") color:[UIColor systemOrangeColor]];
    [self.mainStack addArrangedSubview:powerCard];

    CLAdvSettingsCard *historyCard = [[CLAdvSettingsCard alloc] init];
    [historyCard addSectionHeader:CLL(@"最近策略切换")];
    [self addDiagnosticRowToCard:historyCard key:@"policy_transition_history" icon:@"list.bullet.rectangle" title:CLL(@"最近若干次状态变化") color:[UIColor systemPurpleColor]];
    [self addTipRowToCard:historyCard text:CLL(@"这里展示 daemon 运行期内最近几次状态切换，便于回看进入保持、等待检查和恢复补电的变化。")];
    [self.mainStack addArrangedSubview:historyCard];

    CLAdvSettingsCard *timelineCard = [[CLAdvSettingsCard alloc] init];
    [timelineCard addSectionHeader:CLL(@"长时间事件时间线")];
    [self addDiagnosticRowToCard:timelineCard key:@"policy_event_history" icon:@"clock" title:CLL(@"最近持久化策略事件") color:[UIColor systemPurpleColor]];
    [self addTipRowToCard:timelineCard text:CLL(@"这里展示已持久化的最近策略事件，daemon 重启后也会尽量保留。")];
    [self.mainStack addArrangedSubview:timelineCard];

    CLAdvSettingsCard *probeCard = [[CLAdvSettingsCard alloc] init];
    [probeCard addSectionHeader:CLL(@"停充控制探针")];
    [probeCard addPickerRowWithIcon:@"waveform.path.ecg"
                              title:CLL(@"运行停充控制探针")
                              value:CLL(@"运行")
                              color:[UIColor systemTealColor]
                                tag:910
                             target:self
                             action:@selector(runChargeControlProbeTapped:)];
    [probeCard addSeparator];
    [probeCard addPickerRowWithIcon:@"doc.on.doc"
                              title:CLL(@"复制探针→详细")
                              value:CLL(@"复制")
                              color:[UIColor systemBlueColor]
                                tag:911
                             target:self
                             action:@selector(copyChargeControlProbeResultTapped:)];
    UILabel *probeResult = [probeCard addValueRowWithIcon:@"text.alignleft"
                                                    title:CLL(@"最近探针结论")
                                                    value:CLL(@"尚未运行")
                                                    color:[UIColor systemGrayColor]];
    self.probeResultLabel = probeResult;
    [self addTipRowToCard:probeCard text:CLL(@"仅含探针结论,不含环境")];
    [self addTipRowToCard:probeCard
                     text:CLL(@"建议插电后运行。将短暂尝试停充并自动恢复，用于确认 iOS 控制面是否真正生效。")];
    UIView *probeTipRow = probeCard.contentStack.arrangedSubviews.lastObject;
    for (UIView *subview in probeTipRow.subviews) {
        if ([subview isKindOfClass:[UILabel class]]) {
            ((UILabel *)subview).numberOfLines = 0;
            break;
        }
    }
    [self.mainStack addArrangedSubview:probeCard];
    [self restoreProbeResultLabelText];

    CLAdvSettingsCard *exportCard = [[CLAdvSettingsCard alloc] init];
    [exportCard addSectionHeader:CLL(@"导出与校准")];
    [exportCard addPickerRowWithIcon:@"doc.on.doc" title:CLL(@"复制策略信号") value:CLL(@"复制") color:[UIColor systemBlueColor] tag:900 target:self action:@selector(copyDiagnosticSummaryTapped:)];
    [self addTipRowToCard:exportCard text:CLL(@"仅含策略/保持/信号,不含环境")];
    [exportCard addSeparator];
    [exportCard addPickerRowWithIcon:@"square.and.arrow.up" title:CLL(@"导出事件时间线→原始") value:CLL(@"导出") color:[UIColor systemBlueColor] tag:901 target:self action:@selector(exportPolicyEventTimelineTapped:)];
    [self addTipRowToCard:exportCard text:CLL(@"仅含持久化事件,不含环境")];
    [self.mainStack addArrangedSubview:exportCard];

    [self updateDiagnosticValues];
}

- (void)addDiagnosticRowToCard:(CLAdvSettingsCard *)card
                           key:(NSString *)key
                          icon:(NSString *)iconName
                         title:(NSString *)title
                         color:(UIColor *)color {
    UILabel *valueLabel = [card addValueRowWithIcon:iconName title:title value:@"--" color:color];
    if (key.length > 0 && valueLabel != nil) {
        self.valueLabels[key] = valueLabel;
    }
}

- (void)addTipRowToCard:(CLAdvSettingsCard *)card text:(NSString *)text {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text ?: @"";
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = 2;
    [row addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
        [label.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16]
    ]];

    [card.contentStack addArrangedSubview:row];
}

- (void)languageDidChange {
    CLApplyLanguageFromSettings();
    self.title = CLL(@"策略诊断");
    for (UIView *view in self.view.subviews) {
        [view removeFromSuperview];
    }
    [self setupScrollView];
    [self setupContent];
}

- (void)batteryInfoDidUpdate {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateDiagnosticValues];
    });
}

- (void)configDidUpdate {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateDiagnosticValues];
    });
}

- (void)daemonStatusDidChange {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self updateDiagnosticValues];
    });
}

- (void)updateDiagnosticValue:(NSString *)value forKey:(NSString *)key {
    UILabel *label = self.valueLabels[key];
    if (label != nil) {
        label.text = value ?: @"--";
    }
}

- (NSString *)holdBandTextForManager:(CLBatteryManager *)manager {
    NSString *base = [NSString stringWithFormat:CLL(@"目标下方 %ld%%"), (long)MAX(manager.holdModeBand, 1)];
    NSString *reason = CLHoldUnavailableReason(manager);
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ · %@", base, reason];
    }
    return base;
}

- (NSString *)holdTargetTextForManager:(CLBatteryManager *)manager {
    NSString *base = manager.holdTarget > 0 ? [NSString stringWithFormat:@"%ld%%", (long)manager.holdTarget] : CLL(@"未记录");
    NSString *reason = CLHoldUnavailableReason(manager);
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ · %@", base, reason];
    }
    return base;
}

- (NSString *)holdLowerBoundTextForManager:(CLBatteryManager *)manager {
    NSString *base = [NSString stringWithFormat:@"%ld%%", (long)MAX(manager.holdRangeLower, 0)];
    NSString *reason = CLHoldUnavailableReason(manager);
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ · %@", base, reason];
    }
    return base;
}

- (NSString *)holdIntervalTextForManager:(CLBatteryManager *)manager {
    NSString *base = [NSString stringWithFormat:CLL(@"%ld 分钟"), (long)MAX(manager.holdCheckIntervalMinutes, 1)];
    NSString *reason = CLHoldUnavailableReason(manager);
    if (reason.length > 0) {
        return [NSString stringWithFormat:@"%@ · %@", base, reason];
    }
    return base;
}

- (NSString *)smartChargeOriginalStatusTextForManager:(CLBatteryManager *)manager {
    if (manager.smartChargeCoordinationSessionID.length == 0 && manager.smartChargeCoordinationStartTime <= 0) {
        return CLL(@"未接管");
    }
    if (manager.smartChargeOriginalStatus < 0) {
        return CLL(@"未记录");
    }
    NSString *raw = [NSString stringWithFormat:@"%ld", (long)manager.smartChargeOriginalStatus];
    return CLDebugValueWithRaw(CLSmartChargeStatusLabel(manager.smartChargeOriginalStatus, NO), raw);
}

- (NSString *)smartChargeCoordinationSessionTextForManager:(CLBatteryManager *)manager {
    if (manager.smartChargeCoordinationSessionID.length == 0) {
        return CLL(@"未接管");
    }
    return manager.smartChargeCoordinationSessionID;
}

- (NSString *)smartChargeCoordinationStartTimeTextForManager:(CLBatteryManager *)manager {
    if (manager.smartChargeCoordinationStartTime <= 0) {
        return CLL(@"未接管");
    }
    return CLTimestampLabel(manager.smartChargeCoordinationStartTime);
}

- (NSString *)adapterNameTextForManager:(CLBatteryManager *)manager {
    if (!manager.externalConnected) {
        return CLL(@"未连接");
    }
    if (manager.adapterName.length > 0) {
        return manager.adapterName;
    }
    if (manager.adapterDescription.length > 0) {
        return manager.adapterDescription;
    }
    return CLL(@"未知");
}

- (NSString *)adapterWattsTextForManager:(CLBatteryManager *)manager {
    if (!manager.externalConnected) {
        return CLL(@"未连接");
    }
    if (manager.adapterWatts > 0) {
        return [NSString stringWithFormat:@"%ld W", (long)manager.adapterWatts];
    }
    return CLL(@"未知");
}

- (NSString *)powerSourceKindTextForManager:(CLBatteryManager *)manager {
    if (!manager.externalConnected) {
        return CLL(@"未连接");
    }
    return manager.isWirelessCharging ? CLL(@"无线充电") : CLL(@"有线充电");
}

- (NSString *)recentPolicyTransitionsTextForManager:(CLBatteryManager *)manager {
    if (manager.policyTransitionHistory.count == 0) {
        return CLL(@"未记录");
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSInteger lineCount = 0;
    for (NSDictionary *item in [manager.policyTransitionHistory reverseObjectEnumerator]) {
        NSString *fromState = [item[@"from"] isKindOfClass:[NSString class]] ? item[@"from"] : @"";
        NSString *toState = [item[@"to"] isKindOfClass:[NSString class]] ? item[@"to"] : @"";
        NSString *reason = [item[@"reason"] isKindOfClass:[NSString class]] ? item[@"reason"] : @"unknown";
        NSTimeInterval ts = [item[@"ts"] doubleValue];

        NSString *resolvedToState = toState.length > 0 ? toState : CLL(@"未知");
        NSString *transition = resolvedToState;
        if (fromState.length > 0 && ![fromState isEqualToString:toState]) {
            transition = [NSString stringWithFormat:@"%@ -> %@", fromState, resolvedToState];
        }

        [lines addObject:[NSString stringWithFormat:@"%@  %@ · %@",
                          CLCompactTimestampLabel(ts),
                          transition,
                          reason.length > 0 ? reason : @"unknown"]];
        lineCount += 1;
        if (lineCount >= 6) {
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)policyEventLineTextForItem:(NSDictionary *)item includeRuntimeDetails:(BOOL)includeRuntimeDetails {
    NSString *reason = [item[@"reason"] isKindOfClass:[NSString class]] ? item[@"reason"] : @"unknown";
    NSTimeInterval ts = [item[@"ts"] doubleValue];

    NSMutableArray<NSString *> *segments = [NSMutableArray array];
    [segments addObject:[NSString stringWithFormat:@"%@  %@", CLCompactTimestampLabel(ts), [self policyEventDisplayTextForItem:item]]];
    [segments addObject:CLPolicyReasonLabel(reason)];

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

    if (includeRuntimeDetails) {
        NSNumber *holdCheckInterval = [item[@"hold_check_interval_minutes"] respondsToSelector:@selector(integerValue)] ? item[@"hold_check_interval_minutes"] : nil;
        if (holdCheckInterval != nil) {
            [segments addObject:[NSString stringWithFormat:@"%@: %@",
                                 CLL(@"检查间隔"),
                                 [NSString stringWithFormat:CLL(@"%ld 分钟"), (long)MAX(holdCheckInterval.integerValue, 1)]]];
        }

        NSInteger smartChargeStatus = [item[@"smart_charge_status"] integerValue];
        BOOL smartChargeManaged = [item[@"smart_charge_managed"] boolValue];
        [segments addObject:[NSString stringWithFormat:@"%@: %@",
                             CLL(@"系统优化充电"),
                             CLSmartChargeStatusLabel(smartChargeStatus, smartChargeManaged)]];
    }

    return [segments componentsJoinedByString:@" · "];
}

- (NSString *)policyEventDisplayTextForItem:(NSDictionary *)item {
    NSString *type = [item[@"type"] isKindOfClass:[NSString class]] ? item[@"type"] : @"policy_transition";
    if ([type isEqualToString:@"smart_charge_event"]) {
        NSInteger fromStatus = [item[@"smart_charge_from"] integerValue];
        NSInteger toStatus = [item[@"smart_charge_to"] integerValue];
        NSString *fromLabel = CLSmartChargeStatusLabel(fromStatus, fromStatus == 3);
        NSString *toLabel = CLSmartChargeStatusLabel(toStatus, toStatus == 3);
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
    NSString *toLabel = toState.length > 0 ? CLPolicyStateLabel(toState) : CLL(@"未知");
    if (fromState.length > 0 && ![fromState isEqualToString:toState]) {
        return [NSString stringWithFormat:@"%@ -> %@", CLPolicyStateLabel(fromState), toLabel];
    }
    return toLabel;
}

- (NSString *)policyEventHistoryTextForManager:(CLBatteryManager *)manager {
    if (manager.policyEventHistory.count == 0) {
        return CLL(@"未记录");
    }

    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    NSInteger lineCount = 0;
    for (NSDictionary *item in [manager.policyEventHistory reverseObjectEnumerator]) {
        [lines addObject:[self policyEventLineTextForItem:item includeRuntimeDetails:NO]];
        lineCount += 1;
        if (lineCount >= 8) {
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)policyEventHistoryExportTextForManager:(CLBatteryManager *)manager {
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:CLL(@"策略事件时间线")];
    if (manager.policyEventHistory.count == 0) {
        [lines addObject:CLL(@"未记录")];
        return [lines componentsJoinedByString:@"\n"];
    }

    NSInteger lineCount = 0;
    for (NSDictionary *item in [manager.policyEventHistory reverseObjectEnumerator]) {
        [lines addObject:[self policyEventLineTextForItem:item includeRuntimeDetails:YES]];
        lineCount += 1;
        if (lineCount >= 24) {
            break;
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)diagnosticSummaryTextForManager:(CLBatteryManager *)manager {
    NSString *smartChargeCode = [NSString stringWithFormat:@"%ld", (long)manager.smartChargeStatus];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:CLL(@"策略诊断")];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"守护策略"),
                      CLDebugValueWithRaw(CLPolicyStateLabel(manager.policyState), manager.policyState)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"当前状态原因"),
                      CLDebugValueWithRaw(CLPolicyReasonLabel(manager.policyReason), manager.policyReason)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"检查间隔"),
                      [self holdIntervalTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"保持目标"),
                      [self holdTargetTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"补电阈值"),
                      [self holdBandTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"系统优化充电"),
                      CLDebugValueWithRaw(CLSmartChargeStatusLabel(manager.smartChargeStatus, manager.smartChargeManagedByDaemon), smartChargeCode)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"由本工具接管"),
                      CLYesNoLabel(manager.smartChargeManagedByDaemon)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"接管前系统状态"),
                      [self smartChargeOriginalStatusTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"协调会话"),
                      [self smartChargeCoordinationSessionTextForManager:manager]]];
    [lines addObject:@""];
    [lines addObject:[self policyEventHistoryExportTextForManager:manager]];
    return [lines componentsJoinedByString:@"\n"];
}

- (NSString *)calibrationChecklistTextForManager:(CLBatteryManager *)manager {
    NSString *smartChargeCode = [NSString stringWithFormat:@"%ld", (long)manager.smartChargeStatus];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:CLL(@"真机长测与阈值校准模板")];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"记录时间"),
                      CLTimestampLabel([[NSDate date] timeIntervalSince1970])]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"设备"),
                      manager.deviceModel.length > 0 ? manager.deviceModel : CLL(@"未知")]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"系统版本"),
                      manager.systemVersion.length > 0 ? manager.systemVersion : CLL(@"未知")]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"应用版本"),
                      manager.appVersion.length > 0 ? manager.appVersion : CLL(@"未知")]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"当前策略"),
                      CLDebugValueWithRaw(CLPolicyStateLabel(manager.policyState), manager.policyState)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"检查间隔"),
                      [self holdIntervalTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"保持目标"),
                      [self holdTargetTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"补电阈值"),
                      [self holdBandTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"系统优化充电"),
                      CLDebugValueWithRaw(CLSmartChargeStatusLabel(manager.smartChargeStatus, manager.smartChargeManagedByDaemon), smartChargeCode)]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"适配器"),
                      [self adapterNameTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %@",
                      CLL(@"适配器功率"),
                      [self adapterWattsTextForManager:manager]]];
    [lines addObject:[NSString stringWithFormat:@"%@: %ld%%",
                      CLL(@"当前电量"),
                      (long)manager.currentCapacity]];
    [lines addObject:[NSString stringWithFormat:@"%@: %.1f°C",
                      CLL(@"电池温度"),
                      manager.temperature]];
    [lines addObject:[NSString stringWithFormat:@"%@: %ld mA",
                      CLL(@"瞬时电流"),
                      (long)manager.instantAmperage]];
    [lines addObject:@""];
    [lines addObject:CLL(@"建议验证项")];
    [lines addObject:CLL(@"1. 长时间轻负载插电：观察电量是否稳定停留在目标附近，是否频繁补电。")];
    [lines addObject:CLL(@"2. 中高负载插电：观察电量是否在保持区间内缓慢下滑，以及低于下边界后才恢复补电。")];
    [lines addObject:CLL(@"3. 温控往返：观察接近高温阈值后是否暂停充电，降温后是否平稳恢复。")];
    [lines addObject:CLL(@"4. Smart Charge 接管：观察进入 hold/stop 时是否临时停用，退出后或 daemon 重启后是否恢复。")];
    [lines addObject:CLL(@"5. 若结果不理想，优先调整补电阈值、检查间隔，再考虑温控阈值。")];
    [lines addObject:@""];
    [lines addObject:CLL(@"观察记录")];
    [lines addObject:CLL(@"- 期望现象：")];
    [lines addObject:CLL(@"- 实际现象：")];
    [lines addObject:CLL(@"- 建议调整：")];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)presentInfoAlertWithTitle:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)restoreProbeResultLabelText {
    if (self.probeResultLabel == nil) {
        return;
    }
    if (self.probeRunning) {
        self.probeResultLabel.text = CLL(@"运行中…");
        return;
    }
    if (self.lastProbeFailed) {
        self.probeResultLabel.text = CLL(@"探针失败");
        return;
    }
    NSDictionary *data = self.lastProbePayload;
    if (![data isKindOfClass:[NSDictionary class]]) {
        self.probeResultLabel.text = CLL(@"尚未运行");
        return;
    }
    NSDictionary *summary = [data[@"summary"] isKindOfClass:[NSDictionary class]] ? data[@"summary"] : nil;
    if ([summary[@"any_effective"] boolValue]) {
        self.probeResultLabel.text = [NSString stringWithFormat:@"%@: %@",
                                      CLL(@"发现有效路径"),
                                      summary[@"best_path"] ?: @"-"];
    } else {
        self.probeResultLabel.text = [NSString stringWithFormat:@"%@: %@",
                                      CLL(@"未发现有效路径"),
                                      summary[@"dominant_failure"] ?: @"-"];
    }
}

- (NSString *)chargeControlProbeExportTextFromPayload:(NSDictionary *)payload {
    if (![payload isKindOfClass:[NSDictionary class]]) {
        return CLL(@"尚无探针结果");
    }
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:CLL(@"停充控制探针结果")];
    [lines addObject:[NSString stringWithFormat:@"device: %@", payload[@"device"] ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"sysver: %@", payload[@"sysver"] ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"jb_type: %@", payload[@"jb_type"] ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"use_smart: %@", payload[@"use_smart"] ?: @"-"]];
    NSDictionary *summary = [payload[@"summary"] isKindOfClass:[NSDictionary class]] ? payload[@"summary"] : @{};
    [lines addObject:[NSString stringWithFormat:@"any_effective: %@", summary[@"any_effective"] ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"best_path: %@", summary[@"best_path"] ?: @"-"]];
    [lines addObject:[NSString stringWithFormat:@"dominant_failure: %@", summary[@"dominant_failure"] ?: @"-"]];
    if (summary[@"power_note"]) {
        [lines addObject:[NSString stringWithFormat:@"power_note: %@", summary[@"power_note"]]];
    }
    [lines addObject:@""];
    [lines addObject:CLL(@"分项结果")];
    NSArray *results = [payload[@"results"] isKindOfClass:[NSArray class]] ? payload[@"results"] : @[];
    for (NSDictionary *item in results) {
        if (![item isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSMutableString *itemLine = [NSMutableString stringWithFormat:
            @"- %@ / %@ => %@ (write_ret=%@, prop_changed=%@, current_stopped=%@",
            item[@"service"] ?: @"-",
            item[@"path"] ?: @"-",
            item[@"verdict"] ?: @"-",
            item[@"write_ret"] ?: @"-",
            item[@"prop_changed"] ?: @"-",
            item[@"current_stopped"] ?: @"-"];
        if (item[@"current_baseline_not_charging"] != nil) {
            [itemLine appendFormat:@", current_baseline_not_charging=%@", item[@"current_baseline_not_charging"]];
        }
        if (item[@"restore_ret"] != nil) {
            [itemLine appendFormat:@", restore_ret=%@", item[@"restore_ret"]];
        }
        [itemLine appendString:@")"];
        [lines addObject:itemLine];
    }
    [lines addObject:@""];
    [lines addObject:CLL(@"完整 JSON")];
    NSError *err = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:&err];
    if (jsonData && !err) {
        NSString *json = [[NSString alloc] initWithData:jsonData encoding:NSUTF8StringEncoding];
        if (json.length > 0) {
            [lines addObject:json];
        }
    }
    return [lines componentsJoinedByString:@"\n"];
}

- (void)runChargeControlProbeTapped:(UITapGestureRecognizer *)tap {
    if (self.probeRunning) {
        return;
    }
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:CLL(@"运行停充控制探针")
                                                                     message:CLL(@"将尝试多种停充写法（每条观察约 2 秒）并自动恢复，整轮可能需要 1–2 分钟。请插着充电器运行。")
                                                              preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [confirm addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:CLL(@"运行") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        strongSelf.probeRunning = YES;
        strongSelf.probeResultLabel.text = CLL(@"运行中…");
        // Deep probe: 2000ms post-write observation so prop_only paths can show late current stop.
        [[CLAPIClient shared] runChargeControlProbeWithWaitMs:2000 restore:YES completion:^(NSDictionary * _Nullable response, NSError * _Nullable error) {
            dispatch_async(dispatch_get_main_queue(), ^{
                strongSelf.probeRunning = NO;
                if (error || response == nil || [response[@"status"] intValue] != 0) {
                    NSString *errMsg = error.localizedDescription
                        ?: [response[@"msg"] description]
                        ?: CLL(@"daemon 未响应");
                    strongSelf.lastProbeFailed = YES;
                    strongSelf.lastProbePayload = nil;
                    strongSelf.lastProbeSummaryText = [NSString stringWithFormat:@"%@\n%@", CLL(@"探针失败"), errMsg];
                    [strongSelf restoreProbeResultLabelText];
                    [strongSelf presentInfoAlertWithTitle:CLL(@"探针失败") message:errMsg];
                    return;
                }
                NSDictionary *data = [response[@"data"] isKindOfClass:[NSDictionary class]] ? response[@"data"] : nil;
                strongSelf.lastProbeFailed = NO;
                strongSelf.lastProbePayload = data;
                NSString *exportText = [strongSelf chargeControlProbeExportTextFromPayload:data];
                strongSelf.lastProbeSummaryText = exportText;
                [strongSelf restoreProbeResultLabelText];
            });
        }];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)copyChargeControlProbeResultTapped:(UITapGestureRecognizer *)tap {
    NSString *text = self.lastProbeSummaryText;
    if (text.length == 0) {
        [self presentInfoAlertWithTitle:CLL(@"尚无结果") message:CLL(@"请先运行停充控制探针。")];
        return;
    }
    [UIPasteboard generalPasteboard].string = text;
    [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"探针结果已复制到剪贴板。")];
}

- (void)copyDiagnosticSummaryTapped:(UITapGestureRecognizer *)tap {
    NSString *summary = [self diagnosticSummaryTextForManager:[CLBatteryManager shared]];
    [UIPasteboard generalPasteboard].string = summary ?: @"";
    [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"诊断摘要已复制到剪贴板。")];
}

- (void)exportPolicyEventTimelineTapped:(UITapGestureRecognizer *)tap {
    NSString *text = [self policyEventHistoryExportTextForManager:[CLBatteryManager shared]];
    UIActivityViewController *controller = [[UIActivityViewController alloc] initWithActivityItems:@[text ?: @""] applicationActivities:nil];
    controller.popoverPresentationController.sourceView = tap.view ?: self.view;
    controller.popoverPresentationController.sourceRect = tap.view ? tap.view.bounds : self.view.bounds;
    [self presentViewController:controller animated:YES completion:nil];
}

- (void)copyCalibrationChecklistTapped:(UITapGestureRecognizer *)tap {
    NSString *summary = [self calibrationChecklistTextForManager:[CLBatteryManager shared]];
    [UIPasteboard generalPasteboard].string = summary ?: @"";
    [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"真机长测与校准模板已复制到剪贴板。")];
}

#pragma mark - MCL 诊断（iOS 17+ 80% 限制）

- (void)refreshMCLDiagnostics {
    __weak typeof(self) weakSelf = self;
    [[CLAPIClient shared] getMCLDiagnosticsWithCompletion:^(NSDictionary *response, NSError *error) {
        __strong typeof(self) self = weakSelf;
        if (!self) return;
        if (error != nil || ![response isKindOfClass:[NSDictionary class]]) {
            return;
        }
        NSDictionary *diag = response[@"data"];
        if (![diag isKindOfClass:[NSDictionary class]]) {
            return;
        }
        self.lastMCLDiagnostics = diag;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self applyMCLDiagnosticsToLabels:diag];
        });
    }];
}

- (NSString *)mclVerdictText:(NSString *)verdict {
    if ([verdict isEqualToString:@"healthy_enabled"]) return CLL(@"一致启用（健康）");
    if ([verdict isEqualToString:@"healthy_disabled"]) return CLL(@"一致停用（健康）");
    if ([verdict isEqualToString:@"disconnected"]) return CLL(@"脱节");
    if ([verdict isEqualToString:@"pref_lost"]) return CLL(@"偏好丢失");
    if ([verdict isEqualToString:@"unsupported"]) return CLL(@"不支持");
    return verdict.length ? verdict : @"--";
}

// 层1 单键渲染：显式区分「键不存在」与「读取失败」（delta spec 场景 2）
- (NSString *)mclLayer1KeyText:(NSDictionary *)diag key:(NSString *)key {
    NSDictionary *layer1 = diag[@"layer1"] ?: @{};
    NSDictionary *states = layer1[@"states"] ?: @{};
    NSDictionary *values = layer1[@"values"] ?: @{};
    int state = [states[key] intValue];   // 0=missing 1=found 2=read_failed（CLMCLPrefReadState）
    if (state == 2) return CLL(@"读取失败");
    if (state == 0) return CLL(@"键不存在");
    id value = values[key];
    if (value == nil) return @"--";
    return [NSString stringWithFormat:@"%@", value];
}

- (void)applyMCLDiagnosticsToLabels:(NSDictionary *)diag {
    if (![diag[@"supported"] boolValue]) {
        [self updateDiagnosticValue:CLL(@"不支持") forKey:@"mcl_verdict"];
        for (NSString *key in @[@"mcl_domain", @"mcl_l1_feature", @"mcl_l1_token", @"mcl_l1_limit", @"mcl_l2", @"mcl_l3", @"mcl_gate", @"mcl_gate_override"]) {
            [self updateDiagnosticValue:@"--" forKey:key];
        }
        return;
    }
    [self updateDiagnosticValue:[self mclVerdictText:diag[@"verdict"]] forKey:@"mcl_verdict"];
    [self updateDiagnosticValue:(diag[@"domain"] ?: @"--") forKey:@"mcl_domain"];
    [self updateDiagnosticValue:[self mclLayer1KeyText:diag key:@"MCLFeatureState"] forKey:@"mcl_l1_feature"];
    [self updateDiagnosticValue:[self mclLayer1KeyText:diag key:@"chargeLimitToken"] forKey:@"mcl_l1_token"];
    NSString *limits = [NSString stringWithFormat:@"%@ / %@",
                        [self mclLayer1KeyText:diag key:@"mclLimitValue"],
                        [self mclLayer1KeyText:diag key:@"mclTargetSoC"]];
    [self updateDiagnosticValue:limits forKey:@"mcl_l1_limit"];
    NSDictionary *layer2 = diag[@"layer2"] ?: @{};
    NSString *l2 = [NSString stringWithFormat:@"MCL=%@ OBC=%d",
                    [layer2[@"mcl_enabled"] boolValue] ? @"YES" : @"NO",
                    [layer2[@"obc_status"] intValue]];
    [self updateDiagnosticValue:l2 forKey:@"mcl_l2"];
    NSDictionary *layer3 = diag[@"layer3"] ?: @{};
    NSString *l3 = [NSString stringWithFormat:@"%@%@",
                    layer3[@"evidence_grade"] ?: @"--",
                    [layer3[@"present"] boolValue] ? @" (present)" : @""];
    [self updateDiagnosticValue:l3 forKey:@"mcl_l3"];
    // mcl-override-key-repair:覆盖模式独立行（AC3 双层并列,不与真实值混淆）
    // 主判据 = 覆盖键在场(keys_present,读 PowerUI 偏好域),而非 CL 维持标志。
    NSDictionary *gateOverride = [diag[@"gate_override"] isKindOfClass:[NSDictionary class]] ? diag[@"gate_override"] : nil;
    BOOL keysPresent = [gateOverride[@"keys_present"] boolValue];
    BOOL maintainerOn = [gateOverride[@"enabled"] boolValue];
    if (keysPresent) {
        [self updateDiagnosticValue:(maintainerOn ? CLL(@"生效中（维持器兜底）") : CLL(@"生效中")) forKey:@"mcl_gate_override"];
    } else if (maintainerOn) {
        [self updateDiagnosticValue:CLL(@"键缺失（维持器下周期补写）") forKey:@"mcl_gate_override"];
    } else {
        [self updateDiagnosticValue:CLL(@"未启用") forKey:@"mcl_gate_override"];
    }
    // 覆盖键在场 = 中和门被旁路 = 实际限充决策不走真实 DOD0 年龄。
    BOOL overrideActive = keysPresent;
    // mcl-gate-auto-clear:中和门状态 + 计量数据空转时长(用户可读)
    NSDictionary *gate = [diag[@"mitigation_gate"] isKindOfClass:[NSDictionary class]] ? diag[@"mitigation_gate"] : nil;
    if (gate == nil) {
        [self updateDiagnosticValue:@"--" forKey:@"mcl_gate"];
        return;
    }
    if (overrideActive) {
        // 覆盖键在场:中和门已被旁路,mitigation_gate 的 will_neutralize 仍按真实
        // 时间戳计算,但不再反映实际限充决策——如实双层展示(AC3),不用「被中和」误导。
        if (gate[@"dod0_age_days"] == nil) {
            [self updateDiagnosticValue:CLL(@"覆盖模式生效中（门已旁路）") forKey:@"mcl_gate"];
            return;
        }
        double dod0AgeReal = [gate[@"dod0_age_days"] doubleValue];
        NSString *gateText = [NSString stringWithFormat:CLL(@"覆盖模式生效中（真实空转 %.1f 天，门已旁路）"), dod0AgeReal];
        [self updateDiagnosticValue:gateText forKey:@"mcl_gate"];
        return;
    }
    BOOL neutralized = [gate[@"will_neutralize"] boolValue];
    if (gate[@"dod0_age_days"] == nil) {
        // 纯 QMax/满充判据命中（域里没有 DOD0 数据）时不伪造「0.0 天」。
        [self updateDiagnosticValue:(neutralized ? CLL(@"已空转（限制被中和）") : CLL(@"正常"))
                            forKey:@"mcl_gate"];
        return;
    }
    double dod0Age = [gate[@"dod0_age_days"] doubleValue];
    if (neutralized) {
        NSString *gateText = [NSString stringWithFormat:CLL(@"已空转 %.1f 天（限制被中和）"), dod0Age];
        if (dod0Age >= 18.0) {
            gateText = [gateText stringByAppendingFormat:@"%@", CLL(@"；点「强制修复 80% 限制」将自动清理")];
        }
        [self updateDiagnosticValue:gateText forKey:@"mcl_gate"];
    } else {
        NSString *gateText = [NSString stringWithFormat:CLL(@"正常（空转 %.1f 天）"), dod0Age];
        [self updateDiagnosticValue:gateText forKey:@"mcl_gate"];
    }
}

- (void)copyMCLDiagnosticsTapped:(UITapGestureRecognizer *)tap {
    NSDictionary *diag = self.lastMCLDiagnostics;
    if (diag == nil) {
        [self presentInfoAlertWithTitle:CLL(@"尚无结果") message:CLL(@"请等待 MCL 诊断刷新完成。")];
        return;
    }
    // v1.17.1 回灌：MCL 诊断 JSON 内附最近一次强制修复完整响应（键名 last_repair），
    // 失败分支的 before/after/force_enable_ok/layer2 读回一并随报告回传。
    NSMutableDictionary *payload = [diag mutableCopy];
    if (self.lastMCLRepairResult != nil) {
        payload[@"last_repair"] = self.lastMCLRepairResult;
    }
    // mcl-raw-metering：把最近一次只读原始计量采样一并带出，便于与偏好值对照。
    if (self.lastRawMeteringResult != nil) {
        payload[@"last_raw_metering"] = self.lastRawMeteringResult;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    [UIPasteboard generalPasteboard].string = text ?: @"";
    [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"MCL 诊断报告已复制到剪贴板。")];
}

// 强制修复：二次确认 → repair_mcl_limit → 分层成败反馈 + 刷新诊断（Design Doc 3.5）
// [mcl-override-key-repair] 修复主路径改为覆盖键机制：写两域四键（mobile）+ 重启
// PowerUIAgent 一次，中和门永久旁路；维持器随覆盖模式开启自动兜底。可随时经
// 还原/卸载撤销。旧时间戳机制保留为配置回退（默认关）。
- (void)repairMCLLimitTapped:(UITapGestureRecognizer *)tap {
    UIAlertController *confirm = [UIAlertController alertControllerWithTitle:CLL(@"强制修复 80% 限制")
                                                                     message:CLL(@"将写入中和门覆盖键（电池学习数据年龄按 1 小时计）并重启充电服务一次，80% 限制随之恢复生效；真实电池数据不会被修改，可随时经「还原系统优化充电」撤销。健康设备不会改变当前选项。继续？")
                                                              preferredStyle:UIAlertControllerStyleAlert];
    [confirm addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [confirm addAction:[UIAlertAction actionWithTitle:CLL(@"执行修复") style:UIAlertActionStyleDestructive handler:^(UIAlertAction *action) {
        [self runMCLRepair];
    }]];
    [self presentViewController:confirm animated:YES completion:nil];
}

- (void)runMCLRepairCLIVerbFallbackWithCompletion:(void (^)(NSDictionary *result, NSError *error))completion {
    // [mcl-override-key-repair] 仅限流模式回退：daemon 不驻留，HTTP API 不可达——
    // 经一次性 root CLI 动词（repair_mcl）执行同一覆盖键修复序列，stdout 回传 JSON。
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *stdOut = nil;
        int rc = spawnDaemonCLIVerbCapture_C(@[@"repair_mcl"], &stdOut);
        dispatch_async(dispatch_get_main_queue(), ^{
            if (rc != 0) {
                NSError *err = [NSError errorWithDomain:@"CLRepairCLI" code:rc
                                                userInfo:@{NSLocalizedDescriptionKey:
                                                           [NSString stringWithFormat:@"repair_mcl CLI rc=%d", rc]}];
                completion(nil, err);
                return;
            }
            NSDictionary *parsed = nil;
            if (stdOut.length > 0) {
                NSData *data = [stdOut dataUsingEncoding:NSUTF8StringEncoding];
                parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            }
            if (![parsed isKindOfClass:[NSDictionary class]]) {
                NSError *err = [NSError errorWithDomain:@"CLRepairCLI" code:-1
                                                userInfo:@{NSLocalizedDescriptionKey:
                                                           CLL(@"修复输出无法解析（CLI 无有效 JSON）")}];
                completion(nil, err);
                return;
            }
            completion(parsed[@"data"] ?: parsed, nil);
        });
    });
}

- (void)runMCLRepair {
    [self setMCLRepairButtonEnabled:NO];
    __weak typeof(self) weakSelf = self;
    [[CLAPIClient shared] repairMCLLimitWithCompletion:^(NSDictionary *response, NSError *error) {
        __strong typeof(self) self = weakSelf;
        if (!self) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setMCLRepairButtonEnabled:YES];
            NSDictionary *result = (error == nil && [response isKindOfClass:[NSDictionary class]]) ? response[@"data"] : nil;
            if (![result isKindOfClass:[NSDictionary class]]) {
                // [mcl-override-key-repair] 仅限流模式 daemon 不驻留：HTTP 失败自动回退
                // 到一次性 CLI 动词（同一覆盖键修复实现），不再直接报“无法连接”。
                __weak typeof(self) weakSelf = self;
                [self runMCLRepairCLIVerbFallbackWithCompletion:^(NSDictionary *cliResult, NSError *cliError) {
                    __strong typeof(self) self = weakSelf;
                    if (!self) return;
                    [self setMCLRepairButtonEnabled:YES];
                    if (![cliResult isKindOfClass:[NSDictionary class]]) {
                        [self presentInfoAlertWithTitle:CLL(@"修复失败") message:CLL(@"无法连接守护进程")];
                        return;
                    }
                    self.lastMCLRepairResult = cliResult;
                    [self presentInfoAlertWithTitle:CLL(@"强制修复 80% 限制")
                                            message:[self mclRepairResultMessage:cliResult]];
                    [self refreshMCLDiagnostics];
                }];
                return;
            }
            self.lastMCLRepairResult = result;   // 供复制导出附 last_repair（v1.17.1 回灌）
            [self presentInfoAlertWithTitle:CLL(@"强制修复 80% 限制")
                                    message:[self mclRepairResultMessage:result]];
            [self refreshMCLDiagnostics];
        });
    }];
}

// 修复运行中禁点按钮（视觉反馈，与既有 daemon 修复行 tag 926 模式一致）
- (void)setMCLRepairButtonEnabled:(BOOL)enabled {
    for (UIView *card in self.mainStack.arrangedSubviews) {
        if (![card isKindOfClass:[CLAdvSettingsCard class]]) continue;
        CLAdvSettingsCard *mclCard = (CLAdvSettingsCard *)card;
        for (UIView *row in mclCard.contentStack.arrangedSubviews) {
            if (row.tag == CLAdvMCLRepairRowTag) {
                row.userInteractionEnabled = enabled;
                row.alpha = enabled ? 1.0 : 0.5;
            }
        }
    }
}

// 只读原始计量采样（mcl-raw-metering）：不写任何系统状态；结果只用于取证。
- (void)captureRawMeteringTapped:(UITapGestureRecognizer *)tap {
    [self runRawMeteringCapture];
}

- (void)runRawMeteringCapture {
    [self setRawMeteringRowEnabled:NO];
    __weak typeof(self) weakSelf = self;
    [[CLAPIClient shared] getRawBatteryMeteringWithCompletion:^(NSDictionary *response, NSError *error) {
        __strong typeof(self) self = weakSelf;
        if (!self) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setRawMeteringRowEnabled:YES];
            NSDictionary *result = (error == nil && [response isKindOfClass:[NSDictionary class]]) ? response[@"data"] : nil;
            if (![result isKindOfClass:[NSDictionary class]]) {
                [self presentInfoAlertWithTitle:CLL(@"采样失败") message:CLL(@"无法连接守护进程")];
                return;
            }
            // 与上一次采样对照：只在本次会话内保留，用于观察原始 DOD0 是否变化。
            NSMutableDictionary *annotated = [result mutableCopy];
            id currentDOD0 = result[@"comparison"][@"raw_dod0"];
            BOOL currentAvailable = (currentDOD0 != nil && currentDOD0 != (id)[NSNull null]);
            if (self.lastRawMeteringDOD0 != nil) {
                if (currentAvailable) {
                    BOOL changed = ![self.lastRawMeteringDOD0 isEqual:currentDOD0];
                    annotated[@"previous_capture"] = @{
                        @"raw_dod0": self.lastRawMeteringDOD0,
                        @"raw_dod0_changed": @(changed),
                    };
                } else {
                    // 本次原始值不可用：拿旧值比较会误报「已变化」，这里只记录不可比。
                    annotated[@"previous_capture"] = @{
                        @"raw_dod0": self.lastRawMeteringDOD0,
                        @"raw_dod0_changed": [NSNull null],
                        @"reason": @"current_unavailable",
                    };
                }
            }
            if (currentAvailable) {
                self.lastRawMeteringDOD0 = currentDOD0;
            }
            self.lastRawMeteringResult = annotated;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"原始计量采样")
                                                                           message:[self rawMeteringSummaryMessage:annotated]
                                                                    preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:CLL(@"复制 JSON") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
                [self copyRawMeteringJSON];
            }]];
            [alert addAction:[UIAlertAction actionWithTitle:CLL(@"完成") style:UIAlertActionStyleCancel handler:nil]];
            [self presentViewController:alert animated:YES completion:nil];
        });
    }];
}

- (void)setRawMeteringRowEnabled:(BOOL)enabled {
    for (UIView *card in self.mainStack.arrangedSubviews) {
        if (![card isKindOfClass:[CLAdvSettingsCard class]]) continue;
        CLAdvSettingsCard *mclCard = (CLAdvSettingsCard *)card;
        for (UIView *row in mclCard.contentStack.arrangedSubviews) {
            if (row.tag == CLAdvMCLRawMeteringRowTag) {
                row.userInteractionEnabled = enabled;
                row.alpha = enabled ? 1.0 : 0.5;
            }
        }
    }
}

- (NSString *)rawMeteringDOD0Text:(id)value {
    if (value == nil || value == (id)[NSNull null]) {
        return CLL(@"不可用");
    }
    if ([value isKindOfClass:[NSArray class]]) {
        NSArray *array = (NSArray *)value;
        if (array.count == 0) return @"[]";
        return [NSString stringWithFormat:@"%@ (%lu)", array[0], (unsigned long)array.count];
    }
    return [value description];
}

- (NSString *)rawMeteringSummaryMessage:(NSDictionary *)result {
    NSString *status = result[@"status"];
    if ([status isEqualToString:@"service_unavailable"]) {
        return CLL(@"未找到电池服务，采样失败。");
    }
    if (![status isEqualToString:@"ok"]) {
        return [NSString stringWithFormat:CLL(@"采样失败：%@"), status ?: @"unknown"];
    }
    NSDictionary *comparison = [result[@"comparison"] isKindOfClass:[NSDictionary class]] ? result[@"comparison"] : @{};
    NSDictionary *derived = result[@"preferences"][@"derived"];
    NSMutableString *message = [NSMutableString string];
    [message appendFormat:@"%@\n", [NSString stringWithFormat:CLL(@"原始 DOD0：%@"), [self rawMeteringDOD0Text:comparison[@"raw_dod0"]]]];
    [message appendFormat:@"%@\n", [NSString stringWithFormat:CLL(@"偏好 lastDOD0：%@"), [self rawMeteringDOD0Text:comparison[@"pref_lastDOD0"]]]];
    if (derived[@"dod0_age_days"] != nil) {
        [message appendFormat:@"%@\n", [NSString stringWithFormat:CLL(@"偏好时间戳空转：%.1f 天"), [derived[@"dod0_age_days"] doubleValue]]];
    }
    NSDictionary *previous = [result[@"previous_capture"] isKindOfClass:[NSDictionary class]] ? result[@"previous_capture"] : nil;
    id changedFlag = previous[@"raw_dod0_changed"];
    if ([changedFlag isKindOfClass:[NSNumber class]]) {
        [message appendFormat:@"%@\n", [changedFlag boolValue]
            ? CLL(@"与上次相比：原始 DOD0 已变化")
            : CLL(@"与上次相比：原始 DOD0 未变化")];
    } else if (previous != nil) {
        [message appendFormat:@"%@\n", CLL(@"本次原始 DOD0 不可用，未进行变化比较。")];
    }
    if (comparison[@"values_match"] != nil && comparison[@"values_match"] != (id)[NSNull null]) {
        [message appendFormat:@"%@\n", [comparison[@"values_match"] boolValue]
            ? CLL(@"原始值与偏好一致。")
            : CLL(@"原始值与偏好不一致：偏好尚未接住新值。")];
    }
    NSDictionary *proof = [result[@"readonly_proof"] isKindOfClass:[NSDictionary class]] ? result[@"readonly_proof"] : nil;
    id prefFlag = proof[@"preferences"][@"unchanged"];
    id procFlag = proof[@"powerui_agent"][@"unchanged"];
    if ([prefFlag isKindOfClass:[NSNumber class]] && [procFlag isKindOfClass:[NSNumber class]]) {
        BOOL prefSame = [prefFlag boolValue];
        BOOL processSame = [procFlag boolValue];
        [message appendFormat:@"%@\n", (prefSame && processSame)
            ? CLL(@"只读自证：偏好与进程均未变化")
            : CLL(@"只读自证：检测到变化，请检查")];
    } else if (proof != nil) {
        [message appendFormat:@"%@\n", CLL(@"只读自证：采样不可用（部分快照失败）")];
    }
    [message appendString:[self rawMeteringLearningSummary:result[@"learning"]]];
    [message appendString:[self rawMeteringSMCSummary:result[@"smc"]]];
    [message appendString:CLL(@"完整字段请复制 JSON 查看。")];
    return message;
}

// 计量学习状态摘要：按分组显示，标注来源与状态；缺失不伪造。
- (NSString *)rawMeteringLearningSummary:(NSDictionary *)learning {
    if (![learning isKindOfClass:[NSDictionary class]]) {
        return @"";
    }
    NSArray<NSString *> *groups = @[@"ocv", @"qmax", @"ra", @"dod", @"status"];
    NSDictionary<NSString *, NSString *> *groupTitles = @{
        @"ocv": CLL(@"OCV 组"),
        @"qmax": CLL(@"QMax 合格组"),
        @"ra": CLL(@"RA 组"),
        @"dod": CLL(@"DOD 补充组"),
        @"status": CLL(@"状态位组"),
    };
    // 每组只挑最关键的几个字段，其余在复制的 JSON 里。
    NSDictionary<NSString *, NSArray<NSString *> *> *groupFields = @{
        @"ocv": @[@"TimeSinceLastOCV", @"LTOCVRestCounter"],
        @"qmax": @[@"QmaxUpdateDisqualified", @"QmaxDisqualificationReason"],
        @"ra": @[@"RaUpdateDisqualified"],
        @"dod": @[@"PresentDOD"],
        @"status": @[@"StatusFlags", @"DriverStatusBits"],
    };
    NSMutableString *out = [NSMutableString string];
    for (NSString *group in groups) {
        NSDictionary *entries = learning[group];
        if (![entries isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSMutableArray *lines = [NSMutableArray array];
        for (NSString *field in groupFields[group]) {
            NSDictionary *entry = entries[field];
            if (![entry isKindOfClass:[NSDictionary class]]) {
                continue;
            }
            [lines addObject:[NSString stringWithFormat:@"    %@：%@", field,
                              [self rawMeteringLearningEntryText:entry]]];
        }
        if (lines.count == 0) {
            continue;
        }
        [out appendFormat:@"%@\n", groupTitles[group]];
        for (NSString *line in lines) {
            [out appendFormat:@"%@\n", line];
        }
    }
    if (out.length > 0) {
        [out insertString:[NSString stringWithFormat:@"%@\n", CLL(@"计量学习状态：")] atIndex:0];
    }
    return out;
}

// 单个学习字段的展示文本：值 + 来源；缺失/多来源/读取失败分别显示。
- (NSString *)rawMeteringLearningEntryText:(NSDictionary *)entry {
    NSString *status = entry[@"status"];
    if ([status isEqualToString:@"missing"]) {
        return CLL(@"未采集到");
    }
    // 值可能来自单一来源或多来源（按来源名嵌套）
    NSMutableArray *parts = [NSMutableArray array];
    for (NSString *key in entry.allKeys) {
        if ([key isEqualToString:@"status"] || [key isEqualToString:@"found_in"]
            || [key isEqualToString:@"searched"] || [key isEqualToString:@"read_failed_sources"]) {
            continue;
        }
        NSDictionary *hit = entry[key];
        if (![hit isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSString *path = hit[@"source_path"] ?: key;
        [parts addObject:[NSString stringWithFormat:@"%@=%@",
                          path, [self rawMeteringDOD0Text:hit[@"value"]]]];
    }
    NSString *valueText = parts.count > 0
        ? [parts componentsJoinedByString:CLL(@"，")]
        : CLL(@"未采集到");
    NSMutableArray *extra = [NSMutableArray array];
    if ([status isEqualToString:@"multi_source"]) {
        [extra addObject:CLL(@"多来源")];
    }
    NSArray *failed = entry[@"read_failed_sources"];
    if ([failed isKindOfClass:[NSArray class]] && failed.count > 0) {
        [extra addObject:CLL(@"部分来源读取失败")];
    }
    if (extra.count > 0) {
        return [NSString stringWithFormat:@"%@（%@）", valueText,
                [extra componentsJoinedByString:CLL(@"、")]];
    }
    return valueText;
}

// SMC 通道摘要（mcl-smc-gauge-probe）：可用结论 + 已知语义键值；完整键值在复制的 JSON 里。
- (NSString *)rawMeteringSMCSummary:(NSDictionary *)smc {
    if (![smc isKindOfClass:[NSDictionary class]]) {
        return @"";
    }
    NSMutableString *out = [NSMutableString string];
    if (![smc[@"available"] boolValue]) {
        NSString *reason = [smc[@"reason"] isKindOfClass:[NSString class]] ? smc[@"reason"] : nil;
        [out appendFormat:@"%@\n", [NSString stringWithFormat:CLL(@"SMC 通道不可用：%@"),
                                  reason.length > 0 ? reason : CLL(@"未知原因")]];
        return out;
    }
    NSDictionary *hints = @{
        @"chip_dod0": CLL(@"芯片 DOD0"),
        @"dod0_at_qualified_qmax": CLL(@"合格点 DOD0"),
        @"present_dod": CLL(@"PresentDOD"),
    };
    NSUInteger hits = [smc[@"key_hits"] isKindOfClass:[NSNumber class]] ? [smc[@"key_hits"] unsignedIntegerValue] : 0;
    NSUInteger attempted = [smc[@"key_count_attempted"] isKindOfClass:[NSNumber class]]
        ? [smc[@"key_count_attempted"] unsignedIntegerValue] : 0;
    [out appendFormat:@"%@\n", [NSString stringWithFormat:CLL(@"SMC 通道：可用，命中 %lu/%lu 键"),
                              (unsigned long)hits, (unsigned long)attempted]];
    // 摘要只展开带语义标注的键；其余命中键见复制 JSON。
    for (NSDictionary *row in smc[@"table_keys"]) {
        if (![row isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSString *hint = hints[[row objectForKey:@"semantic_hint"]];
        if (![hint isKindOfClass:[NSString class]]) {
            continue;
        }
        NSString *key = [row[@"key"] isKindOfClass:[NSString class]] ? row[@"key"] : @"";
        NSString *order = [row[@"byte_order_hit"] isKindOfClass:[NSString class]]
            ? [row[@"byte_order_hit"] isEqualToString:@"displayed"] ? CLL(@"显示序") : CLL(@"反转序")
            : CLL(@"未命中");
        NSString *valueText = [row[@"status"] isEqualToString:@"ok"]
            ? [NSString stringWithFormat:@"%@", row[@"value_hex"]]
            : CLL(@"未命中");
        [out appendFormat:@"    %@=%@（%@）\n", key, valueText, hint];
        if (![valueText isEqualToString:CLL(@"未命中")]) {
            [out appendString:[NSString stringWithFormat:@"        %@\n", order]];
        }
    }
    return out;
}

- (void)copyRawMeteringJSON {
    if (self.lastRawMeteringResult == nil) {
        [self presentInfoAlertWithTitle:CLL(@"尚无结果") message:CLL(@"请先采集原始计量数据。")];
        return;
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:self.lastRawMeteringResult options:NSJSONWritingPrettyPrinted error:nil];
    NSString *text = data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : @"";
    [UIPasteboard generalPasteboard].string = text ?: @"";
    [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"原始计量采样 JSON 已复制到剪贴板。")];
}

// 成功/失败/分支文案（Design Doc 3.4-⑥：三分支区分 + 重启建议；delta spec：分层证据展示）
- (NSString *)mclRepairResultMessage:(NSDictionary *)result {
    if ([result[@"unsupported"] boolValue]) {
        return CLL(@"设备不支持：需要 iOS 17 及以上。");
    }
    if ([result[@"busy"] boolValue]) {
        return CLL(@"修复被拒绝：有协调会话正在进行，请稍后再试。");
    }
    if ([result[@"action"] isEqualToString:@"kept"]) {
        return CLL(@"设备健康：已保持当前充电优化选项，未做任何修改。");
    }
    if ([result[@"success"] boolValue]) {
        return [NSString stringWithFormat:@"%@ (%@)",
                CLL(@"修复完成：80% 限制已重新下发，请插电充电验证。"),
                [self mclVerdictText:result[@"verdict_after"]]];
    }
    // failure_branch 为 Task 5 daemon 实际字段；failure_class 为协调上下文备份形状，回退兼容
    NSString *branch = result[@"failure_branch"] ?: result[@"failure_class"] ?: @"unknown";
    NSString *msg = [NSString stringWithFormat:@"%@ %@", CLL(@"修复失败。失败分支："), branch];
    if ([result[@"advice"] isEqualToString:@"reboot_and_retry"]) {
        msg = [msg stringByAppendingFormat:@"\n%@", CLL(@"建议：重启设备后重试。")];
    }
    // v1.17.2 受理推断（re-notes §7）：accepted_unverified（服务端已受理、代理内存
    // 已翻转，仅持久化证据不可得）时建议插电充电实测，而非重启。
    if ([result[@"advice"] isEqualToString:@"charge_test_now"]) {
        msg = [msg stringByAppendingFormat:@"\n%@", CLL(@"服务端已受理并持久化尝试，请插电充电实测 80%。")];
    }
    // 执行层物理证据（固件逆向 iPhone16,2 17.1 定案）：偏好与代理层全绿、服务端也已
    // 受理，但插电且电量已到上限时电流未被压低——限制并未真正生效。
    if ([branch isEqualToString:@"execution_layer_not_limited"]) {
        msg = [msg stringByAppendingFormat:@"\n%@",
               CLL(@"执行层未生效：已插电且电量达到上限，但电流未被压低（上限值被系统维护窗口中和或已被取消）。")];
    }
    // v1.17.3 中和门（第五轮真机定案主因）：DOD0/QMax/满充时间戳任一过阈值，engage
    // 即被系统中和为 101（官方校准逻辑，固件日志原话 charge to full）——重下发无效，
    // 必须先充满一次校准再重新 engage。
    if ([branch isEqualToString:@"engage_neutralized_mitigation"]) {
        msg = [msg stringByAppendingFormat:@"\n%@", CLL(@"电池校准数据已过期（DOD0/QMax 超阈值），系统在限制生效前会故意先充满校准。请先关闭 80% 上限，把电池用到 30% 以下并静置半小时，再充满一次到 100%，然后重新开启 80% 上限并拔插一次电源。")];
        NSDictionary *gate = result[@"after"][@"mitigation_gate"] ?: result[@"before"][@"mitigation_gate"];
        // 清理只刷新 DOD0：若 QMax/满充判据仍过期，门仍会被中和。此时不能显示
        // 「DOD0 已 X 天」和「满 18 天后再点」——两者都与真实原因不符。
        NSDictionary *clearDetail = result[@"gate_clear_detail"];
        BOOL gateCleared = [result[@"gate_cleared"] boolValue];
        NSArray *residual = clearDetail[@"gate_after"][@"residual_reasons"];
        BOOL hasResidual = [residual isKindOfClass:[NSArray class]] && residual.count > 0;
        // 触发过清理但未成功：不能声称「DOD0 已刷新」。
        if (!gateCleared && clearDetail.count > 0) {
            msg = [msg stringByAppendingFormat:@"\n%@",
                   CLL(@"自动清理未成功（写入或 PowerUIAgent 重启未确认），限制仍可能被中和；请按上面的校准流程手动处理。")];
            return msg;
        }
        if (gateCleared && hasResidual) {
            msg = [msg stringByAppendingFormat:@"\n%@",
                   CLL(@"DOD0 数据已刷新，但 QMax 或满充判据仍然过期，限制仍会被中和；请按上面的校准流程完成一次满充校准。")];
            return msg;
        }
        if ([gate isKindOfClass:[NSDictionary class]] && gate[@"dod0_age_days"] != nil) {
            msg = [msg stringByAppendingFormat:@"\n%@",
                   [NSString stringWithFormat:CLL(@"当前 DOD0 已 %.1f 天未校准（阈值 3 天）。"), [gate[@"dod0_age_days"] doubleValue]]];
            if ([gate[@"dod0_age_days"] doubleValue] < 18.0) {
                msg = [msg stringByAppendingFormat:@"\n%@",
                       CLL(@"空转满 18 天后再点「强制修复 80% 限制」将自动清理。")];
            }
        }
        return msg;
    }
    if ([result[@"advice"] isEqualToString:@"full_charge_calibration"]) {
        msg = [msg stringByAppendingFormat:@"\n%@", CLL(@"建议：先充满一次电池做校准，再重新开启 80% 上限。")];
    }
    if ([result[@"advice"] isEqualToString:@"re_engage_and_observe"]) {
        msg = [msg stringByAppendingFormat:@"\n%@", CLL(@"建议：保持插电观察数分钟，daemon 会自动重新下发；仍无效请重启后重试。")];
    }
    // v1.17.1 回灌证据：失败分支追加两行关键证据——服务端调用受理（force_enable_ok）
    // 与代理内存标志（修复后 after.layer2.mcl_enabled），真机回传时直接判读
    // 「服务端写没写 / 代理内存翻没翻」，不再只看 failure_branch 单值。
    msg = [msg stringByAppendingFormat:@"\nforce_enable_ok=%@\nafter.layer2.mcl_enabled=%@",
          [result[@"force_enable_ok"] boolValue] ? @"YES" : @"NO",
          [result[@"after"][@"layer2"][@"mcl_enabled"] boolValue] ? @"YES" : @"NO"];
    return msg;
}

- (void)refreshEnvironmentDiagnostics {
    NSString *policy = [self diagnosticSummaryTextForManager:[CLBatteryManager shared]];
    NSString *probe = self.lastProbeSummaryText;
    NSString *repair = [self repairSummaryTextForResult:self.lastRepairResult];
    __weak typeof(self) weakSelf = self;
    [CLDiagnosticCollector collectWithPolicySummary:policy
                                      probeSummary:probe
                                     repairSummary:repair
                                        completion:^(CLDiagnosticReport *report) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.lastDiagReport = report;
        [self applyDiagReportToLabels:report];
    }];
}

- (void)applyDiagReportToLabels:(CLDiagnosticReport *)report {
    CLDiagEnvironment *e = report.environment;
    CLDiagConnectivity *c = report.connectivity;
    CLDiagBatteryProbe *b = report.batteryProbe;
    [self updateDiagnosticValue:(e.deviceModel.length ? e.deviceModel : @"--") forKey:@"diag_device"];
    [self updateDiagnosticValue:(e.systemVersion.length ? e.systemVersion : @"--") forKey:@"diag_ios"];
    [self updateDiagnosticValue:(e.appVersion.length ? e.appVersion : @"--") forKey:@"diag_appver"];
    [self updateDiagnosticValue:(e.packageScheme.length ? e.packageScheme : @"--") forKey:@"diag_scheme"];
    [self updateDiagnosticValue:(e.jbType.length ? e.jbType : @"--") forKey:@"diag_jbtype"];
    [self updateDiagnosticValue:(c.daemonAlive ? @"YES" : @"NO") forKey:@"diag_daemon"];
    [self updateDiagnosticValue:(c.httpReachable ? @"YES" : @"NO") forKey:@"diag_http"];
    [self updateDiagnosticValue:(c.daemonUptimeText.length ? c.daemonUptimeText : @"N/A") forKey:@"diag_uptime"];
    [self updateDiagnosticValue:(b.serviceName.length ? b.serviceName : @"--") forKey:@"diag_service"];
    [self updateDiagnosticValue:[NSString stringWithFormat:@"%lu", (unsigned long)b.publishedKeys.count] forKey:@"diag_key_count"];
    BOOL capOK = [b.keyPresent[@"CurrentCapacity"] boolValue];
    [self updateDiagnosticValue:(c.httpReachable ? (capOK ? @"YES" : @"❌缺失") : @"--") forKey:@"diag_key_capacity"];
    [self updateDiagnosticValue:(c.httpReachable ? [NSString stringWithFormat:@"%ld", (long)b.iokitReturn] : @"--") forKey:@"diag_iokit"];
}

- (void)copyFullDiagnosticTapped:(UITapGestureRecognizer *)tap {
    NSString *policy = [self diagnosticSummaryTextForManager:[CLBatteryManager shared]];
    NSString *probe = self.lastProbeSummaryText;
    NSString *repair = [self repairSummaryTextForResult:self.lastRepairResult];
    __weak typeof(self) weakSelf = self;
    [CLDiagnosticCollector collectWithPolicySummary:policy
                                      probeSummary:probe
                                     repairSummary:repair
                                        completion:^(CLDiagnosticReport *report) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.lastDiagReport = report;
        [self applyDiagReportToLabels:report];
        NSString *text = [report markdownText] ?: @"";
        [UIPasteboard generalPasteboard].string = text;
        [self presentInfoAlertWithTitle:CLL(@"已复制") message:CLL(@"完整诊断已复制到剪贴板。")];
    }];
}

- (void)repairDaemonTapped {
    if (CLDaemonRepairRunning(self)) {
        return;
    }
    CLSetDaemonRepairRunning(self, YES);
    [self setRepairButtonEnabled:NO];
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *result = clRepairDaemonForApp_C() ?: @{};
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) {
                return;
            }
            CLSetDaemonRepairRunning(self, NO);
            [self setRepairButtonEnabled:YES];
            [self handleDaemonRepairResult:result];
        });
    });
}

// 修复运行中禁点修复按钮（视觉反馈）
- (void)setRepairButtonEnabled:(BOOL)enabled {
    UIView *row = [self copyRepairRow];
    if (!row) {
        return;
    }
    row.userInteractionEnabled = enabled;
    row.alpha = enabled ? 1.0 : 0.5;
    for (UIView *sub in row.subviews) {
        sub.alpha = enabled ? 1.0 : 0.5;
    }
}

// 在当前 repair 卡上定位「修复 daemon 启动」行（tag 926）
- (UIView *)copyRepairRow {
    for (UIView *v in self.repairCard.contentStack.arrangedSubviews) {
        if (v.tag == 926) {
            return v;
        }
    }
    return nil;
}

- (void)handleDaemonRepairResult:(NSDictionary *)result {
    self.lastRepairResult = result;
    NSString *verdict = result[@"repair_result"] ?: @"";
    NSString *msg;
    if ([verdict isEqualToString:@"recovered"]) {
        msg = CLL(@"修复完成：daemon 已在线");
    } else if ([verdict isEqualToString:@"already_up"]) {
        msg = CLL(@"daemon 已在运行");
    } else if ([verdict isEqualToString:@"path_missing"]) {
        msg = CLL(@"未找到 daemon 二进制，请重装包");
    } else {
        NSInteger r = [result[@"root_spawn_rc"] integerValue];
        NSInteger nr = [result[@"nonroot_spawn_rc"] integerValue];
        msg = [NSString stringWithFormat:@"%@ root=%@ nonroot=%@",
               CLL(@"仍不在线（见下方诊断报告）"),
               CLDiagErrnoLabel(r), CLDiagErrnoLabel(nr)];
    }
    if (![result[@"log_tail"] length]) {
        msg = [msg stringByAppendingString:[NSString stringWithFormat:@"\n%@", CLL(@"日志为空：未进 serve 或不可读")]];
    }
    [self presentInfoAlertWithTitle:CLL(@"修复") message:msg];
    [self refreshEnvironmentDiagnostics];
}

// 把最近一次修复结果格式化成诊断报告里的「最近修复尝试」段。
// 含 verdict / spawn rc / 端口前后变化 / launchctl rc，便于离线定位 spawn 失败 vs 端口未开 vs launchctl 失败。
- (NSString *)repairSummaryTextForResult:(NSDictionary *)result {
    if (![result isKindOfClass:[NSDictionary class]]) {
        return @"";
    }
    NSString *verdict = result[@"repair_result"] ?: @"";
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    [lines addObject:[NSString stringWithFormat:@"结果: %@", verdict.length ? verdict : @"(未知)"]];
    [lines addObject:[NSString stringWithFormat:@"初始端口: %@",
        [result[@"initial_port_open"] boolValue] ? @"YES" : @"NO"]];
    if (result[@"kill_rc"]) {
        [lines addObject:[NSString stringWithFormat:@"killall: %@ rc=%@",
            CLSanitizePathForDiag(result[@"killall_path"]),
            CLDiagErrnoLabel([result[@"kill_rc"] integerValue])]];
    }
    if (result[@"root_spawn_rc"]) {
        [lines addObject:[NSString stringWithFormat:@"root spawn rc: %@",
            CLDiagErrnoLabel([result[@"root_spawn_rc"] integerValue])]];
        [lines addObject:[NSString stringWithFormat:@"root spawn PID: %@",
            result[@"root_spawn_pid"] ?: @(-1)]];
    }
    if (result[@"nonroot_spawn_rc"]) {
        [lines addObject:[NSString stringWithFormat:@"nonroot spawn rc: %@",
            CLDiagErrnoLabel([result[@"nonroot_spawn_rc"] integerValue])]];
        [lines addObject:[NSString stringWithFormat:@"nonroot spawn PID: %@",
            result[@"nonroot_spawn_pid"] ?: @(-1)]];
    }
    if (result[@"port_after_spawn"]) {
        [lines addObject:[NSString stringWithFormat:@"spawn 后端口: %@",
            [result[@"port_after_spawn"] boolValue] ? @"YES" : @"NO"]];
    }
    if (result[@"child_pid"]) {
        BOOL childAlive = [result[@"child_alive"] boolValue];
        NSInteger childExit = [result[@"child_exit_code"] integerValue];
        NSInteger childSignal = [result[@"child_signal"] integerValue];
        NSInteger childWaitErrno = [result[@"child_wait_errno"] integerValue];
        NSInteger childProbeErrno = [result[@"child_probe_errno"] integerValue];
        NSString *childState = childAlive ? @"alive" :
            (childExit >= 0 ? [NSString stringWithFormat:@"exited(%ld)", (long)childExit] :
             (childSignal >= 0 ? [NSString stringWithFormat:@"signaled(%ld)", (long)childSignal] :
              [NSString stringWithFormat:@"unknown(wait errno=%@ probe errno=%@)",
               CLDiagErrnoLabel(childWaitErrno), CLDiagErrnoLabel(childProbeErrno)]));
        [lines addObject:[NSString stringWithFormat:@"子进程 PID:       %@", result[@"child_pid"]]];
        [lines addObject:[NSString stringWithFormat:@"子进程状态:      %@ wait=%@",
            childState, result[@"child_wait_status"] ?: @(-1)]];
        [lines addObject:[NSString stringWithFormat:@"子进程仍存活:    %@",
            childAlive ? @"YES" : @"NO"]];
    }
    if (result[@"launchctl_attempted"]) {
        if ([result[@"launchctl_attempted"] boolValue]) {
            [lines addObject:[NSString stringWithFormat:@"launchctl rc: %@",
                CLDiagErrnoLabel([result[@"launchctl_rc"] integerValue])]];
            [lines addObject:[NSString stringWithFormat:@"launchctl bootout rc: %@",
                CLDiagErrnoLabel([result[@"launchctl_bootout_rc"] integerValue])]];
            NSString *lout = result[@"launchctl_out"];
            if ([lout isKindOfClass:[NSString class]] && lout.length > 0) {
                NSString *oneLine = [[lout componentsSeparatedByString:@"\n"]
                                     componentsJoinedByString:@" ⏎ "];
                [lines addObject:[NSString stringWithFormat:@"launchctl 输出: %@",
                    CLRedactJBRootTokens(oneLine)]];
            }
        } else {
            [lines addObject:@"launchctl: 未尝试"];
        }
    }
    if ([result[@"launchctl_print_attempted"] boolValue] && result[@"launchctl_print_rc"]) {
        [lines addObject:[NSString stringWithFormat:@"launchctl print rc: %@",
            CLDiagErrnoLabel([result[@"launchctl_print_rc"] integerValue])]];
        NSString *safePrintOut = CLSanitizeLaunchctlPrintOutput(result[@"launchctl_print_out"]);
        if (safePrintOut.length > 0) {
            [lines addObject:[NSString stringWithFormat:@"launchctl print: %@", safePrintOut]];
        }
    }
    if (result[@"launchctl_path"]) {
        [lines addObject:[NSString stringWithFormat:@"launchctl 命令:   %@ (%@)",
            CLSanitizePathForDiag(result[@"launchctl_path"]),
            [result[@"launchctl_exists"] boolValue] ? @"存在" : @"不存在"]];
    }
    if (result[@"launchctl_path_candidates"]) {
        NSArray *launchctlCandidates = [result[@"launchctl_path_candidates"] isKindOfClass:[NSArray class]] ? result[@"launchctl_path_candidates"] : @[];
        NSMutableArray *safeLaunchctlCandidates = [NSMutableArray array];
        for (NSString *path in launchctlCandidates) {
            [safeLaunchctlCandidates addObject:CLSanitizePathForDiag(path)];
        }
        [lines addObject:[NSString stringWithFormat:@"launchctl 候选:   %@", safeLaunchctlCandidates.count ? [safeLaunchctlCandidates componentsJoinedByString:@" | "] : @"(无)"]];
    }
    if (result[@"plist_candidates"]) {
        NSArray *plistCandidates = [result[@"plist_candidates"] isKindOfClass:[NSArray class]] ? result[@"plist_candidates"] : @[];
        NSArray *plistExisting = [result[@"plist_existing"] isKindOfClass:[NSArray class]] ? result[@"plist_existing"] : @[];
        NSMutableArray *safeCandidates = [NSMutableArray array];
        for (NSString *path in plistCandidates) {
            [safeCandidates addObject:CLSanitizePathForDiag(path)];
        }
        NSMutableArray *safeExisting = [NSMutableArray array];
        for (NSString *path in plistExisting) {
            [safeExisting addObject:CLSanitizePathForDiag(path)];
        }
        [lines addObject:[NSString stringWithFormat:@"plist 候选:       %@", safeCandidates.count ? [safeCandidates componentsJoinedByString:@" | "] : @"(无)"]];
        [lines addObject:[NSString stringWithFormat:@"plist 存在:       %@", safeExisting.count ? [safeExisting componentsJoinedByString:@" | "] : @"(无)"]];
    }
    [lines addObject:[NSString stringWithFormat:@"最终端口: %@",
        [result[@"final_port_open"] boolValue] ? @"YES" : @"NO"]];
    return [lines componentsJoinedByString:@"\n"];
}

- (void)updateDiagnosticValues {
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSString *smartChargeCode = [NSString stringWithFormat:@"%ld", (long)manager.smartChargeStatus];
    // 仅限流模式：先刷活数据（内核态通道/探针/污染），诊断行才不是陈旧 KV
    if (manager.operationMode == CLOperationModeLimitOnly) {
        [manager refreshDirectSessionState];
    }

    [self updateDiagnosticValue:CLDebugValueWithRaw(CLPolicyStateLabel(manager.policyState), manager.policyState) forKey:@"policy_state"];
    [self updateDiagnosticValue:CLDebugValueWithRaw(CLPolicyReasonLabel(manager.policyReason), manager.policyReason) forKey:@"policy_reason"];
    [self updateDiagnosticValue:CLTimestampLabel(manager.lastPolicyChangeTime) forKey:@"last_policy_change_time"];
    [self updateDiagnosticValue:CLDebugValueWithRaw(CLPolicyReasonLabel(manager.lastPolicyChangeReason), manager.lastPolicyChangeReason) forKey:@"last_policy_change_reason"];
    [self updateDiagnosticValue:(manager.chargeCommandEnabled ? CLL(@"允许充电") : CLL(@"保持停止")) forKey:@"charge_command"];
    [self updateDiagnosticValue:CLTimestampLabel(manager.lastChargeCommandTime) forKey:@"last_charge_command_time"];
    [self updateDiagnosticValue:(manager.predictiveChargingInhibitActive ? CLL(@"已启用") : CLL(@"未启用")) forKey:@"predictive_inhibit"];
    [self updateDiagnosticValue:CLDebugValueWithRaw(CLSmartChargeStatusLabel(manager.smartChargeStatus, manager.smartChargeManagedByDaemon), smartChargeCode) forKey:@"smart_charge_status"];
    [self updateDiagnosticValue:CLYesNoLabel(manager.smartChargeManagedByDaemon) forKey:@"smart_charge_managed"];
    [self updateDiagnosticValue:[self smartChargeOriginalStatusTextForManager:manager] forKey:@"smart_charge_original_status"];
    [self updateDiagnosticValue:[self smartChargeCoordinationSessionTextForManager:manager] forKey:@"smart_charge_coordination_session"];
    [self updateDiagnosticValue:[self smartChargeCoordinationStartTimeTextForManager:manager] forKey:@"smart_charge_coordination_start_time"];
    [self updateDiagnosticValue:CLTimestampLabel(manager.lastInflowCommandTime) forKey:@"last_inflow_command_time"];

    // 生效验证诊断（design D5）：区分"已配置"与"已生效"。
    [self updateDiagnosticValue:(manager.thermalConfigMode ?: @"off") forKey:@"thermal_config_mode"];
    NSString *thermalApplyStatus = manager.thermalApplyStatus;
    NSString *thermalApplyLabel = CLL(@"未知");
    if ([thermalApplyStatus isEqualToString:@"applied"]) {
        thermalApplyLabel = CLL(@"已生效");
    } else if ([thermalApplyStatus isEqualToString:@"unverified"]) {
        thermalApplyLabel = CLL(@"未生效");
    }
    [self updateDiagnosticValue:thermalApplyLabel forKey:@"thermal_apply_status"];
    // 来源与时间（D3 诚实诊断）：app-probe=App 活探针当前判定；daemon-probe=daemon KV
    NSString *sourceLabel = CLL(@"未知");
    if ([manager.thermalApplySource isEqualToString:@"app-probe"]) {
        sourceLabel = CLL(@"App 探针");
    } else if ([manager.thermalApplySource isEqualToString:@"daemon-probe"]) {
        sourceLabel = CLL(@"daemon 探针");
    }
    [self updateDiagnosticValue:sourceLabel forKey:@"thermal_apply_source"];
    [self updateDiagnosticValue:(manager.thermalApplyCheckedAt > 0 ? CLTimestampLabel(manager.thermalApplyCheckedAt) : CLL(@"未知")) forKey:@"thermal_apply_checked_at"];
    [self updateDiagnosticValue:(manager.externalSimulationSource ?: CLL(@"无")) forKey:@"external_simulation"];
    // D5 启动重建结果（失败可见性闭环）：未触发=—，ok=成功，spawn_failed_N=失败
    NSString *reestablishStatus = manager.limitOnlyReestablishStatus;
    NSString *reestablishLabel = @"—";
    if ([reestablishStatus isEqualToString:@"ok"]) {
        reestablishLabel = CLL(@"成功");
    } else if ([reestablishStatus hasPrefix:@"spawn_failed"]) {
        reestablishLabel = CLDebugValueWithRaw(CLL(@"失败"), reestablishStatus);
    }
    [self updateDiagnosticValue:reestablishLabel forKey:@"limit_only_reestablish"];

    [self updateDiagnosticValue:[self holdIntervalTextForManager:manager] forKey:@"hold_interval"];
    [self updateDiagnosticValue:[self holdTargetTextForManager:manager] forKey:@"hold_target"];
    [self updateDiagnosticValue:[self holdBandTextForManager:manager] forKey:@"hold_band"];
    [self updateDiagnosticValue:[self holdLowerBoundTextForManager:manager] forKey:@"hold_lower_bound"];

    [self updateDiagnosticValue:[NSString stringWithFormat:@"%ld%%", (long)manager.currentCapacity] forKey:@"current_capacity"];
    [self updateDiagnosticValue:[NSString stringWithFormat:@"%.1f°C", manager.temperature] forKey:@"temperature"];
    [self updateDiagnosticValue:[NSString stringWithFormat:@"%ld mA", (long)manager.amperage] forKey:@"amperage"];
    [self updateDiagnosticValue:[NSString stringWithFormat:@"%ld mA", (long)manager.instantAmperage] forKey:@"instant_amperage"];
    [self updateDiagnosticValue:CLYesNoLabel(manager.isCharging) forKey:@"is_charging"];
    [self updateDiagnosticValue:(manager.externalConnected ? CLL(@"已连接") : CLL(@"未连接")) forKey:@"external_connected"];
    [self updateDiagnosticValue:CLYesNoLabel(manager.externalChargeCapable) forKey:@"external_charge_capable"];
    [self updateDiagnosticValue:[self adapterNameTextForManager:manager] forKey:@"adapter_name"];
    [self updateDiagnosticValue:[self adapterWattsTextForManager:manager] forKey:@"adapter_watts"];
    [self updateDiagnosticValue:[self powerSourceKindTextForManager:manager] forKey:@"power_source_kind"];
    [self updateDiagnosticValue:[self recentPolicyTransitionsTextForManager:manager] forKey:@"policy_transition_history"];
    [self updateDiagnosticValue:[self policyEventHistoryTextForManager:manager] forKey:@"policy_event_history"];
}

// 导出诊断快照（fix-thermal-limit-live-loop D1）：组装 App 可观测面写入可分享文件。
// 内容=采集时间 + 来源标注（App 视角）+ 双通道内核态及解码 + thermalState + 会话档位
// 与验证状态 + 污染检测 + 共享存储仅限流配置。不依赖 daemon 存活，不改任何状态。
// （2026-10-05 崩溃修复：方法必须与导出按钮同在 CLPolicyDiagnosticsViewController——
// 曾误落在文件末尾的 CLAdvancedSettingsViewController，点按触发 unrecognized selector。）
- (void)exportThermalDiagnosticsSnapshot {
    CLBatteryManager *manager = [CLBatteryManager shared];
    [manager refreshDirectSessionState];
    NSDate *now = [NSDate date];
    NSString *verifyState = @"unknown";
    switch (manager.limitOnlyVerifyState) {
        case CLLimitOnlyVerifyVerifying: verifyState = @"verifying"; break;
        case CLLimitOnlyVerifyApplied: verifyState = @"applied"; break;
        case CLLimitOnlyVerifyFailed: verifyState = @"failed"; break;
        default: verifyState = @"unknown"; break;
    }
    NSDictionary *snapshot = @{
        @"face": @"App",
        @"collected_at": @((NSInteger)[now timeIntervalSince1970]),
        @"collected_at_text": [now description],
        @"operation_mode": @(manager.operationMode),
        @"apply_channel": ({
            uint64_t applyRaw = 0;
            BOOL applyRead = CLThermalReadApplyChannel(&applyRaw); // 内核态直读（D1 修复：非配置派生值）
            @{
                @"read": @(applyRead),
                @"raw": @(applyRaw),
                @"mode": CLThermalModeName(applyRaw),
            };
        }),
        @"session_channel": @{
            @"read": @(manager.sessionChannelMode != nil), // nil ⇔ 读取失败（成功时恒有解码值）
            @"enabled": @(manager.sessionChannelEnabled),
            @"mode": manager.sessionChannelMode ?: @"unreadable",
        },
        @"thermal_state": ({
            // 集成审查修复（2026-10-05）：本进程活读——daemon 镜像键在仅限流模式下
            // 恒 off（get_conf 不再合成），用镜像会与同快照内活探针自相矛盾
            NSProcessInfoThermalState st = NSProcessInfo.processInfo.thermalState;
            [self thermalModeText:(st == NSProcessInfoThermalStateNominal ? CLThermalModeNominal :
                                     st == NSProcessInfoThermalStateFair ? CLThermalModeLight :
                                     st == NSProcessInfoThermalStateSerious ? CLThermalModeModerate :
                                     st == NSProcessInfoThermalStateCritical ? CLThermalModeHeavy : CLThermalModeOff)];
        }),
        @"thermal_config_mode": manager.thermalConfigMode ?: @"off",
        @"thermal_apply": @{
            @"status": manager.thermalApplyStatus ?: @"unknown",
            @"source": manager.thermalApplySource ?: @"unknown",
            @"checked_at": @(manager.thermalApplyCheckedAt),
        },
        @"limit_only": @{
            @"enabled": @(manager.operationMode == CLOperationModeLimitOnly),
            @"level": manager.limitOnlyLevel ?: @"off",
            @"verify_state": verifyState,
            @"applied": @(manager.limitOnlyApplied),
            @"session_enabled_kv": @(manager.limitOnlySessionEnabled),
            @"plugged": @(manager.directPlugConnected),
            @"reestablish_status": manager.limitOnlyReestablishStatus ?: @"not_triggered",
        },
        @"external_simulation": manager.externalSimulationSource ?: [NSNull null],
        @"daemon_alive": @(manager.daemonAlive),
    };
    NSError *jsonError = nil;
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:snapshot options:NSJSONWritingPrettyPrinted error:&jsonError];
    if (jsonData == nil) {
        return;
    }
    NSString *fileName = [NSString stringWithFormat:@"cl-thermal-diag-%ld.json", (long)[now timeIntervalSince1970]];
    NSString *filePath = [NSTemporaryDirectory() stringByAppendingPathComponent:fileName];
    [jsonData writeToFile:filePath atomically:YES];
    NSURL *fileURL = [NSURL fileURLWithPath:filePath];
    UIActivityViewController *activity = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL]
                                                                              applicationActivities:nil];
    UIViewController *presenter = self.navigationController ?: self;
    [presenter presentViewController:activity animated:YES completion:nil];
}

- (NSString *)thermalModeText:(CLThermalMode)mode {
    switch (mode) {
        case CLThermalModeNominal: return @"nominal";
        case CLThermalModeLight: return @"light";
        case CLThermalModeModerate: return @"moderate";
        case CLThermalModeHeavy: return @"heavy";
        default: return @"off";
    }
}

@end

#pragma mark - 高级设置控制器

@interface CLAdvancedSettingsViewController : UIViewController
@property (nonatomic, strong) UIScrollView *scrollView;
@property (nonatomic, strong) UIStackView *mainStack;
@property (nonatomic, strong) NSTimer *thermalScopeTimer; // 「当前生效」行轮询（仅本页可见期间）
@property (nonatomic, assign) BOOL accChargeExpanded;
- (BOOL)isHoldSuppressedBySystemCapacityControlForManager:(CLBatteryManager *)manager;
- (BOOL)isHoldControlAvailableForManager:(CLBatteryManager *)manager;
- (NSString *)holdUnavailableReasonForManager:(CLBatteryManager *)manager;
@end

@implementation CLAdvancedSettingsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    
    CLApplyLanguageFromSettings();
    self.title = CLL(@"充电高级");
    self.view.backgroundColor = [UIColor systemGroupedBackgroundColor];
    
    if (@available(iOS 13.0, *)) {
        self.navigationController.navigationBar.prefersLargeTitles = NO;
    }
    
    [self setupScrollView];
    [self setupContent];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(languageDidChange)
                                                 name:CLAppLanguageDidChangeNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(configDidUpdate)
                                                 name:CLConfigDidUpdateNotification
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(applyMasterSwitchLockState)
                                                 name:CLDaemonStatusDidChangeNotification
                                               object:nil];
    // thermal-sim-settings：「当前生效」行随电池轮询活刷新（daemon 的 ThermalActiveScope）
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(batteryInfoDidUpdateForThermalScope)
                                                 name:CLBatteryInfoDidUpdateNotification
                                               object:nil];
    if ([self normalizeAdvancedOptionInterlocksIfNeeded]) {
        [self reloadContentRows];
    }
    [self applyMasterSwitchLockState];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    // 从主页切完总开关回来时同步锁态（开关翻转不经本页配置通知）
    [self applyMasterSwitchLockState];
    [self presentThermalMergeNoticeIfNeeded];
    // 「当前生效」行要跟插拔边沿走：主页在 viewWillDisappear 停了自动刷新，进本页后
    // 电池轮询是断的。这里只补一条轻量轮询（只取 get_bat_info，不拉 get_conf——后者会
    // 经 configDidUpdate 每秒整页重建，把加速充电展开态和滚动位置打没）。
    [self startThermalScopePolling];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.thermalScopeTimer invalidate];
    self.thermalScopeTimer = nil;
}

// thermal-sim-settings：「当前生效」行随电池轮询活刷新（daemon 的 ThermalActiveScope）。
// 只在完整控制态轮询——仅限流/主开关关闭态该行恒为占位，轮询没有意义。
- (void)startThermalScopePolling {
    [self.thermalScopeTimer invalidate];
    self.thermalScopeTimer = nil;
    if ([self thermalCardNotEditableHere]) {
        return;
    }
    [self refreshThermalActiveScopeRow];
    self.thermalScopeTimer = [NSTimer scheduledTimerWithTimeInterval:1.0
                                                              target:self
                                                            selector:@selector(thermalScopeTimerFired:)
                                                            userInfo:nil
                                                             repeats:YES];
    [[NSRunLoop currentRunLoop] addTimer:self.thermalScopeTimer forMode:NSRunLoopCommonModes];
    [self.thermalScopeTimer fire];
}

- (void)thermalScopeTimerFired:(NSTimer *)timer {
    [[CLBatteryManager shared] refreshBatteryInfo];
    [self refreshThermalActiveScopeRow];
}

// 「充电限流」+「高温模拟」合并说明（thermal-sim-settings A14）：只弹一次。
// 触发只认 daemon 的一次性判定（thermal_merge_notice）——它在合并后首次启动时检查配置，
// 那时两个档位键同时非关闭只可能是旧界面配的。不拿"当前两行都非关闭"当触发条件，
// 否则新版本用户自己配双档位也会被误告一次。已提示过的标记存 App 本地。
- (void)presentThermalMergeNoticeIfNeeded {
    if ([NSUserDefaults.standardUserDefaults boolForKey:CLThermalMergeNoticeShownKey]) {
        return;
    }
    if (![CLBatteryManager shared].thermalMergeNoticePending) {
        return;
    }
    // 不可见时 presentViewController 会被系统静默丢弃。若此时就落"已提示"标记，
    // 用户将永远看不到这条说明（configDidUpdate 会在页面不可见时调到此处）。
    // 所以先确认可见，落标记放在真正弹出来之后。
    if (self.view.window == nil) {
        return;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"高温模拟 / 充电限流")
                                                                  message:CLL(@"「充电限流」与「高温模拟」已合并为「高温模拟 / 充电限流」：充电时与平时现在分成两行档位，各自的设置都保留，行为不变。原来的「锁定等级」已移除。")
                                                           preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:nil]];
    [NSUserDefaults.standardUserDefaults setBool:YES forKey:CLThermalMergeNoticeShownKey];
    [NSUserDefaults.standardUserDefaults synchronize];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)setupScrollView {
    self.scrollView = [[UIScrollView alloc] init];
    self.scrollView.translatesAutoresizingMaskIntoConstraints = NO;
    self.scrollView.showsVerticalScrollIndicator = NO;
    self.scrollView.alwaysBounceHorizontal = NO;
    [self.view addSubview:self.scrollView];
    
    self.mainStack = [[UIStackView alloc] init];
    self.mainStack.axis = UILayoutConstraintAxisVertical;
    self.mainStack.spacing = 20;
    self.mainStack.translatesAutoresizingMaskIntoConstraints = NO;
    
    UIView *containerView = [[UIView alloc] init];
    containerView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scrollView addSubview:containerView];
    [containerView addSubview:self.mainStack];
    
    NSLayoutConstraint *widthConstraint = [self.mainStack.widthAnchor constraintEqualToAnchor:containerView.widthAnchor constant:-40];
    widthConstraint.priority = UILayoutPriorityDefaultHigh;

    [NSLayoutConstraint activateConstraints:@[
        [self.scrollView.topAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.topAnchor],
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
        [self.mainStack.leadingAnchor constraintGreaterThanOrEqualToAnchor:containerView.leadingAnchor constant:20],
        [self.mainStack.trailingAnchor constraintLessThanOrEqualToAnchor:containerView.trailingAnchor constant:-20],
        widthConstraint,
        [self.mainStack.widthAnchor constraintLessThanOrEqualToConstant:600],
    ]];
}

- (void)languageDidChange {
    CLApplyLanguageFromSettings();
    self.title = CLL(@"充电高级");
    // 语言切换重建视图，展开态不保留，回到默认收起（spec A41 / 决策 D3）
    self.accChargeExpanded = NO;
    for (UIView *v in self.view.subviews) {
        [v removeFromSuperview];
    }
    [self setupScrollView];
    [self setupContent];
    if ([self normalizeAdvancedOptionInterlocksIfNeeded]) {
        [self reloadContentRows];
    }
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)configDidUpdate {
    BOOL normalized = [self normalizeAdvancedOptionInterlocksIfNeeded];
    if (self.accChargeExpanded) {
        // 加速充电展开态：避免整页重建打断连点，只就地刷新加速充电子项的启用/置灰与开关值
        [self refreshAccChargeSubRowsInPlace];
        if (normalized) {
            [self reloadContentRows];
        }
    } else {
        [self reloadContentRows];
    }
    [self applyMasterSwitchLockState];
    [self refreshThermalActiveScopeRow];
    // 配置是异步拉的：首次进页面时 thermal_merge_notice 可能还没到，这里补一次判定
    [self presentThermalMergeNoticeIfNeeded];
}

/* ---------------- 主开关灰锁（master-off-full-disable B7，用户决定 D1） ----------------
 * 主页面「启用」关闭时：高级设置全部功能行禁用（daemon 侧白名单是最终防线，此处为 UX）；
 * 保留可用：「还原系统优化充电」「强制修复 80% 限制」「复制 MCL 诊断报告」（核心修复用途）与只读提示行；
 * 「重置所有设置」一并禁用（其 daemon API 同样被白名单拒绝）。 */

static const NSInteger CLAdvMasterOffBannerTag = 901;
// thermal-sim-settings：合并说明只弹一次（App 本地标记，重装/清数据后允许再提示）
static NSString *const CLThermalMergeNoticeShownKey = @"CLThermalMergeNoticeShown";

- (BOOL)masterSwitchCurrentlyOff {
    return ![[CLBatteryManager shared] enabled];
}

- (void)applyMasterSwitchLockState {
    BOOL locked = [self masterSwitchCurrentlyOff];

    // 顶部提示 banner：锁定时插入，解锁时移除
    UIView *existingBanner = [self.view viewWithTag:CLAdvMasterOffBannerTag];
    if (locked && existingBanner == nil) {
        UIView *banner = [[UIView alloc] init];
        banner.tag = CLAdvMasterOffBannerTag;
        banner.translatesAutoresizingMaskIntoConstraints = NO;
        banner.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
        banner.layer.cornerRadius = 12;
        UILabel *label = [[UILabel alloc] init];
        label.translatesAutoresizingMaskIntoConstraints = NO;
        label.text = CLL(@"主开关已关闭：所有充电控制功能已停用并已还原系统状态。仅「还原系统优化充电」等修复工具可用。");
        label.font = [UIFont systemFontOfSize:13];
        label.textColor = [UIColor secondaryLabelColor];
        label.numberOfLines = 0;
        [banner addSubview:label];
        [NSLayoutConstraint activateConstraints:@[
            [label.topAnchor constraintEqualToAnchor:banner.topAnchor constant:12],
            [label.bottomAnchor constraintEqualToAnchor:banner.bottomAnchor constant:-12],
            [label.leadingAnchor constraintEqualToAnchor:banner.leadingAnchor constant:16],
            [label.trailingAnchor constraintEqualToAnchor:banner.trailingAnchor constant:-16],
        ]];
        [self.mainStack insertArrangedSubview:banner atIndex:0];
    } else if (!locked && existingBanner != nil) {
        [existingBanner removeFromSuperview];
    }

    // 遍历功能行：除白名单 tag 外全部禁用/恢复
    NSArray<UIView *> *cards = [self.mainStack.arrangedSubviews copy];
    for (UIView *view in cards) {
        if ([view isKindOfClass:[UIButton class]]) {
            // 重置所有设置按钮
            UIButton *button = (UIButton *)view;
            button.enabled = !locked;
            button.alpha = locked ? 0.45 : 1.0;
            continue;
        }
        if (![view isKindOfClass:[CLAdvSettingsCard class]]) {
            continue;   // banner 等非卡片
        }
        CLAdvSettingsCard *card = (CLAdvSettingsCard *)view;
        // thermal-sim-settings D5：仅限流模式下档位通道归主页的两个档位行，
        // 本卡整卡置灰。与主开关关闭是两件独立的事，此处分别判定后合并生效。
        BOOL thermalLockedHere = [self isThermalCard:card] && [self thermalCardNotEditableHere];
        for (UIView *row in card.contentStack.arrangedSubviews) {
            NSInteger tag = row.tag;
            BOOL keepInteractive = (tag == CLAdvRestoreSmartChargeTag ||
                                    tag == CLAdvMCLCopyReportRowTag ||
                                    tag == CLAdvMCLRepairRowTag);
            BOOL shouldLock = (locked && !keepInteractive) || thermalLockedHere;
            row.userInteractionEnabled = shouldLock ? NO : YES;
            row.alpha = shouldLock ? 0.45 : 1.0;
        }
    }
}

- (void)refreshAccChargeSubRowsInPlace {
    CLAdvSettingsCard *accCard = [self accChargeCardInStack];
    if (!accCard) {
        return;
    }
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL enabled = manager.accChargeEnabled;
    NSArray<UIView *> *rows = [accCard.contentStack.arrangedSubviews copy];
    for (UIView *v in rows) {
        UISwitch *sw = objc_getAssociatedObject(v, &kCLAdvSwitchViewKey);
        if (!sw || sw.tag == CLAdvAccChargeMainTag) {
            continue;
        }
        // 同步当前开关值与启用态
        switch (sw.tag) {
            case CLAdvAccChargeAirModeTag: sw.on = manager.accChargeAirMode; break;
            case CLAdvAccChargeWifiTag: sw.on = manager.accChargeWifi; break;
            case CLAdvAccChargeBluetoothTag: sw.on = manager.accChargeBluetooth; break;
            case CLAdvAccChargeBrightnessTag: sw.on = manager.accChargeBrightness; break;
            case CLAdvAccChargeLPMTag: sw.on = manager.accChargeLPM; break;
            default: break;
        }
        [self updateSwitchRow:v enabled:enabled];
    }
}

- (BOOL)normalizeAdvancedOptionInterlocksIfNeeded {
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL changed = NO;
    if ([self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager] && manager.disableInflow) {
        manager.disableInflow = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_disable_inflow" value:@NO completion:nil];
        changed = YES;
    }
    if (manager.holdModeEnabled && manager.disableInflow) {
        manager.holdModeEnabled = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_enabled" value:@NO completion:nil];
        changed = YES;
    }
    if (manager.holdTempDisableSmartCharge && manager.disableSmartCharge) {
        manager.holdTempDisableSmartCharge = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_temp_disable_smart_charge" value:@NO completion:nil];
        changed = YES;
    }
    return changed;
}

- (UIView *)switchRowInCard:(CLAdvSettingsCard *)card tag:(NSInteger)tag {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        if (row.tag == tag) {
            return row;
        }
    }
    return nil;
}

- (UIView *)pickerRowInCard:(CLAdvSettingsCard *)card tag:(NSInteger)tag {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        if (row.tag == tag) {
            return row;
        }
    }
    return nil;
}

- (void)updatePickerRow:(UIView *)row enabled:(BOOL)enabled {
    if (!row) {
        return;
    }
    row.userInteractionEnabled = enabled;
    row.alpha = enabled ? 1.0 : 0.5;

    UIColor *baseColor = objc_getAssociatedObject(row, &kCLAdvPickerColorKey);
    UIImageView *iconView = objc_getAssociatedObject(row, &kCLAdvPickerIconViewKey);
    UILabel *titleLabel = objc_getAssociatedObject(row, &kCLAdvPickerTitleLabelKey);
    UILabel *valueLabel = objc_getAssociatedObject(row, &kCLAdvPickerValueLabelKey);
    UIImageView *chevron = objc_getAssociatedObject(row, &kCLAdvPickerChevronKey);

    if (iconView) {
        iconView.tintColor = enabled ? (baseColor ?: [UIColor systemBlueColor]) : [UIColor tertiaryLabelColor];
    }
    if (titleLabel) {
        titleLabel.textColor = enabled ? [UIColor labelColor] : [UIColor secondaryLabelColor];
    }
    if (valueLabel) {
        valueLabel.textColor = enabled ? [UIColor secondaryLabelColor] : [UIColor tertiaryLabelColor];
    }
    if (chevron) {
        chevron.tintColor = enabled ? [UIColor tertiaryLabelColor] : [UIColor quaternaryLabelColor];
    }
}

- (void)updateSwitchRow:(UIView *)row enabled:(BOOL)enabled {
    if (!row) {
        return;
    }
    UIColor *baseColor = objc_getAssociatedObject(row, &kCLAdvSwitchColorKey);
    UIImageView *iconView = objc_getAssociatedObject(row, &kCLAdvSwitchIconViewKey);
    UILabel *titleLabel = objc_getAssociatedObject(row, &kCLAdvSwitchTitleLabelKey);
    UILabel *subtitleLabel = objc_getAssociatedObject(row, &kCLAdvSwitchSubtitleLabelKey);
    UISwitch *switchView = objc_getAssociatedObject(row, &kCLAdvSwitchViewKey);

    switchView.enabled = enabled;
    switchView.alpha = enabled ? 1.0 : 0.55;

    if (iconView) {
        iconView.tintColor = enabled
            ? (switchView.on ? (baseColor ?: [UIColor systemBlueColor]) : [[UIColor secondaryLabelColor] colorWithAlphaComponent:0.7])
            : [UIColor tertiaryLabelColor];
    }
    if (titleLabel) {
        titleLabel.textColor = enabled ? [UIColor labelColor] : [UIColor secondaryLabelColor];
    }
    if (subtitleLabel) {
        subtitleLabel.textColor = enabled ? [UIColor secondaryLabelColor] : [UIColor tertiaryLabelColor];
    }
}

- (void)updateHoldOptionInterlockStateInCard:(CLAdvSettingsCard *)card manager:(CLBatteryManager *)manager {
    BOOL holdOptionsEnabled = [self isHoldControlAvailableForManager:manager];
    [self updateSwitchRow:[self switchRowInCard:card tag:CLAdvHoldModeTag] enabled:holdOptionsEnabled];
    [self updatePickerRow:[self pickerRowInCard:card tag:CLAdvHoldModeBandTag] enabled:holdOptionsEnabled];
    [self updatePickerRow:[self pickerRowInCard:card tag:CLAdvHoldModeBehaviorTag] enabled:holdOptionsEnabled];
}

- (BOOL)shouldDisableInflowForCurrentModeAndSmartStopWithManager:(CLBatteryManager *)manager {
    return manager.chargeMode == CLChargeModePlugAndCharge && manager.predictiveInhibitCharge;
}

- (BOOL)isDisableInflowEffectivelyEnabledForManager:(CLBatteryManager *)manager {
    return manager.disableInflow && ![self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager];
}

- (BOOL)isHoldSuppressedBySystemCapacityControlForManager:(CLBatteryManager *)manager {
    return CLHoldSuppressedBySystemCapacityControl(manager);
}

- (BOOL)isHoldControlAvailableForManager:(CLBatteryManager *)manager {
    return ![self isDisableInflowEffectivelyEnabledForManager:manager] &&
           ![self isHoldSuppressedBySystemCapacityControlForManager:manager];
}

- (NSString *)holdUnavailableReasonForManager:(CLBatteryManager *)manager {
    return CLHoldUnavailableReason(manager);
}

- (void)updateDisableInflowInterlockStateInCard:(CLAdvSettingsCard *)card manager:(CLBatteryManager *)manager {
    BOOL disableInflowEnabled = ![self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager];
    [self updateSwitchRow:[self switchRowInCard:card tag:CLAdvDisableInflowTag] enabled:disableInflowEnabled];
}

- (void)updateSmartChargeOptionInterlockStateInCard:(CLAdvSettingsCard *)card manager:(CLBatteryManager *)manager {
    BOOL tempDisableEnabled = !manager.disableSmartCharge;
    [self updateSwitchRow:[self switchRowInCard:card tag:CLAdvHoldTempDisableSmartChargeTag] enabled:tempDisableEnabled];
}

- (void)setupContent {
    CLBatteryManager *manager = [CLBatteryManager shared];
    BOOL disableInflowAvailable = ![self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager];
    BOOL disableInflowEnabled = [self isDisableInflowEffectivelyEnabledForManager:manager] && disableInflowAvailable;
    BOOL holdModeEnabled = manager.holdModeEnabled;
    BOOL holdTempDisableSmartChargeEnabled = manager.holdTempDisableSmartCharge && !manager.disableSmartCharge;
    
    // 加速充电
    CLAdvSettingsCard *accCard = [[CLAdvSettingsCard alloc] init];
    [accCard addDisclosureSwitchRowWithIcon:@"bolt.car"
                                      title:CLL(@"加速充电")
                                   subtitle:CLL(@"关闭部分功能以减少耗电，加快充电速度")
                                       isOn:manager.accChargeEnabled
                                   expanded:self.accChargeExpanded
                                      color:[UIColor systemGreenColor]
                                        tag:CLAdvAccChargeMainTag
                                     target:self
                               switchAction:@selector(accChargeMainChanged:)
                           disclosureAction:@selector(accChargeDisclosureTapped)];
    if (self.accChargeExpanded) {
        [self appendAccChargeSubRowsToCard:accCard enabled:manager.accChargeEnabled];
    }
    [self.mainStack addArrangedSubview:accCard];
    
    // 停充控制
    CLAdvSettingsCard *stopChargeCard = [[CLAdvSettingsCard alloc] init];
    [stopChargeCard addSectionHeader:CLL(@"停充控制")];
    [stopChargeCard addSwitchRowWithIcon:@"bolt.slash.fill" title:CLL(@"智能停充") subtitle:CLL(@"停充时优先使用 PredictiveChargingInhibit 抑制充电；不生效时自动回退到传统 IsCharging 停充") isOn:manager.predictiveInhibitCharge color:[UIColor systemRedColor] tag:300 target:self action:@selector(smartChargeChanged:)];
    [stopChargeCard addSeparator];
    [stopChargeCard addSwitchRowWithIcon:@"battery.100.circle" title:CLL(@"停止电量=100% 时交由系统控制") subtitle:CLL(@"开启后由系统接管电量上限；软件仅保留温度停充。关闭后，100% 仍由本工具继续控制。") isOn:manager.systemCapacityControlAt100Enabled color:[UIColor systemBlueColor] tag:CLAdvSystemCapacityControlAt100Tag target:self action:@selector(systemCapacityControlAt100Changed:)];
    [stopChargeCard addSeparator];
    [stopChargeCard addSwitchRowWithIcon:@"xmark.circle.fill" title:CLL(@"停充时启用禁流") subtitle:CLL(@"禁止电流流入设备，电池放电供电") isOn:disableInflowEnabled color:[UIColor systemRedColor] tag:CLAdvDisableInflowTag target:self action:@selector(disableInflowChanged:)];
    [stopChargeCard addSeparator];
    [stopChargeCard addSwitchRowWithIcon:@"battery.100" title:CLL(@"插电保持") subtitle:CLL(@"围绕“停止充电”目标维持一个缓冲区间，模拟 AlDente 的 Sailing Mode") isOn:holdModeEnabled color:[UIColor systemIndigoColor] tag:CLAdvHoldModeTag target:self action:@selector(holdModeChanged:)];
    if (holdModeEnabled) {
        [stopChargeCard addSeparator];
        [stopChargeCard addPickerRowWithIcon:@"arrow.left.arrow.right" title:CLL(@"补电阈值") value:[self holdModeBandText] color:[UIColor systemIndigoColor] tag:CLAdvHoldModeBandTag target:self action:@selector(holdModeBandTapped:)];
        [stopChargeCard addSeparator];
        [stopChargeCard addPickerRowWithIcon:@"timer" title:CLL(@"检查间隔") value:[self holdCheckIntervalText] color:[UIColor systemIndigoColor] tag:CLAdvHoldModeBehaviorTag target:self action:@selector(holdCheckIntervalTapped:)];
    }
    if ([self isHoldSuppressedBySystemCapacityControlForManager:manager]) {
        [self addTipRowToCard:stopChargeCard text:CLL(@"当前“停止充电”已设为 100%，且选择由系统接管，插电保持暂时停用并置灰；当关闭系统接管或把上限调回 100% 以下时，会自动恢复到你之前的 hold 设置。")];
    }
    [self updateDisableInflowInterlockStateInCard:stopChargeCard manager:manager];
    [self updateHoldOptionInterlockStateInCard:stopChargeCard manager:manager];
    [self.mainStack addArrangedSubview:stopChargeCard];

    // 高温模拟 / 充电限流（thermal-sim-settings）：一个档位通道、两个分时段档位。
    // 原「充电限流」卡、「高温模拟 (Powercuff)」卡与「锁定等级」开关合并为一张卡——
    // 三者本来就都写 com.apple.cltm 的同一个 thermalSimulationMode，分成两个开关只会让
    // 用户以为可以叠加。「锁定等级」的实际作用（让平时档位永久胜出、静默否决充电时档位）
    // 与合并后的显式两行档位重复，已退役。
    CLAdvSettingsCard *thermalCard = [[CLAdvSettingsCard alloc] init];
    [thermalCard addSectionHeader:CLL(@"高温模拟 / 充电限流")];
    [thermalCard addPickerRowWithIcon:@"thermometer.sun.fill"
                               title:CLL(@"充电时档位")
                            subtitle:CLL(@"插电充电时生效；档位越高，充电电流越小")
                               value:[self chargingThermalLevelText]
                               color:[UIColor systemOrangeColor]
                                 tag:306
                              target:self
                              action:@selector(chargingThermalModeTapped:)];
    [thermalCard addSeparator];
    [thermalCard addPickerRowWithIcon:@"flame.fill"
                               title:CLL(@"平时档位")
                            subtitle:CLL(@"未插电或未充电时生效；档位越高，性能越低，发热越少")
                               value:[self thermalModeString:manager.thermalMode]
                               color:[UIColor systemOrangeColor]
                                 tag:303
                              target:self
                              action:@selector(idleThermalModeTapped:)];
    [thermalCard addSeparator];
    [thermalCard addStatusRowWithIcon:@"dot.radiowaves.left.and.right"
                                title:CLL(@"当前生效")
                             subtitle:CLL(@"两者共用同一个温度模拟通道，同一时刻只有一个生效")
                               value:[self thermalActiveScopeText]
                               color:[UIColor systemTealColor]
                                 tag:304];
    // 不写"系统实际温度偏高时也会显示为对应档位"——「当前生效」行显示的是 daemon 裁决的
    // 目标范围加该范围的配置档位，不是实时系统热状态，那样写会误导。
    // maxLines=0：英文 320pt 屏需 5 行、375pt 以上需 4 行，中文 320pt 需 3 行、375pt 以上需 2 行；
    // 默认的 2 行会把结尾截掉。行数为 iOS 16.1 模拟器 TextKit 与 UILabel 实框双路实测。
    [self addTipRowToCard:thermalCard
                     text:CLL(@"充电时档位与平时档位共用同一个温度模拟通道：插电充电时用前者，其余时间用后者，不会同时生效。")
                  maxLines:0];
    // 只有「仅限流」才需要解释档位归谁管；主开关关闭时顶部 banner 已经说明，不再重复
    if ([[CLBatteryManager shared] operationMode] == CLOperationModeLimitOnly) {
        [self addTipRowToCard:thermalCard
                         text:CLL(@"仅限流模式：档位由主页「充电档位 / 平时档位」接管，此处不可修改。")
                      maxLines:0];
    }
    [self.mainStack addArrangedSubview:thermalCard];

    CLAdvSettingsCard *smartChargeCard = [[CLAdvSettingsCard alloc] init];
    [smartChargeCard addSectionHeader:CLL(@"系统优化充电")];
    [smartChargeCard addSwitchRowWithIcon:@"battery.100.circle" title:CLL(@"永久停用系统优化充电") subtitle:CLL(@"直接关闭系统的优化充电策略；旧版本默认可能已开启") isOn:manager.disableSmartCharge color:[UIColor systemBlueColor] tag:CLAdvDisableSmartChargeTag target:self action:@selector(disableSmartChargeChanged:)];
    [smartChargeCard addSeparator];
    [smartChargeCard addSwitchRowWithIcon:@"clock.badge.checkmark" title:CLL(@"插电保持时临时停用") subtitle:CLL(@"仅在保持/停充阶段暂时停用，退出后尝试恢复系统优化充电") isOn:holdTempDisableSmartChargeEnabled color:[UIColor systemBlueColor] tag:CLAdvHoldTempDisableSmartChargeTag target:self action:@selector(holdTempDisableSmartChargeChanged:)];
    [smartChargeCard addSeparator];
    [smartChargeCard addPickerRowWithIcon:@"arrow.triangle.2.circlepath" title:CLL(@"还原系统优化充电") subtitle:CLL(@"清除本工具残留的停用/临时停用状态，恢复系统优化充电与充电控制") value:[self smartChargeRestoreValueText] color:[UIColor systemGreenColor] tag:CLAdvRestoreSmartChargeTag target:self action:@selector(restoreSmartChargeTapped:)];
    [self updateSmartChargeOptionInterlockStateInCard:smartChargeCard manager:manager];
    [self.mainStack addArrangedSubview:smartChargeCard];

    // 满充计划
    CLAdvSettingsCard *scheduleCard = [[CLAdvSettingsCard alloc] init];
    [scheduleCard addSectionHeader:CLL(@"满充计划")];
    [scheduleCard addSwitchRowWithIcon:@"calendar" title:CLL(@"启用满充计划") subtitle:nil isOn:manager.fullChargeScheduleEnabled color:[UIColor systemTealColor] tag:307 target:self action:@selector(fullChargeScheduleEnabledChanged:)];
    if (manager.fullChargeScheduleEnabled) {
        [scheduleCard addSeparator];
        [scheduleCard addPickerRowWithIcon:@"repeat" title:CLL(@"每隔天数") value:[self fullChargeScheduleIntervalText] color:[UIColor systemTealColor] tag:308 target:self action:@selector(fullChargeScheduleIntervalTapped:)];
        [scheduleCard addSeparator];
        [scheduleCard addPickerRowWithIcon:@"clock" title:CLL(@"开始时间") value:[self fullChargeScheduleStartTimeText] color:[UIColor systemTealColor] tag:309 target:self action:@selector(fullChargeScheduleStartTimeTapped:)];
        [scheduleCard addSeparator];
        [scheduleCard addPickerRowWithIcon:@"timer" title:CLL(@"持续时长") value:[self fullChargeScheduleDurationText] color:[UIColor systemTealColor] tag:310 target:self action:@selector(fullChargeScheduleDurationTapped:)];
    }
    [self addTipRowToCard:scheduleCard text:CLL(@"让设备每隔几天在指定时间暂时解除电量上限；温度控制仍会保留。")];
    [self.mainStack addArrangedSubview:scheduleCard];

    // 重置按钮
    UIButton *resetButton = [UIButton buttonWithType:UIButtonTypeSystem];
    resetButton.translatesAutoresizingMaskIntoConstraints = NO;
    [resetButton setTitle:CLL(@"重置所有设置") forState:UIControlStateNormal];
    [resetButton setTitleColor:[UIColor systemRedColor] forState:UIControlStateNormal];
    resetButton.titleLabel.font = [UIFont systemFontOfSize:17];
    resetButton.backgroundColor = [UIColor secondarySystemGroupedBackgroundColor];
    resetButton.layer.cornerRadius = 12;
    [resetButton addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    
    [NSLayoutConstraint activateConstraints:@[
        [resetButton.heightAnchor constraintEqualToConstant:50]
    ]];
    
    [self.mainStack addArrangedSubview:resetButton];
}

- (void)addTipRowToCard:(CLAdvSettingsCard *)card text:(NSString *)text {
    [self addTipRowToCard:card text:text maxLines:2];
}

// maxLines=0 表示不限制行数。既有调用方全部走上面的 2 行默认值，行为不变；
// 需要完整显示的长文案显式传 0——硬编码 2 行会截掉英文长 tip 的结尾
// （thermal-sim-settings 的通道说明英文实测 320pt 屏需 5 行、375pt 以上需 4 行，
// 中文 320pt 需 3 行、375pt 以上需 2 行）。
- (void)addTipRowToCard:(CLAdvSettingsCard *)card text:(NSString *)text maxLines:(NSInteger)maxLines {
    UIView *row = [[UIView alloc] init];
    row.translatesAutoresizingMaskIntoConstraints = NO;

    UILabel *label = [[UILabel alloc] init];
    label.translatesAutoresizingMaskIntoConstraints = NO;
    label.text = text ?: @"";
    label.font = [UIFont systemFontOfSize:12];
    label.textColor = [UIColor secondaryLabelColor];
    label.numberOfLines = maxLines;
    [row addSubview:label];

    [NSLayoutConstraint activateConstraints:@[
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:36],
        [label.topAnchor constraintEqualToAnchor:row.topAnchor constant:8],
        [label.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-8],
        [label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:16],
        [label.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-16]
    ]];

    [card.contentStack addArrangedSubview:row];
}

- (NSString *)thermalModeString:(CLThermalMode)mode {
    switch (mode) {
        case CLThermalModeOff: return CLL(@"关闭");
        case CLThermalModeNominal: return CLL(@"正常");
        case CLThermalModeLight: return CLL(@"轻度");
        case CLThermalModeModerate: return CLL(@"中度");
        case CLThermalModeHeavy: return CLL(@"重度");
        default: return CLL(@"关闭");
    }
}


- (NSString *)holdModeBandText {
    NSInteger band = MAX([CLBatteryManager shared].holdModeBand, 1);
    return [NSString stringWithFormat:CLL(@"目标下方 %ld%%"), (long)band];
}

- (NSString *)holdCheckIntervalText {
    NSInteger minutes = MAX([CLBatteryManager shared].holdCheckIntervalMinutes, 1);
    return [NSString stringWithFormat:CLL(@"%ld 分钟"), (long)minutes];
}

- (NSString *)fullChargeScheduleIntervalText {
    NSInteger intervalDays = MAX([CLBatteryManager shared].fullChargeScheduleIntervalDays, 1);
    return [NSString stringWithFormat:CLL(@"每 %ld 天"), (long)intervalDays];
}

- (NSString *)fullChargeScheduleStartTimeText {
    NSInteger startMinute = [CLBatteryManager shared].fullChargeScheduleStartMinute;
    startMinute = MAX(0, MIN(startMinute, 23 * 60 + 59));
    NSInteger hour = startMinute / 60;
    NSInteger minute = startMinute % 60;
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)hour, (long)minute];
}

- (NSString *)fullChargeScheduleDurationText {
    NSInteger durationHours = MAX([CLBatteryManager shared].fullChargeScheduleDurationHours, 1);
    return [NSString stringWithFormat:CLL(@"%ld 小时"), (long)durationHours];
}

- (void)reloadContentRows {
    [self.mainStack.arrangedSubviews makeObjectsPerformSelector:@selector(removeFromSuperview)];
    [self setupContent];
}

- (void)presentIntegerInputAlertWithTitle:(NSString *)title
                                  message:(NSString *)message
                             currentValue:(NSInteger)currentValue
                                 minValue:(NSInteger)minValue
                                 maxValue:(NSInteger)maxValue
                               completion:(void (^)(NSInteger value))completion {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title
                                                                   message:message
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
        NSInteger value = [alert.textFields.firstObject.text integerValue];
        value = MAX(minValue, MIN(maxValue, value));
        if (completion) {
            completion(value);
        }
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

#pragma mark - Actions

- (void)accChargeDisclosureTapped {
    self.accChargeExpanded = !self.accChargeExpanded;
    // 就地增删子项行，不重建整页，保证连点即时响应。
    CLAdvSettingsCard *accCard = [self accChargeCardInStack];
    if (!accCard) {
        [self reloadContentRows];
        return;
    }
    if (self.accChargeExpanded) {
        BOOL enabled = [CLBatteryManager shared].accChargeEnabled;
        [self insertAccChargeSubRowsIntoCard:accCard afterMainRow:YES enabled:enabled];
    } else {
        [self removeAccChargeSubRowsFromCard:accCard];
    }
    UIView *mainRow = [self switchRowInCard:accCard tag:CLAdvAccChargeMainTag];
    [self updateDisclosureInRow:mainRow expanded:self.accChargeExpanded];
}

- (CLAdvSettingsCard *)accChargeCardInStack {
    // accCard 是 mainStack 第一个 arrangedSubview
    UIView *first = self.mainStack.arrangedSubviews.firstObject;
    if ([first isKindOfClass:[CLAdvSettingsCard class]]) {
        return (CLAdvSettingsCard *)first;
    }
    return nil;
}

- (void)insertAccChargeSubRowsIntoCard:(CLAdvSettingsCard *)card afterMainRow:(BOOL)afterMain enabled:(BOOL)enabled {
    // 幂等：已存在子项行（tag 401-405）时直接返回，避免连点导致的重复插入
    if ([self accChargeCardHasSubRows:card]) {
        return;
    }
    CLBatteryManager *manager = [CLBatteryManager shared];
    // 索引：主开关行之后依次插入（separator + subRow）×5
    NSUInteger insertIndex = 0;
    if (afterMain) {
        NSUInteger mainIdx = NSNotFound;
        NSArray<UIView *> *rows = card.contentStack.arrangedSubviews;
        for (NSUInteger i = 0; i < rows.count; i++) {
            if (rows[i].tag == CLAdvAccChargeMainTag) {
                mainIdx = i;
                break;
            }
        }
        insertIndex = (mainIdx == NSNotFound) ? 0 : mainIdx + 1;
    }

    NSArray<NSDictionary *> *subs = @[
        @{@"icon":@"airplane", @"title":CLL(@"飞行模式"), @"color":[UIColor systemOrangeColor], @"tag":@(CLAdvAccChargeAirModeTag), @"on":@(manager.accChargeAirMode)},
        @{@"icon":@"wifi", @"title":CLL(@"关闭 WiFi"), @"color":[UIColor systemBlueColor], @"tag":@(CLAdvAccChargeWifiTag), @"on":@(manager.accChargeWifi)},
        @{@"icon":@"antenna.radiowaves.left.and.right", @"title":CLL(@"关闭蓝牙"), @"color":[UIColor systemIndigoColor], @"tag":@(CLAdvAccChargeBluetoothTag), @"on":@(manager.accChargeBluetooth)},
        @{@"icon":@"sun.max.fill", @"title":CLL(@"降低亮度"), @"color":[UIColor systemYellowColor], @"tag":@(CLAdvAccChargeBrightnessTag), @"on":@(manager.accChargeBrightness)},
        @{@"icon":@"battery.25", @"title":CLL(@"低电量模式"), @"color":[UIColor systemGreenColor], @"tag":@(CLAdvAccChargeLPMTag), @"on":@(manager.accChargeLPM)},
    ];

    for (NSUInteger i = 0; i < subs.count; i++) {
        NSDictionary *d = subs[i];
        UIView *sep = [self newSeparatorView];
        UIView *sub = [self newAccChargeSubRowWithIcon:d[@"icon"]
                                                 title:d[@"title"]
                                              subtitle:nil
                                                  isOn:[d[@"on"] boolValue]
                                               enabled:enabled
                                                 color:d[@"color"]
                                                   tag:[d[@"tag"] integerValue]
                                                target:self
                                                action:@selector(accChargeSubChanged:)];
        [card.contentStack insertArrangedSubview:sep atIndex:insertIndex + i*2];
        [card.contentStack insertArrangedSubview:sub atIndex:insertIndex + i*2 + 1];
    }
}

- (void)appendAccChargeSubRowsToCard:(CLAdvSettingsCard *)card enabled:(BOOL)enabled {
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSArray<NSDictionary *> *subs = @[
        @{@"icon":@"airplane", @"title":CLL(@"飞行模式"), @"color":[UIColor systemOrangeColor], @"tag":@(CLAdvAccChargeAirModeTag), @"on":@(manager.accChargeAirMode)},
        @{@"icon":@"wifi", @"title":CLL(@"关闭 WiFi"), @"color":[UIColor systemBlueColor], @"tag":@(CLAdvAccChargeWifiTag), @"on":@(manager.accChargeWifi)},
        @{@"icon":@"antenna.radiowaves.left.and.right", @"title":CLL(@"关闭蓝牙"), @"color":[UIColor systemIndigoColor], @"tag":@(CLAdvAccChargeBluetoothTag), @"on":@(manager.accChargeBluetooth)},
        @{@"icon":@"sun.max.fill", @"title":CLL(@"降低亮度"), @"color":[UIColor systemYellowColor], @"tag":@(CLAdvAccChargeBrightnessTag), @"on":@(manager.accChargeBrightness)},
        @{@"icon":@"battery.25", @"title":CLL(@"低电量模式"), @"color":[UIColor systemGreenColor], @"tag":@(CLAdvAccChargeLPMTag), @"on":@(manager.accChargeLPM)},
    ];
    for (NSDictionary *d in subs) {
        [card addSeparator];
        [card addAccChargeSubRowWithIcon:d[@"icon"]
                                   title:d[@"title"]
                                subtitle:nil
                                    isOn:[d[@"on"] boolValue]
                                 enabled:enabled
                                   color:d[@"color"]
                                     tag:[d[@"tag"] integerValue]
                                  target:self
                                  action:@selector(accChargeSubChanged:)];
    }
}

- (void)removeAccChargeSubRowsFromCard:(CLAdvSettingsCard *)card {
    // 幂等：没有子项行时直接返回，避免连点空操作
    if (![self accChargeCardHasSubRows:card]) {
        return;
    }
    NSMutableArray<UIView *> *toRemove = [NSMutableArray array];
    BOOL reachedMain = NO;
    NSArray<UIView *> *rows = [card.contentStack.arrangedSubviews copy];
    for (UIView *v in rows) {
        if (v.tag == CLAdvAccChargeMainTag) {
            reachedMain = YES;
            continue;
        }
        if (reachedMain) {
            [toRemove addObject:v];
        }
    }
    for (UIView *v in toRemove) {
        [card.contentStack removeArrangedSubview:v];
        [v removeFromSuperview];
    }
}

- (BOOL)accChargeCardHasSubRows:(CLAdvSettingsCard *)card {
    if (!card) {
        return NO;
    }
    for (UIView *v in card.contentStack.arrangedSubviews) {
        NSInteger t = v.tag;
        if (t == CLAdvAccChargeAirModeTag || t == CLAdvAccChargeWifiTag ||
            t == CLAdvAccChargeBluetoothTag || t == CLAdvAccChargeBrightnessTag ||
            t == CLAdvAccChargeLPMTag) {
            return YES;
        }
    }
    return NO;
}

- (void)updateDisclosureInRow:(UIView *)row expanded:(BOOL)expanded {
    if (!row) {
        return;
    }
    for (UIView *sub in row.subviews) {
        if ([sub isKindOfClass:[UIButton class]]) {
            for (UIView *img in sub.subviews) {
                if ([img isKindOfClass:[UIImageView class]]) {
                    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:18 weight:UIImageSymbolWeightSemibold];
                    ((UIImageView *)img).image = CLSymbolImage(expanded ? @"chevron.up" : @"chevron.down", cfg);
                    return;
                }
            }
        }
    }
}

- (UIView *)newSeparatorView {
    CGFloat hairline = 1.0 / UIScreen.mainScreen.scale;
    UIView *container = [[UIView alloc] init];
    container.translatesAutoresizingMaskIntoConstraints = NO;
    UIView *separator = [[UIView alloc] init];
    separator.backgroundColor = [UIColor separatorColor];
    separator.translatesAutoresizingMaskIntoConstraints = NO;
    [container addSubview:separator];
    [NSLayoutConstraint activateConstraints:@[
        [container.heightAnchor constraintEqualToConstant:hairline],
        [separator.leadingAnchor constraintEqualToAnchor:container.leadingAnchor constant:56],
        [separator.trailingAnchor constraintEqualToAnchor:container.trailingAnchor],
        [separator.heightAnchor constraintEqualToConstant:hairline],
        [separator.centerYAnchor constraintEqualToAnchor:container.centerYAnchor]
    ]];
    return container;
}

- (UIView *)newAccChargeSubRowWithIcon:(NSString *)iconName
                                 title:(NSString *)title
                              subtitle:(NSString *)subtitle
                                  isOn:(BOOL)isOn
                               enabled:(BOOL)enabled
                                 color:(UIColor *)color
                                   tag:(NSInteger)tag
                                target:(id)target
                                action:(SEL)action {
    // 构造一个临时卡片，借用其 contentStack 取出子行（复用 addAccChargeSubRowWithIcon 的布局）
    CLAdvSettingsCard *tmp = [[CLAdvSettingsCard alloc] init];
    [tmp addAccChargeSubRowWithIcon:iconName title:title subtitle:subtitle isOn:isOn enabled:enabled color:color tag:tag target:target action:action];
    UIView *row = tmp.contentStack.arrangedSubviews.firstObject;
    [tmp.contentStack removeArrangedSubview:row];
    return row;
}

- (void)accChargeMainChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    manager.accChargeEnabled = sender.on;
    [[CLAPIClient shared] setConfigWithKey:@"acc_charge" value:@(sender.on) completion:nil];
    // 主开关切换后子项启用/置灰状态随之变化：若已展开，就地更新子项启用态，不重建整页
    if (self.accChargeExpanded) {
        CLAdvSettingsCard *accCard = [self accChargeCardInStack];
        NSArray<UIView *> *rows = [accCard.contentStack.arrangedSubviews copy];
        for (UIView *v in rows) {
            if ([v isKindOfClass:[UIView class]]) {
                UISwitch *sw = objc_getAssociatedObject(v, &kCLAdvSwitchViewKey);
                if (sw && sw.tag != CLAdvAccChargeMainTag) {
                    [self updateSwitchRow:v enabled:sender.on];
                }
            }
        }
    }
}

- (void)accChargeSubChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    NSString *key = nil;

    switch (sender.tag) {
        case CLAdvAccChargeAirModeTag:
            manager.accChargeAirMode = sender.on;
            key = @"acc_charge_airmode";
            break;
        case CLAdvAccChargeWifiTag:
            manager.accChargeWifi = sender.on;
            key = @"acc_charge_wifi";
            break;
        case CLAdvAccChargeBluetoothTag:
            manager.accChargeBluetooth = sender.on;
            key = @"acc_charge_blue";
            break;
        case CLAdvAccChargeBrightnessTag:
            manager.accChargeBrightness = sender.on;
            key = @"acc_charge_bright";
            break;
        case CLAdvAccChargeLPMTag:
            manager.accChargeLPM = sender.on;
            key = @"acc_charge_lpm";
            break;
    }

    if (key) {
        [[CLAPIClient shared] setConfigWithKey:key value:@(sender.on) completion:nil];
    }
}

- (void)smartChargeChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    manager.predictiveInhibitCharge = sender.on;
    if ([self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager] && manager.disableInflow) {
        manager.disableInflow = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_disable_inflow" value:@NO completion:nil];
    }
    [[CLAPIClient shared] setConfigWithKey:@"adv_predictive_inhibit_charge" value:@(sender.on) completion:nil];
    [self reloadContentRows];
}

- (void)systemCapacityControlAt100Changed:(UISwitch *)sender {
    [CLBatteryManager shared].systemCapacityControlAt100Enabled = sender.on;
    [self reloadContentRows];
}

- (void)disableInflowChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if ([self shouldDisableInflowForCurrentModeAndSmartStopWithManager:manager]) {
        manager.disableInflow = NO;
        sender.on = NO;
        [self reloadContentRows];
        return;
    }
    manager.disableInflow = sender.on;
    if (sender.on && manager.holdModeEnabled) {
        manager.holdModeEnabled = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_enabled" value:@NO completion:nil];
    }
    [[CLAPIClient shared] setConfigWithKey:@"adv_disable_inflow" value:@(sender.on) completion:nil];
    [self reloadContentRows];
}

- (void)disableSmartChargeChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    manager.disableSmartCharge = sender.on;
    if (sender.on && manager.holdTempDisableSmartCharge) {
        manager.holdTempDisableSmartCharge = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_temp_disable_smart_charge" value:@NO completion:nil];
    }
    [[CLAPIClient shared] setConfigWithKey:@"disable_smart_charge" value:@(sender.on) completion:nil];
    [self reloadContentRows];
}

- (void)holdModeChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if (sender.on && [self isHoldSuppressedBySystemCapacityControlForManager:manager]) {
        sender.on = NO;
        [self reloadContentRows];
        return;
    }
    manager.holdModeEnabled = sender.on;
    if (sender.on && manager.disableInflow) {
        manager.disableInflow = NO;
        [[CLAPIClient shared] setConfigWithKey:@"adv_disable_inflow" value:@NO completion:nil];
    }
    [[CLAPIClient shared] setConfigWithKey:@"adv_hold_enabled" value:@(sender.on) completion:nil];
    [self reloadContentRows];
}

- (void)holdTempDisableSmartChargeChanged:(UISwitch *)sender {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if (manager.disableSmartCharge) {
        manager.holdTempDisableSmartCharge = NO;
        sender.on = NO;
        [self reloadContentRows];
        return;
    }
    manager.holdTempDisableSmartCharge = sender.on;
    [[CLAPIClient shared] setConfigWithKey:@"adv_hold_temp_disable_smart_charge" value:@(sender.on) completion:nil];
}

- (NSString *)smartChargeRestoreValueText {
    CLBatteryManager *manager = [CLBatteryManager shared];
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

- (void)restoreSmartChargeTapped:(UITapGestureRecognizer *)tap {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"还原系统优化充电")
                                                                  message:CLL(@"将清除本工具残留的永久停用/临时停用状态，复位充电与禁流控制覆盖，并重新打开系统优化充电。是否继续？")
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
                if (ok) {
                    [self reloadContentRows];
                }
            });
        }];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)holdModeBandTapped:(UITapGestureRecognizer *)tap {
    NSInteger currentValue = MAX([CLBatteryManager shared].holdModeBand, 1);
    __weak typeof(self) weakSelf = self;
    [self presentIntegerInputAlertWithTitle:CLL(@"补电阈值")
                                    message:CLL(@"请输入 1 ~ 10 之间的百分比\n达到目标后，电量低于这个阈值时才会恢复补电")
                               currentValue:currentValue
                                   minValue:1
                                   maxValue:10
                                 completion:^(NSInteger value) {
        [CLBatteryManager shared].holdModeBand = value;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_band" value:@(value) completion:nil];
        [weakSelf reloadContentRows];
    }];
}

- (void)holdCheckIntervalTapped:(UITapGestureRecognizer *)tap {
    NSInteger currentValue = MAX([CLBatteryManager shared].holdCheckIntervalMinutes, 1);
    __weak typeof(self) weakSelf = self;
    [self presentIntegerInputAlertWithTitle:CLL(@"检查间隔")
                                    message:CLL(@"请输入 1 ~ 10 之间的分钟数\n达到保持目标后，会按这个间隔检查一次是否需要恢复补电")
                               currentValue:currentValue
                                   minValue:1
                                   maxValue:10
                                 completion:^(NSInteger value) {
        [CLBatteryManager shared].holdCheckIntervalMinutes = value;
        [[CLAPIClient shared] setConfigWithKey:@"adv_hold_check_interval_minutes" value:@(value) completion:nil];
        [weakSelf reloadContentRows];
    }];
}

- (void)fullChargeScheduleEnabledChanged:(UISwitch *)sender {
    [CLBatteryManager shared].fullChargeScheduleEnabled = sender.on;
    [[CLAPIClient shared] setConfigWithKey:@"full_charge_sched_enabled" value:@(sender.on) completion:nil];
    [self reloadContentRows];
}

- (void)fullChargeScheduleIntervalTapped:(UITapGestureRecognizer *)tap {
    NSInteger currentValue = MAX([CLBatteryManager shared].fullChargeScheduleIntervalDays, 1);
    __weak typeof(self) weakSelf = self;
    [self presentIntegerInputAlertWithTitle:CLL(@"每隔天数")
                                    message:CLL(@"请输入 1 ~ 90 之间的天数")
                               currentValue:currentValue
                                   minValue:1
                                   maxValue:90
                                 completion:^(NSInteger value) {
        [CLBatteryManager shared].fullChargeScheduleIntervalDays = value;
        [[CLAPIClient shared] setConfigWithKey:@"full_charge_sched_interval_days" value:@(value) completion:nil];
        [weakSelf reloadContentRows];
    }];
}

- (void)fullChargeScheduleStartTimeTapped:(UITapGestureRecognizer *)tap {
    NSInteger startMinute = MAX(0, MIN([CLBatteryManager shared].fullChargeScheduleStartMinute, 23 * 60 + 59));
    NSInteger hour = startMinute / 60;
    NSInteger minute = startMinute % 60;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"开始时间")
                                                                   message:CLL(@"请分别输入小时和分钟")
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.placeholder = CLL(@"小时");
        textField.text = [NSString stringWithFormat:@"%ld", (long)hour];
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.textAlignment = NSTextAlignmentCenter;
        textField.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightMedium];
    }];
    [alert addTextFieldWithConfigurationHandler:^(UITextField * _Nonnull textField) {
        textField.placeholder = CLL(@"分钟");
        textField.text = [NSString stringWithFormat:@"%02ld", (long)minute];
        textField.keyboardType = UIKeyboardTypeNumberPad;
        textField.textAlignment = NSTextAlignmentCenter;
        textField.font = [UIFont monospacedDigitSystemFontOfSize:18 weight:UIFontWeightMedium];
    }];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"确定") style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
        NSInteger inputHour = [alert.textFields.firstObject.text integerValue];
        NSInteger inputMinute = [alert.textFields.lastObject.text integerValue];
        inputHour = MAX(0, MIN(23, inputHour));
        inputMinute = MAX(0, MIN(59, inputMinute));
        NSInteger value = inputHour * 60 + inputMinute;
        [CLBatteryManager shared].fullChargeScheduleStartMinute = value;
        [[CLAPIClient shared] setConfigWithKey:@"full_charge_sched_start_minute" value:@(value) completion:nil];
        [weakSelf reloadContentRows];
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)fullChargeScheduleDurationTapped:(UITapGestureRecognizer *)tap {
    NSInteger currentValue = MAX([CLBatteryManager shared].fullChargeScheduleDurationHours, 1);
    __weak typeof(self) weakSelf = self;
    [self presentIntegerInputAlertWithTitle:CLL(@"持续时长")
                                    message:CLL(@"请输入 1 ~ 12 之间的小时数")
                               currentValue:currentValue
                                   minValue:1
                                   maxValue:12
                                 completion:^(NSInteger value) {
        [CLBatteryManager shared].fullChargeScheduleDurationHours = value;
        [[CLAPIClient shared] setConfigWithKey:@"full_charge_sched_duration_hours" value:@(value) completion:nil];
        [weakSelf reloadContentRows];
    }];
}

// 充电时档位：只写 adv_limit_inflow + adv_limit_inflow_mode（经 set_limit_inflow_config 原子提交），
// 不动平时档位。选「关闭」= adv_limit_inflow=NO，插电充电时回落到平时档位。
- (void)chargingThermalModeTapped:(UITapGestureRecognizer *)tap {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"充电时档位") message:CLL(@"插电充电时生效\n档位越高，充电电流越小") preferredStyle:UIAlertControllerStyleAlert];
    
    NSArray *modes = @[CLL(@"关闭"), CLL(@"正常"), CLL(@"轻度"), CLL(@"中度"), CLL(@"重度")];
    NSArray *modeValues = @[@"off", @"nominal", @"light", @"moderate", @"heavy"];
    __weak typeof(self) weakSelf = self;
    for (NSInteger i = 0; i < modes.count; i++) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:modes[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            BOOL enableLimit = (i != 0);
            [CLBatteryManager shared].limitInflowThermalMode = (CLThermalMode)i;
            [CLBatteryManager shared].limitInflow = enableLimit;
            [[CLAPIClient shared] setLimitInflowEnabled:enableLimit mode:modeValues[i] completion:nil];
            [weakSelf reloadContentRows];
        }];
        [alert addAction:action];
    }
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 平时档位：只写 adv_def_thermal_mode，不动充电时档位。
- (void)idleThermalModeTapped:(UITapGestureRecognizer *)tap {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"平时档位") message:CLL(@"未插电或未充电时生效\n档位越高，性能越低，发热越少") preferredStyle:UIAlertControllerStyleAlert];
    
    NSArray *modes = @[CLL(@"关闭"), CLL(@"正常"), CLL(@"轻度"), CLL(@"中度"), CLL(@"重度")];
    NSArray *modeValues = @[@"off", @"nominal", @"light", @"moderate", @"heavy"];
    __weak typeof(self) weakSelf = self;
    for (NSInteger i = 0; i < modes.count; i++) {
        UIAlertAction *action = [UIAlertAction actionWithTitle:modes[i] style:UIAlertActionStyleDefault handler:^(UIAlertAction * _Nonnull action) {
            [CLBatteryManager shared].thermalMode = (CLThermalMode)i;
            [[CLAPIClient shared] setConfigWithKey:@"adv_def_thermal_mode" value:modeValues[i] completion:nil];
            [weakSelf reloadContentRows];
        }];
        [alert addAction:action];
    }
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

// 「充电时档位」行的显示值：档位是否生效由 adv_limit_inflow 决定，不是由
// adv_limit_inflow_mode 的值决定。两者可以不一致——daemon 默认 limit_inflow=NO 而
// mode=moderate；退役「锁定等级」的迁移也只会清 limit_inflow、留下用户原选档位。
// 所以必须门控显示，否则全新安装会看到「中度」、迁移后的老用户看到旧档位，
// 而实际上这一行是关闭的（假控件）。
- (NSString *)chargingThermalLevelText {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if (!manager.limitInflow) {
        return CLL(@"关闭");
    }
    return [self thermalModeString:manager.limitInflowThermalMode];
}

// 「当前生效」行文案：只陈述 daemon 裁决的事实（thermal-sim-settings D7），App 不推导。
// 无 daemon 数据（仅限流 / 主开关关闭 / 旧 daemon）时显示占位，不编造档位。
- (NSString *)thermalActiveScopeText {
    CLBatteryManager *manager = [CLBatteryManager shared];
    if ([self thermalCardNotEditableHere] || manager.thermalActiveScope == nil) {
        return @"--";
    }
    if ([manager.thermalActiveScope isEqualToString:@"charging"]) {
        return [NSString stringWithFormat:@"%@ · %@", CLL(@"充电时档位"), [self chargingThermalLevelText]];
    }
    if ([manager.thermalActiveScope isEqualToString:@"idle"]) {
        return [NSString stringWithFormat:@"%@ · %@", CLL(@"平时档位"), [self thermalModeString:manager.thermalMode]];
    }
    // 键必须与策略诊断的「模拟应用结果」区分：那条早已占用 "未生效"/"Not applied"，
    // 复用会让本行 off 态在英文下渲染成诊断用语，且新条目不可达。
    return CLL(@"未开启");
}

// 仅限流 / 主开关关闭态：档位通道不归本页管，整卡置灰（D5）。
// 两种原因的处置相同（都不可改、都显示占位），但提示文案不同，由调用方分别处理。
- (BOOL)thermalCardNotEditableHere {
    CLBatteryManager *manager = [CLBatteryManager shared];
    return !manager.enabled || manager.operationMode == CLOperationModeLimitOnly;
}

// 用「充电时档位」行（tag 306）识别热模拟卡，避免为它单持一个引用与重建失同步
- (BOOL)isThermalCard:(CLAdvSettingsCard *)card {
    for (UIView *row in card.contentStack.arrangedSubviews) {
        if (row.tag == 306) {
            return YES;
        }
    }
    return NO;
}

// 「当前生效」行随电池轮询就地刷新：插拔边沿改变生效方，不值得整页重建
// （整页重建会打断连点并收起加速充电展开态）。
- (void)batteryInfoDidUpdateForThermalScope {
    [self refreshThermalActiveScopeRow];
}

- (void)refreshThermalActiveScopeRow {
    for (UIView *view in self.mainStack.arrangedSubviews) {
        if (![view isKindOfClass:[CLAdvSettingsCard class]]) {
            continue;
        }
        CLAdvSettingsCard *card = (CLAdvSettingsCard *)view;
        if (![self isThermalCard:card]) {
            continue;
        }
        for (UIView *row in card.contentStack.arrangedSubviews) {
            if (row.tag != 304) {
                continue;
            }
            UILabel *valueLabel = [row viewWithTag:304 + 10000];
            if ([valueLabel isKindOfClass:[UILabel class]]) {
                valueLabel.text = [self thermalActiveScopeText];
            }
        }
    }
}

- (void)resetTapped {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:CLL(@"确认重置") message:CLL(@"这将重置所有设置为默认值") preferredStyle:UIAlertControllerStyleAlert];
    
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:CLL(@"重置") style:UIAlertActionStyleDestructive handler:^(UIAlertAction * _Nonnull action) {
        [[CLBatteryManager shared] resetConfigWithCompletion:^(BOOL success) {
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.navigationController popViewControllerAnimated:YES];
            });
        }];
    }]];
    
    [self presentViewController:alert animated:YES completion:nil];
}


@end
