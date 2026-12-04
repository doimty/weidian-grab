#import "WDGCore.h"
#import "WDGCart.h"
#import "WDGOrderService.h"
#import "WDGClock.h"
#import <math.h>

// 8pt grid: paddings, gaps and control heights are multiples of 4/8.
static const CGFloat kWDGCardRadius=22;
static const CGFloat kWDGPadding=16;
static const CGFloat kWDGSectionGap=8;
static const CGFloat kWDGRowPadding=12;
static const CGFloat kWDGRowMinHeight=48;
static const CGFloat kWDGIconSide=20;
static const CGFloat kWDGHairlineHeight=0.5;
static const CGFloat kWDGButtonHeight=48;
static const CGFloat kWDGButtonRadius=14;
static const CGFloat kWDGGroupRadius=12;
static const CGFloat kWDGCardMaxHeightRatio=0.72;
static const CGFloat kWDGFooterHitHeight=24;
static const CGFloat kWDGScrollFooterGap=16;
static const CGFloat kWDGCardMaxWidth=376;
static const CGFloat kWDGCardScreenMargin=32;
static const CGFloat kWDGOverlayScrimAlpha=0.32;
static const CGFloat kWDGOverlayScale=0.96;
static const CGFloat kWDGOverlayDuration=0.20;
static const CGFloat kWDGOverlaySpringDuration=0.32;
static const CGFloat kWDGCardSpringDuration=0.35;
static const CGFloat kWDGOverlayMaxHeightRatio=0.70;
static const CGFloat kWDGTimeCardMaxHeightRatio=0.88;
static const CGFloat kWDGOverlayVerticalBias=0.92;

// Liquid glass (iOS 15-compatible): systemMaterial blur. Real UIGlassEffect
// needs iOS 26, so on the iOS 15 target the frosted material is the closest
// native match. The card edge is a 1pt view (WDGEdgeView), not a layer
// border: a border color would snapshot and stop following light/dark
// traits, while a view background color follows them. In dark mode the
// black shadow alone leaves the card edge invisible, so the edge view
// carries the definition there.
static UIVisualEffectView *WDGMakeGlassWithStyle(CGFloat radius, UIBlurEffectStyle style) {
    UIVisualEffectView *v=[[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:style]];
    v.translatesAutoresizingMaskIntoConstraints=NO;
    v.layer.cornerRadius=radius;v.layer.cornerCurve=kCACornerCurveContinuous;v.clipsToBounds=YES;
    return v;
}
static UIVisualEffectView *WDGMakeGlass(CGFloat radius) {
    return WDGMakeGlassWithStyle(radius, UIBlurEffectStyleSystemMaterial);
}
// 1pt trait-following edge for glass cards: a plain view 1pt larger than
// the card, sitting behind the glass so only a hairline ring shows.
static UIView *WDGEdgeView(CGFloat radius) {
    UIView *v=[UIView new];v.backgroundColor=[[UIColor labelColor] colorWithAlphaComponent:0.10];
    v.layer.cornerRadius=radius+1;v.layer.cornerCurve=kCACornerCurveContinuous;
    v.translatesAutoresizingMaskIntoConstraints=NO;v.userInteractionEnabled=NO;return v;
}

@interface WDGPassWindow : UIWindow @end
@implementation WDGPassWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    UIView *hit=[super hitTest:point withEvent:event];
    return hit==self || hit==self.rootViewController.view ? nil : hit;
}
@end

@interface WDGRowControl : UIControl @end
@implementation WDGRowControl
- (void)setHighlighted:(BOOL)highlighted {
    [super setHighlighted:highlighted];
    self.backgroundColor=highlighted?[UIColor.labelColor colorWithAlphaComponent:0.06]:UIColor.clearColor;
}
@end

typedef void (^WDGSheetBlock)(void);
typedef void (^WDGSheetCloseRequest)(WDGSheetBlock action);

static UIColor *WDGSheetAccent(void) {return [UIColor colorWithRed:0.90 green:0.14 blue:0.30 alpha:1];}
static NSDictionary *WDGSheetRow(NSString *label,NSString *value,BOOL mono) {return @{@"label":label?:@"",@"value":value?:@"",@"mono":@(mono)};}

// 面板窗口内的浮层：全屏遮罩 + 与面板卡片同宽的居中卡片，菜单与确认框共用这一套视觉与动画。
@interface WDGOverlayView : UIView
@property(nonatomic,strong,readonly) UIView *card;
@property(nonatomic,copy) void (^scrimAction)(void);
@property(nonatomic,assign) BOOL tornDown;
- (instancetype)initWithCardWidth:(CGFloat)width maxHeightRatio:(CGFloat)ratio;
- (void)presentWithCompletion:(void (^)(void))completion;
- (void)dismissWithCompletion:(void (^)(void))completion;
- (void)removeImmediately;
@end

@implementation WDGOverlayView {
    UIControl *_scrim;
}
- (instancetype)initWithCardWidth:(CGFloat)width maxHeightRatio:(CGFloat)ratio {
    if((self=[super init])) {
        self.translatesAutoresizingMaskIntoConstraints=NO;self.backgroundColor=UIColor.clearColor;self.accessibilityViewIsModal=YES;self.alpha=0;
        _scrim=[UIControl new];_scrim.translatesAutoresizingMaskIntoConstraints=NO;
        _scrim.backgroundColor=[UIColor.blackColor colorWithAlphaComponent:kWDGOverlayScrimAlpha];
        _scrim.accessibilityLabel=@"关闭浮层";
        [_scrim addTarget:self action:@selector(tapScrim) forControlEvents:UIControlEventTouchUpInside];
        [self addSubview:_scrim];
        _card=[UIView new];_card.translatesAutoresizingMaskIntoConstraints=NO;
        _card.backgroundColor=UIColor.clearColor;
        // Keep controls vivid: an alert-level overlay window can be treated as
        // inactive, which desaturates switches and icons.
        _card.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
        _card.layer.cornerRadius=kWDGCardRadius;_card.layer.cornerCurve=kCACornerCurveContinuous;
        _card.layer.shadowColor=UIColor.blackColor.CGColor;_card.layer.shadowOpacity=0.12;
        _card.layer.shadowRadius=24;_card.layer.shadowOffset=CGSizeMake(0,10);
        UIView *edge=WDGEdgeView(kWDGCardRadius);[_card addSubview:edge];
        [NSLayoutConstraint activateConstraints:@[[edge.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor constant:-1],[edge.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor constant:1],[edge.topAnchor constraintEqualToAnchor:_card.topAnchor constant:-1],[edge.bottomAnchor constraintEqualToAnchor:_card.bottomAnchor constant:1]]];
        UIVisualEffectView *glass=WDGMakeGlass(kWDGCardRadius);
        [_card addSubview:glass];
        [NSLayoutConstraint activateConstraints:@[
            [glass.leadingAnchor constraintEqualToAnchor:_card.leadingAnchor],
            [glass.trailingAnchor constraintEqualToAnchor:_card.trailingAnchor],
            [glass.topAnchor constraintEqualToAnchor:_card.topAnchor],
            [glass.bottomAnchor constraintEqualToAnchor:_card.bottomAnchor]]];
        [self addSubview:_card];
        UILayoutGuide *centerGuide=[UILayoutGuide new];[self addLayoutGuide:centerGuide];
        [NSLayoutConstraint activateConstraints:@[
            [_scrim.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
            [_scrim.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
            [_scrim.topAnchor constraintEqualToAnchor:self.topAnchor],
            [_scrim.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
            [centerGuide.topAnchor constraintEqualToAnchor:self.topAnchor],
            [centerGuide.heightAnchor constraintEqualToAnchor:self.heightAnchor multiplier:kWDGOverlayVerticalBias],
            [_card.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
            [_card.centerYAnchor constraintEqualToAnchor:centerGuide.centerYAnchor],
            [_card.widthAnchor constraintEqualToConstant:width],
            [_card.topAnchor constraintGreaterThanOrEqualToAnchor:self.safeAreaLayoutGuide.topAnchor constant:16],
            [_card.bottomAnchor constraintLessThanOrEqualToAnchor:self.safeAreaLayoutGuide.bottomAnchor constant:-16],
            [_card.heightAnchor constraintLessThanOrEqualToAnchor:self.heightAnchor multiplier:ratio]]];
    }
    return self;
}
- (void)tapScrim {if(self.scrimAction)self.scrimAction();}
- (void)presentWithCompletion:(void (^)(void))completion {
    self.userInteractionEnabled=NO;self.alpha=0;
    self.card.transform=CGAffineTransformMakeScale(kWDGOverlayScale,kWDGOverlayScale);
    [UIView animateWithDuration:kWDGOverlaySpringDuration delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:0 animations:^{
        self.alpha=1;self.card.transform=CGAffineTransformIdentity;
    } completion:^(BOOL finished){self.userInteractionEnabled=YES;if(completion)completion();}];
}
- (void)dismissWithCompletion:(void (^)(void))completion {
    self.userInteractionEnabled=NO;
    [UIView animateWithDuration:kWDGOverlayDuration delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.alpha=0;self.card.transform=CGAffineTransformMakeScale(kWDGOverlayScale,kWDGOverlayScale);
    } completion:^(BOOL finished){
        [self removeFromSuperview];
        if(completion)completion();
    }];
}
- (void)removeImmediately {
    self.tornDown=YES;
    [self.layer removeAllAnimations];[self.card.layer removeAllAnimations];
    [self removeFromSuperview];
}
@end

// Inset grouped box used by sheets and menus: a rounded fill that reads as a
// grouped list section on the glass card in both light and dark mode.
static UIView *WDGGroupBox(void) {
    UIView *v=[UIView new];v.translatesAutoresizingMaskIntoConstraints=NO;
    v.backgroundColor=UIColor.tertiarySystemFillColor;
    v.layer.cornerRadius=kWDGGroupRadius;v.layer.cornerCurve=kCACornerCurveContinuous;v.clipsToBounds=YES;
    return v;
}
// Small caption above or below a group, inset to the group's text column.
static UIView *WDGGroupCaption(NSString *text,BOOL warning) {
    UIView *box=[UIView new];box.translatesAutoresizingMaskIntoConstraints=NO;
    UILabel *l=[UILabel new];l.translatesAutoresizingMaskIntoConstraints=NO;l.numberOfLines=0;
    l.font=[UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    l.textColor=warning?UIColor.systemOrangeColor:UIColor.secondaryLabelColor;l.text=text;[box addSubview:l];
    [NSLayoutConstraint activateConstraints:@[
        [l.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:12],
        [l.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-12],
        [l.topAnchor constraintEqualToAnchor:box.topAnchor],
        [l.bottomAnchor constraintEqualToAnchor:box.bottomAnchor]]];
    return box;
}
// One button style per role: filled accent = the commit action, filled red =
// a destructive commit, plain = cancel/back.
static UIButton *WDGFilledButton(NSString *title,UIColor *fill) {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];b.translatesAutoresizingMaskIntoConstraints=NO;
    b.backgroundColor=fill;b.layer.cornerRadius=kWDGButtonRadius;b.layer.cornerCurve=kCACornerCurveContinuous;b.clipsToBounds=YES;
    [b setTitle:title forState:UIControlStateNormal];[b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font=[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];b.titleLabel.adjustsFontSizeToFitWidth=YES;b.titleLabel.minimumScaleFactor=0.8;
    [b.heightAnchor constraintEqualToConstant:kWDGButtonHeight].active=YES;
    return b;
}
static UIButton *WDGPlainButton(NSString *title) {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];b.translatesAutoresizingMaskIntoConstraints=NO;
    b.tintColor=UIColor.secondaryLabelColor;[b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font=[UIFont systemFontOfSize:17 weight:UIFontWeightRegular];
    [b.heightAnchor constraintEqualToConstant:44].active=YES;
    return b;
}

@interface WDGSheetController : NSObject {
    UIView *_contentView;
}
@property(nonatomic,copy) NSString *sheetTitle;
@property(nonatomic,copy) NSString *symbolName;
@property(nonatomic,copy) NSArray<NSDictionary *> *sheetRows;
@property(nonatomic,copy) NSString *sheetFootnote;
@property(nonatomic,assign) BOOL footnoteWarning;
@property(nonatomic,assign) BOOL primaryDestructive;
@property(nonatomic,copy) NSString *primaryTitle;
@property(nonatomic,copy) NSString *secondaryTitle;
@property(nonatomic,copy) WDGSheetBlock primaryAction;
@property(nonatomic,copy) WDGSheetBlock secondaryAction;
@property(nonatomic,copy) WDGSheetCloseRequest requestClose;
@property(nonatomic,strong,readonly) UIView *contentView;
@property(nonatomic,assign) BOOL dismissed;
+ (instancetype)sheetWithTitle:(NSString *)title rows:(NSArray<NSDictionary *> *)rows footnote:(NSString *)footnote warning:(BOOL)warning primaryTitle:(NSString *)primaryTitle primaryAction:(WDGSheetBlock)primaryAction secondaryTitle:(NSString *)secondaryTitle;
@end

@implementation WDGSheetController
+ (instancetype)sheetWithTitle:(NSString *)title rows:(NSArray<NSDictionary *> *)rows footnote:(NSString *)footnote warning:(BOOL)warning primaryTitle:(NSString *)primaryTitle primaryAction:(WDGSheetBlock)primaryAction secondaryTitle:(NSString *)secondaryTitle {
    WDGSheetController *sheet=[self new];
    sheet.sheetTitle=title;sheet.sheetRows=rows;sheet.sheetFootnote=footnote;sheet.footnoteWarning=warning;
    sheet.primaryTitle=primaryTitle;sheet.primaryAction=primaryAction;sheet.secondaryTitle=secondaryTitle;
    return sheet;
}
- (UIView *)contentView {
    if(!_contentView)[self buildContentView];
    return _contentView;
}
- (void)buildContentView {
    UIView *root=[UIView new];root.translatesAutoresizingMaskIntoConstraints=NO;root.backgroundColor=UIColor.clearColor;
    _contentView=root;
    UIScrollView *scroll=[UIScrollView new];scroll.translatesAutoresizingMaskIntoConstraints=NO;
    scroll.showsVerticalScrollIndicator=NO;scroll.showsHorizontalScrollIndicator=NO;scroll.alwaysBounceVertical=NO;scroll.alwaysBounceHorizontal=NO;
    scroll.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;[root addSubview:scroll];
    NSLayoutConstraint *fitsContent=[scroll.heightAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.heightAnchor];fitsContent.priority=UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:root.leadingAnchor constant:kWDGPadding],
        [scroll.trailingAnchor constraintEqualToAnchor:root.trailingAnchor constant:-kWDGPadding],
        [scroll.topAnchor constraintEqualToAnchor:root.topAnchor constant:kWDGPadding+8],
        [scroll.bottomAnchor constraintEqualToAnchor:root.bottomAnchor constant:-8],
        fitsContent]];
    UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=8;stack.translatesAutoresizingMaskIntoConstraints=NO;[scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];
    if(self.symbolName.length){
        UIImageSymbolConfiguration *config=[UIImageSymbolConfiguration configurationWithPointSize:28 weight:UIImageSymbolWeightSemibold];
        UIImageView *icon=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:self.symbolName withConfiguration:config]];
        icon.translatesAutoresizingMaskIntoConstraints=NO;icon.contentMode=UIViewContentModeCenter;icon.userInteractionEnabled=NO;
        icon.tintColor=self.primaryDestructive?UIColor.systemRedColor:(self.footnoteWarning?UIColor.systemOrangeColor:WDGSheetAccent());
        icon.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
        [icon.heightAnchor constraintEqualToConstant:32].active=YES;
        [stack addArrangedSubview:icon];[stack setCustomSpacing:8 afterView:icon];
    }
    UILabel *title=[UILabel new];title.translatesAutoresizingMaskIntoConstraints=NO;title.font=[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];title.textColor=UIColor.labelColor;title.numberOfLines=0;title.textAlignment=NSTextAlignmentCenter;title.text=self.sheetTitle;
    title.accessibilityTraits=UIAccessibilityTraitHeader;
    [stack addArrangedSubview:title];[stack setCustomSpacing:16 afterView:title];
    if(self.sheetRows.count){
        NSMutableArray<UIView *> *views=[NSMutableArray array];
        [self.sheetRows enumerateObjectsUsingBlock:^(NSDictionary *row,NSUInteger index,__unused BOOL *stop){if(index>0)[views addObject:[self separatorLine]];[views addObject:[self rowView:row]];}];
        UIStackView *rows=[[UIStackView alloc] initWithArrangedSubviews:views];rows.axis=UILayoutConstraintAxisVertical;rows.spacing=0;rows.translatesAutoresizingMaskIntoConstraints=NO;
        UIView *group=WDGGroupBox();[group addSubview:rows];
        [NSLayoutConstraint activateConstraints:@[
            [rows.leadingAnchor constraintEqualToAnchor:group.leadingAnchor constant:12],
            [rows.trailingAnchor constraintEqualToAnchor:group.trailingAnchor constant:-12],
            [rows.topAnchor constraintEqualToAnchor:group.topAnchor],
            [rows.bottomAnchor constraintEqualToAnchor:group.bottomAnchor]]];
        [stack addArrangedSubview:group];[stack setCustomSpacing:12 afterView:group];
    }
    if(self.sheetFootnote.length){
        UILabel *note=[UILabel new];note.translatesAutoresizingMaskIntoConstraints=NO;note.font=[UIFont systemFontOfSize:13 weight:UIFontWeightRegular];note.numberOfLines=0;
        NSMutableParagraphStyle *para=[NSMutableParagraphStyle new];para.lineSpacing=3;para.paragraphSpacing=4;
        note.attributedText=[[NSAttributedString alloc] initWithString:self.sheetFootnote attributes:@{NSFontAttributeName:note.font,NSForegroundColorAttributeName:UIColor.secondaryLabelColor,NSParagraphStyleAttributeName:para}];
        UIView *box=[UIView new];box.translatesAutoresizingMaskIntoConstraints=NO;[box addSubview:note];
        [NSLayoutConstraint activateConstraints:@[
            [note.leadingAnchor constraintEqualToAnchor:box.leadingAnchor constant:4],
            [note.trailingAnchor constraintEqualToAnchor:box.trailingAnchor constant:-4],
            [note.topAnchor constraintEqualToAnchor:box.topAnchor],
            [note.bottomAnchor constraintEqualToAnchor:box.bottomAnchor]]];
        [stack addArrangedSubview:box];[stack setCustomSpacing:16 afterView:box];
    }
    if(self.primaryTitle.length){
        UIButton *primary=WDGFilledButton(self.primaryTitle,self.primaryDestructive?UIColor.systemRedColor:WDGSheetAccent());
        [primary addTarget:self action:@selector(tapPrimary) forControlEvents:UIControlEventTouchUpInside];primary.accessibilityIdentifier=@"WDG.SheetPrimary";
        [stack addArrangedSubview:primary];[stack setCustomSpacing:4 afterView:primary];
    }
    if(self.secondaryTitle.length){
        UIButton *secondary=WDGPlainButton(self.secondaryTitle);
        [secondary addTarget:self action:@selector(tapSecondary) forControlEvents:UIControlEventTouchUpInside];secondary.accessibilityIdentifier=@"WDG.SheetSecondary";
        [stack addArrangedSubview:secondary];
    }
}
- (UIView *)separatorLine {
    UIView *line=[UIView new];line.translatesAutoresizingMaskIntoConstraints=NO;line.userInteractionEnabled=NO;
    line.backgroundColor=UIColor.separatorColor;
    [line.heightAnchor constraintEqualToConstant:kWDGHairlineHeight].active=YES;return line;
}
- (UIView *)rowView:(NSDictionary *)row {
    UIView *box=[UIView new];box.translatesAutoresizingMaskIntoConstraints=NO;
    UILabel *left=[UILabel new];left.translatesAutoresizingMaskIntoConstraints=NO;left.font=[UIFont systemFontOfSize:15 weight:UIFontWeightRegular];left.textColor=UIColor.secondaryLabelColor;left.text=row[@"label"];left.numberOfLines=1;
    [left setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    UILabel *right=[UILabel new];right.translatesAutoresizingMaskIntoConstraints=NO;
    right.font=[row[@"mono"] boolValue]?[UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold]:[UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    right.textColor=UIColor.labelColor;right.text=row[@"value"];right.numberOfLines=1;right.textAlignment=NSTextAlignmentRight;
    right.lineBreakMode=[row[@"middle"] boolValue]?NSLineBreakByTruncatingMiddle:NSLineBreakByTruncatingTail;
    [right setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [box addSubview:left];[box addSubview:right];
    box.isAccessibilityElement=YES;box.accessibilityLabel=[NSString stringWithFormat:@"%@，%@",row[@"label"]?:@"",row[@"value"]?:@""];
    [NSLayoutConstraint activateConstraints:@[
        [left.leadingAnchor constraintEqualToAnchor:box.leadingAnchor],
        [left.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        [right.trailingAnchor constraintEqualToAnchor:box.trailingAnchor],
        [right.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
        [left.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-12],
        [box.heightAnchor constraintEqualToConstant:44]]];
    return box;
}
- (void)tapPrimary {
    if(self.dismissed||!self.requestClose)return;
    WDGSheetBlock action=[self.primaryAction copy];self.primaryAction=nil;self.secondaryAction=nil;
    self.dismissed=YES;self.requestClose(action);
}
- (void)tapSecondary {
    if(self.dismissed||!self.requestClose)return;
    WDGSheetBlock action=[self.secondaryAction copy];self.primaryAction=nil;self.secondaryAction=nil;
    self.dismissed=YES;self.requestClose(action);
}
@end

static const CGFloat kWDGMenuRowHeight=48;
static const CGFloat kWDGMenuCheckSide=16;

@interface WDGSwitch : UISwitch
@property(nonatomic,copy) void (^onToggle)(BOOL on);
@end
@implementation WDGSwitch
- (void)fireToggle { if(self.onToggle) self.onToggle(self.isOn); }
- (void)layoutSubviews {
    [super layoutSubviews];
    self.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
    UIColor *accent=WDGSheetAccent();
    if(![self.onTintColor isEqual:accent]) self.onTintColor=accent;
}
@end

@interface WDGMenuItem : NSObject
@property(nonatomic,copy) NSString *title;
@property(nonatomic,assign) BOOL checked;
@property(nonatomic,assign) BOOL destructive;
@property(nonatomic,assign) BOOL enabled;
@property(nonatomic,assign) BOOL isSwitch;
@property(nonatomic,assign) BOOL showsChevron;
@property(nonatomic,assign) BOOL switchOn;
@property(nonatomic,copy) NSString *symbol;
@property(nonatomic,copy) NSString *value;
@property(nonatomic,copy) NSString *section;
@property(nonatomic,copy) NSString *footer;
@property(nonatomic,copy) NSString *identifier;
@property(nonatomic,weak) UIControl *rowView;
@property(nonatomic,copy) WDGSheetBlock action;
@property(nonatomic,copy) void (^switchHandler)(BOOL on);
+ (instancetype)itemWithTitle:(NSString *)title checked:(BOOL)checked destructive:(BOOL)destructive action:(WDGSheetBlock)action;
+ (instancetype)switchItemWithTitle:(NSString *)title on:(BOOL)on handler:(void (^)(BOOL on))handler;
@end

@implementation WDGMenuItem
- (instancetype)init {if((self=[super init]))_enabled=YES;return self;}
+ (instancetype)itemWithTitle:(NSString *)title checked:(BOOL)checked destructive:(BOOL)destructive action:(WDGSheetBlock)action {
    WDGMenuItem *item=[self new];item.title=title?:@"";item.checked=checked;item.destructive=destructive;item.action=action;return item;
}
+ (instancetype)switchItemWithTitle:(NSString *)title on:(BOOL)on handler:(void (^)(BOOL))handler {
    WDGMenuItem *item=[self new];item.title=title?:@"";item.isSwitch=YES;item.switchOn=on;item.switchHandler=handler;return item;
}
@end

@interface WDGPanel : NSObject
@property(nonatomic,strong) WDGPassWindow *window;
@property(nonatomic,weak) UIWindow *previousKey;
@property(nonatomic,strong) UIView *bubble;
@property(nonatomic,strong) UIControl *scrim;
@property(nonatomic,strong) UIView *card;
@property(nonatomic,strong) UILabel *productLabel;
@property(nonatomic,strong) UILabel *detailLabel;
@property(nonatomic,strong) UILabel *statusLabel;
@property(nonatomic,strong) UILabel *statusDetail;
@property(nonatomic,strong) UILabel *versionLabel;
@property(nonatomic,strong) UIView *statusDot;
@property(nonatomic,strong) UILabel *lanesBadge;
@property(nonatomic,strong) UILabel *clockDetail;
@property(nonatomic,strong) UIActivityIndicatorView *clockSpinner;
@property(nonatomic) BOOL waitingForClock;
@property(nonatomic,strong) UILabel *settingsDetail;
@property(nonatomic,strong) UIDatePicker *datePicker;
@property(nonatomic,strong) UIControl *timeButton;
@property(nonatomic,strong) UILabel *timeValue;
@property(nonatomic,strong) NSDate *dateBeforeEditing;
@property(nonatomic,strong) UITextField *maximumAmount;
@property(nonatomic,strong) UIButton *primaryButton;
@property(nonatomic,strong) UIButton *cancelButton;
@property(nonatomic,strong) NSTimer *refreshTimer;
@property(nonatomic,assign) NSUInteger concurrentLanes;
@property(nonatomic,strong) WDGOverlayView *overlay;
@property(nonatomic,assign) BOOL overlayBusy;
@property(nonatomic,copy) NSArray<WDGMenuItem *> *menuItems;
@property(nonatomic,strong) WDGSheetController *activeSheet;
+ (instancetype)shared;
- (void)presentSheet:(WDGSheetController *)sheet;
- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<WDGMenuItem *> *)items;
- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<WDGMenuItem *> *)items dismissTitle:(NSString *)dismissTitle;
- (void)showSettings;
- (void)dismissOverlayWithAction:(WDGSheetBlock)action;
- (void)removeOverlayImmediately;
- (void)closePanelImmediately;
- (void)closePanelAnimated:(BOOL)animated;
- (void)scheduleDetailOnce;
@end
@implementation WDGPanel
+ (instancetype)shared {static WDGPanel *p;static dispatch_once_t once;dispatch_once(&once,^{p=[self new];});return p;}
- (instancetype)init {
    if((self=[super init])) {
        _concurrentLanes=1;
        NSNotificationCenter *n=NSNotificationCenter.defaultCenter;
        [n addObserver:self selector:@selector(becameActive:) name:UIApplicationDidBecomeActiveNotification object:nil];
        [n addObserver:self selector:@selector(enteredBackground:) name:UIApplicationDidEnterBackgroundNotification object:nil];
        [n addObserver:self selector:@selector(stateChanged:) name:WDGStateDidChange object:nil];
    }
    return self;
}
- (UIColor *)accent {return WDGSheetAccent();}
- (UILabel *)label:(CGFloat)size weight:(UIFontWeight)weight {
    UILabel *l=[UILabel new];l.font=[UIFont systemFontOfSize:size weight:weight];l.textColor=UIColor.labelColor;l.numberOfLines=0;l.translatesAutoresizingMaskIntoConstraints=NO;return l;
}
- (UIButton *)iconButton:(NSString *)symbol action:(SEL)selector label:(NSString *)label {
    UIButton *b=[UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *config=[UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:config] forState:UIControlStateNormal];b.tintColor=UIColor.secondaryLabelColor;
    b.accessibilityLabel=label;[b addTarget:self action:selector forControlEvents:UIControlEventTouchUpInside];
    [b.widthAnchor constraintEqualToConstant:44].active=YES;[b.heightAnchor constraintEqualToConstant:44].active=YES;return b;
}
- (UIView *)hairline {
    UIView *line=[UIView new];line.translatesAutoresizingMaskIntoConstraints=NO;line.userInteractionEnabled=NO;
    line.backgroundColor=UIColor.separatorColor;
    [line.heightAnchor constraintEqualToConstant:kWDGHairlineHeight].active=YES;return line;
}
- (UILabel *)rowTitle:(NSString *)text {
    UILabel *l=[self label:15 weight:UIFontWeightMedium];l.text=text;l.numberOfLines=1;l.lineBreakMode=NSLineBreakByTruncatingTail;l.userInteractionEnabled=NO;
    [l setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh+1 forAxis:UILayoutConstraintAxisHorizontal];
    [l setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    return l;
}
- (UILabel *)rowDetail:(NSString *)text {
    UILabel *l=[self label:11 weight:UIFontWeightRegular];l.text=text;l.numberOfLines=1;l.lineBreakMode=NSLineBreakByTruncatingTail;l.textColor=UIColor.secondaryLabelColor;l.userInteractionEnabled=NO;
    [l setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh-1 forAxis:UILayoutConstraintAxisHorizontal];
    [l setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    return l;
}
- (UILabel *)rowValue:(NSString *)text mono:(BOOL)mono {
    UILabel *l=[UILabel new];l.font=mono?[UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold]:[UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    l.text=text;l.textColor=UIColor.labelColor;l.numberOfLines=1;l.textAlignment=NSTextAlignmentRight;l.lineBreakMode=NSLineBreakByClipping;
    [l setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh+10 forAxis:UILayoutConstraintAxisHorizontal];
    [l setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    l.translatesAutoresizingMaskIntoConstraints=NO;l.userInteractionEnabled=NO;return l;
}
- (UIControl *)rowWithSymbol:(NSString *)symbol title:(UILabel *)title detail:(UILabel *)detail value:(UIView *)value chevron:(BOOL)chevron {
    UIControl *row=[WDGRowControl new];row.translatesAutoresizingMaskIntoConstraints=NO;row.layer.cornerRadius=10;row.layer.cornerCurve=kCACornerCurveContinuous;row.layer.masksToBounds=YES;
    UIImageView *icon=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol]];
    icon.tintColor=[self accent];icon.contentMode=UIViewContentModeScaleAspectFit;icon.translatesAutoresizingMaskIntoConstraints=NO;icon.userInteractionEnabled=NO;[row addSubview:icon];
    NSMutableArray<UIView *> *texts=[NSMutableArray arrayWithObject:title];if(detail)[texts addObject:detail];
    UIStackView *textStack=[[UIStackView alloc] initWithArrangedSubviews:texts];
    textStack.axis=UILayoutConstraintAxisVertical;textStack.spacing=2;textStack.translatesAutoresizingMaskIntoConstraints=NO;textStack.userInteractionEnabled=NO;[row addSubview:textStack];
    NSMutableArray<NSLayoutConstraint *> *rules=[NSMutableArray arrayWithObjects:
        [icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],
        [icon.widthAnchor constraintEqualToConstant:kWDGIconSide],
        [icon.heightAnchor constraintEqualToConstant:kWDGIconSide],
        [textStack.leadingAnchor constraintEqualToAnchor:icon.trailingAnchor constant:12],
        [textStack.topAnchor constraintEqualToAnchor:row.topAnchor constant:kWDGRowPadding],
        [textStack.bottomAnchor constraintEqualToAnchor:row.bottomAnchor constant:-kWDGRowPadding],
        [title.heightAnchor constraintGreaterThanOrEqualToConstant:18],
        [row.heightAnchor constraintGreaterThanOrEqualToConstant:kWDGRowMinHeight],nil];
    UIView *right=nil;
    if(chevron){
        UIImageView *arrow=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"chevron.right"]];
        arrow.tintColor=UIColor.tertiaryLabelColor;arrow.contentMode=UIViewContentModeScaleAspectFit;arrow.translatesAutoresizingMaskIntoConstraints=NO;arrow.userInteractionEnabled=NO;[row addSubview:arrow];
        [rules addObjectsFromArray:@[[arrow.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],[arrow.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],[arrow.widthAnchor constraintEqualToConstant:12],[arrow.heightAnchor constraintEqualToConstant:16]]];
        right=arrow;
    }
    if(value){
        [row addSubview:value];
        if(right)[rules addObjectsFromArray:@[[value.trailingAnchor constraintEqualToAnchor:right.leadingAnchor constant:-10],[value.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]]];
        else [rules addObjectsFromArray:@[[value.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],[value.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]]];
        right=value;
    }
    if(right)[rules addObject:[textStack.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-10]];
    else [rules addObject:[textStack.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor]];
    [NSLayoutConstraint activateConstraints:rules];return row;
}
- (void)becameActive:(NSNotification *)n {[self ensureWindow];}
- (void)enteredBackground:(NSNotification *)n {[self closePanelImmediately];self.window.hidden=YES;}
- (void)stateChanged:(NSNotification *)n {[self refresh];}
- (void)ensureWindow {
    if(UIApplication.sharedApplication.applicationState!=UIApplicationStateActive)return;
    if(self.window){self.window.hidden=NO;return;}
    UIWindowScene *scene=nil;
    for(UIScene *s in UIApplication.sharedApplication.connectedScenes)if([s isKindOfClass:UIWindowScene.class]&&s.activationState==UISceneActivationStateForegroundActive){scene=(UIWindowScene *)s;break;}
    WDGPassWindow *w=scene?[[WDGPassWindow alloc] initWithWindowScene:scene]:[[WDGPassWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    w.frame=UIScreen.mainScreen.bounds;w.backgroundColor=UIColor.clearColor;w.windowLevel=UIWindowLevelAlert+2;
    UIViewController *root=[UIViewController new];root.view.backgroundColor=UIColor.clearColor;w.rootViewController=root;self.window=w;
    // Bubble is a plain container, not a UIButton carrying the icon: a
    // UIButton manages its own imageView ordering, so glass inserted into
    // the button ends up covering the bag instead of sitting behind it
    // (0.9.19 regression: pale pink disc, no icon). Glass at the back,
    // a separate UIImageView on top, and a clear button on top of that
    // for taps. Container also opts out of alert-window tint dimming,
    // which the old white icon survived but the red icon does not.
    UIView *bubbleView=[UIView new];self.bubble=bubbleView;
    bubbleView.frame=CGRectMake(w.bounds.size.width-49,MAX(130,w.bounds.size.height*0.30),46,46);
    bubbleView.autoresizingMask=UIViewAutoresizingFlexibleLeftMargin|UIViewAutoresizingFlexibleTopMargin;
    bubbleView.layer.cornerRadius=23;bubbleView.layer.cornerCurve=kCACornerCurveContinuous;
    bubbleView.layer.shadowColor=UIColor.blackColor.CGColor;bubbleView.layer.shadowOpacity=0.18;bubbleView.layer.shadowRadius=7;bubbleView.layer.shadowOffset=CGSizeMake(0,3);
    bubbleView.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
    // Thin material for the 46pt bubble only: SystemMaterial reads as a solid
    // frosted disc at this size, while Thin lets the page show through.
    // Cards keep SystemMaterial. Only valid if the overlay window's blur
    // really samples the page behind it (confirmed on device 2026-11-19).
    UIVisualEffectView *bubbleGlass=WDGMakeGlassWithStyle(23, UIBlurEffectStyleSystemThinMaterial);
    bubbleGlass.translatesAutoresizingMaskIntoConstraints=YES;bubbleGlass.frame=bubbleView.bounds;
    bubbleGlass.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;bubbleGlass.userInteractionEnabled=NO;
    [bubbleView addSubview:bubbleGlass];
    UIImageView *bag=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"bag.fill"]];
    bag.tintColor=[self accent];bag.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;bag.contentMode=UIViewContentModeScaleAspectFit;bag.translatesAutoresizingMaskIntoConstraints=NO;bag.userInteractionEnabled=NO;
    [bubbleView addSubview:bag];
    [NSLayoutConstraint activateConstraints:@[[bag.centerXAnchor constraintEqualToAnchor:bubbleView.centerXAnchor],[bag.centerYAnchor constraintEqualToAnchor:bubbleView.centerYAnchor],[bag.widthAnchor constraintEqualToConstant:24],[bag.heightAnchor constraintEqualToConstant:24]]];
    UIButton *b=[UIButton buttonWithType:UIButtonTypeCustom];b.frame=bubbleView.bounds;b.autoresizingMask=UIViewAutoresizingFlexibleWidth|UIViewAutoresizingFlexibleHeight;b.backgroundColor=UIColor.clearColor;
    b.accessibilityLabel=@"打开抢购面板";b.accessibilityIdentifier=@"WDG.FloatingButton";
    [b addTarget:self action:@selector(togglePanel) forControlEvents:UIControlEventTouchUpInside];
    [b addTarget:self action:@selector(bubblePressDown) forControlEvents:UIControlEventTouchDown];
    [b addTarget:self action:@selector(bubblePressUp) forControlEvents:UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];
    [b addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(drag:)]];
    [bubbleView addSubview:b];
    [root.view addSubview:bubbleView];w.hidden=NO;
    [WDGCore.shared recordEvent:@"overlay_ready" details:@{@"version":WDGVersion,@"build":WDGBuildID}];
}
- (void)bubblePressDown {[UIView animateWithDuration:0.10 animations:^{self.bubble.transform=CGAffineTransformMakeScale(0.93,0.93);}];}
- (void)bubblePressUp {[UIView animateWithDuration:0.15 animations:^{self.bubble.transform=CGAffineTransformIdentity;}];}
- (void)buttonPressDown:(UIButton *)sender {[UIView animateWithDuration:0.10 animations:^{sender.transform=CGAffineTransformMakeScale(0.93,0.93);}];}
- (void)buttonPressUp:(UIButton *)sender {[UIView animateWithDuration:0.15 animations:^{sender.transform=CGAffineTransformIdentity;}];}
- (void)drag:(UIPanGestureRecognizer *)g {
    if(g.state==UIGestureRecognizerStateBegan)self.bubble.transform=CGAffineTransformIdentity;
    CGPoint d=[g translationInView:self.window],p=self.bubble.center;
    self.bubble.center=CGPointMake(MIN(MAX(p.x+d.x,26),self.window.bounds.size.width-26),MIN(MAX(p.y+d.y,MAX(self.window.safeAreaInsets.top,24)+26),self.window.bounds.size.height-MAX(self.window.safeAreaInsets.bottom,20)-26));
    [g setTranslation:CGPointZero inView:self.window];
    if(g.state==UIGestureRecognizerStateEnded){CGPoint c=self.bubble.center;c.x=c.x<self.window.bounds.size.width/2?26:self.window.bounds.size.width-26;[UIView animateWithDuration:0.25 delay:0 usingSpringWithDamping:0.75 initialSpringVelocity:0 options:0 animations:^{self.bubble.center=c;} completion:nil];}
}
- (void)togglePanel {if(self.card&&!self.card.hidden)[self closePanel];else [self openPanel];}
- (void)openPanel {
    [self ensureWindow];if(!self.window)return;[self removeOverlayImmediately];WDGRefreshTradeSnapshot();
    [WDGCore.shared refreshServerClock];
    // Measure the server offset whenever the panel opens (reuses a result
    // under two minutes old) so 时间校准 is ready before a task is set.
    [WDGCore.shared calibrateServerClockMaxAge:120 completion:nil];
    for(UIWindow *w in self.window.windowScene.windows)if(w.isKeyWindow&&w!=self.window)self.previousKey=w;
    if(!self.previousKey){id<UIApplicationDelegate> d=UIApplication.sharedApplication.delegate;if([d respondsToSelector:@selector(window)])self.previousKey=d.window;}
    if(!self.card)[self buildCard];
    self.scrim.hidden=NO;self.card.hidden=NO;self.bubble.hidden=YES;[self.window makeKeyWindow];
    // Liquid entry: spring pop + scrim fade. Close stays instant on purpose:
    // close also runs when the app backgrounds, where an animation would be
    // cut off mid-flight and could leave the card visible on return.
    [self.card.layer removeAllAnimations];
    self.card.transform=CGAffineTransformMakeScale(0.96,0.96);self.card.alpha=0;self.scrim.alpha=0;
    [UIView animateWithDuration:kWDGCardSpringDuration delay:0 usingSpringWithDamping:0.82 initialSpringVelocity:0 options:0 animations:^{
        self.card.transform=CGAffineTransformIdentity;self.card.alpha=1;self.scrim.alpha=1;
    } completion:nil];
    if(self.datePicker.date.timeIntervalSinceNow<2){self.datePicker.date=[NSDate dateWithTimeIntervalSinceNow:120];self.datePicker.date=[self selectedMinute];}
    [self updateTimeDisplay];
    [self.refreshTimer invalidate];self.refreshTimer=[NSTimer timerWithTimeInterval:0.25 target:self selector:@selector(refresh) userInfo:nil repeats:YES];
    [NSRunLoop.mainRunLoop addTimer:self.refreshTimer forMode:NSRunLoopCommonModes];[self refresh];
}
- (void)closePanel {[self closePanelAnimated:YES];}
- (void)closePanelAnimated:(BOOL)animated {
    if(!animated||self.card.hidden){[self closePanelImmediately];return;}
    // User-triggered close gets an exit animation (open is a spring pop;
    // a hard cut on close reads as a glitch). Backgrounding keeps the
    // instant path: an animation cut off mid-flight could leave the card
    // visible on return. The teardown is idempotent, so a second close
    // tap mid-animation is harmless.
    [self.card.layer removeAllAnimations];
    [UIView animateWithDuration:0.20 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        self.card.alpha=0;self.scrim.alpha=0;self.card.transform=CGAffineTransformMakeScale(0.97,0.97);
    } completion:^(BOOL finished){
        [self closePanelImmediately];
        self.card.transform=CGAffineTransformIdentity;self.card.alpha=1;self.scrim.alpha=1;
    }];
}
- (void)closePanelImmediately {
    [self removeOverlayImmediately];
    [self.card endEditing:YES];
    if(self.dateBeforeEditing){self.datePicker.date=self.dateBeforeEditing;self.dateBeforeEditing=nil;}
    [self.window.rootViewController dismissViewControllerAnimated:NO completion:nil];
    self.card.hidden=YES;self.scrim.hidden=YES;self.bubble.hidden=NO;
    [self.refreshTimer invalidate];self.refreshTimer=nil;[self.previousKey makeKeyWindow];self.previousKey=nil;
}
- (void)buildCard {
    UIView *root=self.window.rootViewController.view;
    self.scrim=[UIControl new];self.scrim.backgroundColor=[UIColor colorWithWhite:0 alpha:0.22];self.scrim.translatesAutoresizingMaskIntoConstraints=NO;self.scrim.accessibilityLabel=@"收起面板";self.scrim.accessibilityIdentifier=@"WDG.PanelScrim";
    [self.scrim addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];[root addSubview:self.scrim];
    [NSLayoutConstraint activateConstraints:@[[self.scrim.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],[self.scrim.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],[self.scrim.topAnchor constraintEqualToAnchor:root.topAnchor],[self.scrim.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]]];
    self.card=[UIView new];self.card.backgroundColor=UIColor.clearColor;self.card.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;self.card.layer.cornerRadius=kWDGCardRadius;self.card.layer.cornerCurve=kCACornerCurveContinuous;
    self.card.layer.shadowColor=UIColor.blackColor.CGColor;self.card.layer.shadowOpacity=0.10;self.card.layer.shadowRadius=26;self.card.layer.shadowOffset=CGSizeMake(0,12);
    self.card.translatesAutoresizingMaskIntoConstraints=NO;[root addSubview:self.card];
    UIView *cardEdge=WDGEdgeView(kWDGCardRadius);[self.card addSubview:cardEdge];
    [NSLayoutConstraint activateConstraints:@[[cardEdge.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:-1],[cardEdge.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:1],[cardEdge.topAnchor constraintEqualToAnchor:self.card.topAnchor constant:-1],[cardEdge.bottomAnchor constraintEqualToAnchor:self.card.bottomAnchor constant:1]]];
    UIVisualEffectView *cardGlass=WDGMakeGlass(kWDGCardRadius);[self.card addSubview:cardGlass];
    [NSLayoutConstraint activateConstraints:@[
        [cardGlass.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor],
        [cardGlass.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor],
        [cardGlass.topAnchor constraintEqualToAnchor:self.card.topAnchor],
        [cardGlass.bottomAnchor constraintEqualToAnchor:self.card.bottomAnchor]]];
    CGFloat width=MIN(kWDGCardMaxWidth,self.window.bounds.size.width-kWDGCardScreenMargin);
    // Safe-area aware: the card never runs under the notch / home indicator.
    [NSLayoutConstraint activateConstraints:@[[self.card.centerXAnchor constraintEqualToAnchor:root.centerXAnchor],[self.card.centerYAnchor constraintEqualToAnchor:root.centerYAnchor],[self.card.widthAnchor constraintEqualToConstant:width],[self.card.topAnchor constraintGreaterThanOrEqualToAnchor:root.safeAreaLayoutGuide.topAnchor constant:16],[self.card.bottomAnchor constraintLessThanOrEqualToAnchor:root.safeAreaLayoutGuide.bottomAnchor constant:-16]]];
    UIScrollView *scroll=[UIScrollView new];scroll.translatesAutoresizingMaskIntoConstraints=NO;scroll.showsVerticalScrollIndicator=NO;scroll.alwaysBounceVertical=NO;scroll.keyboardDismissMode=UIScrollViewKeyboardDismissModeInteractive;scroll.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;[self.card addSubview:scroll];
    // 固定底区（状态行 + 可选 statusDetail + 主按钮/取消抢购 + 版本行）整块在 scroll 之外：
    // 高度由内容决定、竖直不可压缩，卡片触到 0.72 屏高上限时只压 scroll，底区永远完整可见。
    UIStackView *footer=[UIStackView new];footer.axis=UILayoutConstraintAxisVertical;footer.spacing=kWDGSectionGap;footer.translatesAutoresizingMaskIntoConstraints=NO;
    [footer setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [self.card addSubview:footer];
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:kWDGPadding],
        [scroll.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:-kWDGPadding],
        [scroll.topAnchor constraintEqualToAnchor:self.card.topAnchor constant:8],
        [scroll.bottomAnchor constraintEqualToAnchor:footer.topAnchor constant:-kWDGScrollFooterGap],
        [footer.leadingAnchor constraintEqualToAnchor:self.card.leadingAnchor constant:kWDGPadding],
        [footer.trailingAnchor constraintEqualToAnchor:self.card.trailingAnchor constant:-kWDGPadding],
        [footer.bottomAnchor constraintEqualToAnchor:self.card.bottomAnchor constant:-8]]];
    NSLayoutConstraint *fitsContent=[scroll.heightAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.heightAnchor];fitsContent.priority=UILayoutPriorityDefaultHigh;
    NSLayoutConstraint *softCap=[self.card.heightAnchor constraintLessThanOrEqualToAnchor:root.heightAnchor multiplier:kWDGCardMaxHeightRatio];
    [NSLayoutConstraint activateConstraints:@[fitsContent,softCap]];
    UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=kWDGSectionGap;stack.translatesAutoresizingMaskIntoConstraints=NO;[scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[[stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],[stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],[stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],[stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],[stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];
    // Header: title on the left, ··· (more) and × (close) as 44pt targets on the right.
    UILabel *title=[self label:20 weight:UIFontWeightBold];title.text=@"微店抢购";title.numberOfLines=1;title.accessibilityTraits=UIAccessibilityTraitHeader;
    UIButton *more=[self iconButton:@"ellipsis.circle" action:@selector(showMore) label:@"更多"],*close=[self iconButton:@"xmark.circle.fill" action:@selector(closePanel) label:@"收起面板"];
    more.accessibilityIdentifier=@"WDG.More";close.accessibilityIdentifier=@"WDG.ClosePanel";
    UIStackView *header=[[UIStackView alloc] initWithArrangedSubviews:@[title,more,close]];header.axis=UILayoutConstraintAxisHorizontal;header.alignment=UIStackViewAlignmentCenter;header.spacing=0;[stack addArrangedSubview:header];
    [stack setCustomSpacing:4 afterView:header];
    self.productLabel=[self label:15 weight:UIFontWeightMedium];self.productLabel.numberOfLines=2;self.productLabel.userInteractionEnabled=NO;
    self.detailLabel=[self rowDetail:nil];self.detailLabel.lineBreakMode=NSLineBreakByTruncatingMiddle;
    UIControl *product=[self rowWithSymbol:@"bag" title:self.productLabel detail:self.detailLabel value:nil chevron:YES];
    product.accessibilityIdentifier=@"WDG.CartTarget";product.accessibilityLabel=@"选择商品";[product addTarget:self action:@selector(chooseCartTarget) forControlEvents:UIControlEventTouchUpInside];
    self.datePicker=[UIDatePicker new];self.datePicker.datePickerMode=UIDatePickerModeDateAndTime;self.datePicker.preferredDatePickerStyle=UIDatePickerStyleWheels;self.datePicker.minuteInterval=1;
    self.datePicker.locale=[[NSLocale alloc] initWithLocaleIdentifier:@"zh_CN"];self.datePicker.timeZone=NSTimeZone.localTimeZone;self.datePicker.date=[NSDate dateWithTimeIntervalSinceNow:120];self.datePicker.date=[self selectedMinute];self.datePicker.accessibilityIdentifier=@"WDG.FireAt";
    self.timeValue=[self rowValue:nil mono:YES];
    self.timeButton=[self rowWithSymbol:@"clock" title:[self rowTitle:@"开抢时间"] detail:[self rowDetail:@"整分开抢"] value:self.timeValue chevron:YES];
    self.timeButton.accessibilityIdentifier=@"WDG.OpenTimePicker";[self.timeButton addTarget:self action:@selector(showTimePicker) forControlEvents:UIControlEventTouchUpInside];
    UIView *amountBox=[UIView new];amountBox.translatesAutoresizingMaskIntoConstraints=NO;
    UILabel *currency=[self label:15 weight:UIFontWeightSemibold];currency.text=@"¥";currency.textColor=UIColor.secondaryLabelColor;currency.numberOfLines=1;
    self.maximumAmount=[UITextField new];self.maximumAmount.placeholder=@"未填写";self.maximumAmount.borderStyle=UITextBorderStyleNone;self.maximumAmount.backgroundColor=UIColor.clearColor;self.maximumAmount.keyboardType=UIKeyboardTypeDecimalPad;self.maximumAmount.textAlignment=NSTextAlignmentRight;self.maximumAmount.font=[UIFont monospacedDigitSystemFontOfSize:20 weight:UIFontWeightSemibold];self.maximumAmount.textColor=UIColor.labelColor;self.maximumAmount.tintColor=[self accent];self.maximumAmount.adjustsFontSizeToFitWidth=YES;self.maximumAmount.minimumFontSize=15;self.maximumAmount.accessibilityLabel=@"最高实付，含运费";self.maximumAmount.accessibilityIdentifier=@"WDG.MaximumTotal";self.maximumAmount.translatesAutoresizingMaskIntoConstraints=NO;
    UIToolbar *toolbar=[UIToolbar new];toolbar.tintColor=[self accent];[toolbar sizeToFit];toolbar.items=@[[[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil],[[UIBarButtonItem alloc] initWithTitle:@"完成" style:UIBarButtonItemStyleDone target:self action:@selector(endEditing)]];self.maximumAmount.inputAccessoryView=toolbar;
    [amountBox addSubview:currency];[amountBox addSubview:self.maximumAmount];
    [NSLayoutConstraint activateConstraints:@[[currency.leadingAnchor constraintEqualToAnchor:amountBox.leadingAnchor],[currency.firstBaselineAnchor constraintEqualToAnchor:self.maximumAmount.firstBaselineAnchor],[self.maximumAmount.leadingAnchor constraintEqualToAnchor:currency.trailingAnchor constant:4],[self.maximumAmount.trailingAnchor constraintEqualToAnchor:amountBox.trailingAnchor],[self.maximumAmount.centerYAnchor constraintEqualToAnchor:amountBox.centerYAnchor],[self.maximumAmount.widthAnchor constraintEqualToConstant:96],[self.maximumAmount.heightAnchor constraintEqualToConstant:32],[amountBox.heightAnchor constraintEqualToConstant:32]]];
    [amountBox addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(focusAmount)]];
    UIView *money=[self rowWithSymbol:@"yensign.circle" title:[self rowTitle:@"最高实付"] detail:[self rowDetail:@"含运费，超出即不下单"] value:amountBox chevron:NO];
    money.accessibilityIdentifier=@"WDG.AmountRow";
    self.settingsDetail=[self rowDetail:nil];
    UIControl *settings=[self rowWithSymbol:@"slider.horizontal.3" title:[self rowTitle:@"抢购设置"] detail:self.settingsDetail value:nil chevron:YES];
    settings.accessibilityIdentifier=@"WDG.Settings";[settings addTarget:self action:@selector(showSettings) forControlEvents:UIControlEventTouchUpInside];
    self.clockDetail=[self rowDetail:nil];self.clockDetail.text=[self clockRowSummary:WDGCore.shared.status];
    self.clockSpinner=[[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    self.clockSpinner.hidesWhenStopped=YES;self.clockSpinner.translatesAutoresizingMaskIntoConstraints=NO;self.clockSpinner.userInteractionEnabled=NO;
    [self.clockSpinner.widthAnchor constraintEqualToConstant:20].active=YES;
    UIControl *clockRow=[self rowWithSymbol:@"checkmark.seal" title:[self rowTitle:@"时间校准"] detail:self.clockDetail value:self.clockSpinner chevron:NO];
    clockRow.accessibilityIdentifier=@"WDG.ClockRow";clockRow.accessibilityHint=@"轻点重新校准";
    [clockRow addTarget:self action:@selector(recalibrateClock) forControlEvents:UIControlEventTouchUpInside];
    // Two inset groups: what/when/how much, then how (settings + clock status).
    UIView *mainGroup=[self groupWithRows:@[product,self.timeButton,money]];
    UIView *infoGroup=[self groupWithRows:@[settings,clockRow]];
    [stack addArrangedSubview:mainGroup];[stack addArrangedSubview:infoGroup];
    self.lanesBadge=[self label:12 weight:UIFontWeightSemibold];self.lanesBadge.textColor=UIColor.systemOrangeColor;self.lanesBadge.numberOfLines=1;self.lanesBadge.hidden=YES;self.lanesBadge.accessibilityIdentifier=@"WDG.ConcurrentLanesBadge";[stack addArrangedSubview:self.lanesBadge];
    self.statusDot=[UIView new];self.statusDot.layer.cornerRadius=4;self.statusDot.backgroundColor=[self accent];self.statusDot.translatesAutoresizingMaskIntoConstraints=NO;
    [self.statusDot.widthAnchor constraintEqualToConstant:8].active=YES;[self.statusDot.heightAnchor constraintEqualToConstant:8].active=YES;
    self.statusLabel=[self label:15 weight:UIFontWeightSemibold];self.statusLabel.font=[UIFont monospacedDigitSystemFontOfSize:15 weight:UIFontWeightSemibold];self.statusLabel.textColor=UIColor.labelColor;self.statusLabel.numberOfLines=0;self.statusLabel.lineBreakMode=NSLineBreakByWordWrapping;self.statusLabel.accessibilityIdentifier=@"WDG.Countdown";
    [self.statusLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];[self.statusLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    UIStackView *statusRow=[[UIStackView alloc] initWithArrangedSubviews:@[self.statusDot,self.statusLabel]];statusRow.axis=UILayoutConstraintAxisHorizontal;statusRow.alignment=UIStackViewAlignmentCenter;statusRow.spacing=8;
    [statusRow setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];[footer addArrangedSubview:statusRow];
    self.statusDetail=[self label:13 weight:UIFontWeightRegular];self.statusDetail.textColor=UIColor.secondaryLabelColor;self.statusDetail.numberOfLines=4;self.statusDetail.lineBreakMode=NSLineBreakByTruncatingTail;self.statusDetail.hidden=YES;
    [self.statusDetail setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];[self.statusDetail setContentCompressionResistancePriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];
    [footer addArrangedSubview:self.statusDetail];
    [footer setCustomSpacing:12 afterView:self.statusDetail];[footer setCustomSpacing:12 afterView:statusRow];
    // Exactly one action is visible at a time: 设置抢购 (accent) when idle,
    // 取消抢购 (neutral fill, red text) while a task is running.
    self.primaryButton=WDGFilledButton(@"设置抢购",[self accent]);self.primaryButton.accessibilityIdentifier=@"WDG.ArmTask";[self.primaryButton addTarget:self action:@selector(schedule) forControlEvents:UIControlEventTouchUpInside];[self.primaryButton addTarget:self action:@selector(buttonPressDown:) forControlEvents:UIControlEventTouchDown];[self.primaryButton addTarget:self action:@selector(buttonPressUp:) forControlEvents:UIControlEventTouchUpInside|UIControlEventTouchUpOutside|UIControlEventTouchCancel];[footer addArrangedSubview:self.primaryButton];
    self.cancelButton=WDGFilledButton(@"取消抢购",UIColor.tertiarySystemFillColor);[self.cancelButton setTitleColor:UIColor.systemRedColor forState:UIControlStateNormal];[self.cancelButton addTarget:self action:@selector(confirmCancel) forControlEvents:UIControlEventTouchUpInside];self.cancelButton.accessibilityIdentifier=@"WDG.CancelTask";self.cancelButton.hidden=YES;[footer addArrangedSubview:self.cancelButton];
    self.versionLabel=[self label:11 weight:UIFontWeightRegular];self.versionLabel.textColor=UIColor.tertiaryLabelColor;self.versionLabel.textAlignment=NSTextAlignmentCenter;self.versionLabel.numberOfLines=1;self.versionLabel.userInteractionEnabled=NO;
    [self.versionLabel.heightAnchor constraintEqualToConstant:kWDGFooterHitHeight].active=YES;[self.versionLabel setContentCompressionResistancePriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisVertical];
    [footer setCustomSpacing:0 afterView:self.cancelButton];[footer setCustomSpacing:0 afterView:self.primaryButton];
    [footer addArrangedSubview:self.versionLabel];
    [self updateTimeDisplay];
}
// Inset grouped box holding panel rows, with hairlines inset to the text column.
- (UIView *)groupWithRows:(NSArray<UIView *> *)rows {
    UIView *group=WDGGroupBox();
    NSMutableArray<UIView *> *views=[NSMutableArray array];
    [rows enumerateObjectsUsingBlock:^(UIView *row,NSUInteger index,__unused BOOL *stop){
        if(index>0){
            UIView *wrap=[UIView new];wrap.translatesAutoresizingMaskIntoConstraints=NO;wrap.userInteractionEnabled=NO;
            UIView *line=[self hairline];[wrap addSubview:line];
            [NSLayoutConstraint activateConstraints:@[[line.leadingAnchor constraintEqualToAnchor:wrap.leadingAnchor constant:kWDGIconSide+12],[line.trailingAnchor constraintEqualToAnchor:wrap.trailingAnchor],[line.topAnchor constraintEqualToAnchor:wrap.topAnchor],[line.bottomAnchor constraintEqualToAnchor:wrap.bottomAnchor]]];
            [views addObject:wrap];
        }
        [views addObject:row];
    }];
    UIStackView *stack=[[UIStackView alloc] initWithArrangedSubviews:views];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=0;stack.translatesAutoresizingMaskIntoConstraints=NO;
    [group addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:group.leadingAnchor constant:12],
        [stack.trailingAnchor constraintEqualToAnchor:group.trailingAnchor constant:-12],
        [stack.topAnchor constraintEqualToAnchor:group.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:group.bottomAnchor]]];
    return group;
}
- (void)focusAmount {if(self.maximumAmount.enabled)[self.maximumAmount becomeFirstResponder];}
- (void)endEditing {[self.card endEditing:YES];}
- (void)updateTimeDisplay {
    NSDate *date=[self selectedMinute];NSCalendar *calendar=NSCalendar.currentCalendar;NSDateFormatter *df=[NSDateFormatter new];df.locale=[[NSLocale alloc] initWithLocaleIdentifier:@"zh_CN"];df.timeZone=self.datePicker.timeZone?:NSTimeZone.localTimeZone;
    df.dateFormat=@"HH:mm";NSString *clock=[df stringFromDate:date];NSString *day=nil;
    if([calendar isDateInToday:date])day=@"今天";else if([calendar isDateInTomorrow:date])day=@"明天";else {df.dateFormat=@"M月d日";day=[df stringFromDate:date];}
    self.timeValue.text=[NSString stringWithFormat:@"%@ %@",day,clock];self.timeButton.accessibilityLabel=[NSString stringWithFormat:@"开抢时间，%@，精确到整分钟",self.timeValue.text];
}
- (void)showTimePicker {
    if(!self.timeButton.enabled||self.overlay||self.overlayBusy)return;
    [self endEditing];self.dateBeforeEditing=self.datePicker.date;
    WDGOverlayView *overlay=[self beginOverlayWithIdentifier:@"WDG.TimePicker" maxHeightRatio:kWDGTimeCardMaxHeightRatio];
    if(!overlay){self.dateBeforeEditing=nil;return;}
    __weak WDGPanel *weakSelf=self;
    overlay.scrimAction=^{WDGPanel *panel=weakSelf;if(panel)[panel cancelTimePicker];};
    UIView *card=overlay.card;
    UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=12;stack.translatesAutoresizingMaskIntoConstraints=NO;[card addSubview:stack];
    NSLayoutConstraint *fitsContent=[stack.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-kWDGPadding];fitsContent.priority=UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:kWDGPadding],
        [stack.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-kWDGPadding],
        [stack.topAnchor constraintEqualToAnchor:card.topAnchor constant:kWDGPadding],
        [stack.bottomAnchor constraintLessThanOrEqualToAnchor:card.bottomAnchor constant:-kWDGPadding],
        fitsContent]];
    UILabel *title=[self label:17 weight:UIFontWeightSemibold];title.text=@"开抢时间";title.textAlignment=NSTextAlignmentCenter;title.numberOfLines=0;title.accessibilityTraits=UIAccessibilityTraitHeader;[stack addArrangedSubview:title];
    [stack setCustomSpacing:4 afterView:title];
    UILabel *hint=[self label:13 weight:UIFontWeightRegular];hint.text=@"按手机本地时间，整分开抢";hint.textColor=UIColor.secondaryLabelColor;hint.textAlignment=NSTextAlignmentCenter;hint.numberOfLines=0;[stack addArrangedSubview:hint];
    [stack setCustomSpacing:8 afterView:hint];
    [self.datePicker removeFromSuperview];self.datePicker.translatesAutoresizingMaskIntoConstraints=NO;
    self.datePicker.datePickerMode=UIDatePickerModeDateAndTime;self.datePicker.preferredDatePickerStyle=UIDatePickerStyleWheels;self.datePicker.minuteInterval=1;
    [stack addArrangedSubview:self.datePicker];[self.datePicker.heightAnchor constraintEqualToConstant:216].active=YES;
    [stack setCustomSpacing:16 afterView:self.datePicker];
    UIButton *done=WDGFilledButton(@"完成",[self accent]);done.accessibilityIdentifier=@"WDG.TimePickerDone";
    [done addTarget:self action:@selector(finishTimePicker) forControlEvents:UIControlEventTouchUpInside];[stack addArrangedSubview:done];
    [stack setCustomSpacing:4 afterView:done];
    UIButton *cancel=WDGPlainButton(@"取消");cancel.accessibilityIdentifier=@"WDG.TimePickerCancel";
    [cancel addTarget:self action:@selector(cancelTimePicker) forControlEvents:UIControlEventTouchUpInside];[stack addArrangedSubview:cancel];
    [self.window.rootViewController.view layoutIfNeeded];
    // The panel card stays visible while the overlay fades in (dimmed by the
    // overlay scrim) and hides only once the overlay is up: hiding it in
    // beginOverlay leaves a beat of bare dimmed background. Guarded: if the
    // overlay is already being dismissed or removed, the card stays put.
    // (weakSelf is the one declared at the top of this method for scrimAction.)
    [overlay presentWithCompletion:^{WDGPanel *panel=weakSelf;if(panel&&panel.overlay==overlay&&!panel.overlayBusy)panel.card.hidden=YES;}];
}
- (void)cancelTimePicker {
    if(!self.overlay||self.overlayBusy)return;
    if(self.dateBeforeEditing)self.datePicker.date=self.dateBeforeEditing;
    self.dateBeforeEditing=nil;[self updateTimeDisplay];
    [self dismissOverlayWithAction:^{[self.datePicker removeFromSuperview];}];
}
- (void)finishTimePicker {
    if(!self.overlay||self.overlayBusy)return;
    self.datePicker.date=[self selectedMinute];self.dateBeforeEditing=nil;[self updateTimeDisplay];
    [self dismissOverlayWithAction:^{[self.datePicker removeFromSuperview];}];
}
- (BOOL)taskLocked {
    NSString *phase=WDGCore.shared.status[@"task"][@"state"];
    return [@[@"armed",@"firing",@"preheating",@"waitingSale",@"sending",@"unknown"] containsObject:phase?:@""];
}
- (NSString *)settingsSummary {
    NSDictionary *core=WDGCore.shared.status;
    BOOL retryOn=[core[@"retryEnabled"] boolValue];
    NSUInteger window=[core[@"retryWindow"] unsignedIntegerValue]?:60;
    NSString *retry=retryOn?[NSString stringWithFormat:@"自动重试 %lu 秒",(unsigned long)window]:@"不重试";
    NSString *lanes=self.concurrentLanes>1?[NSString stringWithFormat:@"%lu 路并发",(unsigned long)self.concurrentLanes]:@"单路";
    return [NSString stringWithFormat:@"%@ · %@",retry,lanes];
}
// 00:12 under an hour, 1:02:03 above. Rounded up so 00:00 means "now".
static NSString *WDGCountdownText(NSTimeInterval seconds) {
    NSInteger t=(NSInteger)ceil(MAX(0,isfinite(seconds)?seconds:0));
    if(t>=3600)return [NSString stringWithFormat:@"%ld:%02ld:%02ld",(long)(t/3600),(long)(t/60%60),(long)(t%60)];
    return [NSString stringWithFormat:@"%02ld:%02ld",(long)(t/60),(long)(t%60)];
}
// "第 2 次：系统繁忙，请稍后再试（2001）" -> "系统繁忙" for the one-line status.
static NSString *WDGShortError(NSString *text) {
    if(![text isKindOfClass:NSString.class]||!text.length)return @"";
    NSRange colon=[text rangeOfString:@"："];
    if([text hasPrefix:@"第"]&&colon.location!=NSNotFound&&colon.location<8)text=[text substringFromIndex:NSMaxRange(colon)];
    NSRange paren=[text rangeOfString:@"（"];
    if(paren.location!=NSNotFound&&paren.location>=2)text=[text substringToIndex:paren.location];
    NSRange comma=[text rangeOfString:@"，"];
    if(comma.location!=NSNotFound&&comma.location>=2)text=[text substringToIndex:comma.location];
    text=[text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    return text.length>12?[[text substringToIndex:12] stringByAppendingString:@"…"]:text;
}
- (void)refresh {
    if(!self.card)return;
    NSArray *items=WDGCartSelectedLines();NSDictionary *state=WDGCore.shared.status,*task=state[@"task"];NSString *phase=task[@"state"];
    NSString *taskAction=[task[@"action"] isKindOfClass:NSString.class]?task[@"action"]:@"";
    BOOL detailTask=[taskAction isEqualToString:@"detailOnce"]&&[@[@"armed",@"firing",@"preheating",@"sending",@"waitingSale"] containsObject:phase];
    NSString *source=[WDGCartDiagnostics()[@"selectionSource"] isEqual:@"assistant_explicit"]?@"手动指定":@"购物车勾选";
    if(detailTask){self.productLabel.text=@"详情页直提";self.detailLabel.text=@"到点自动点「立即购买」并提交";}
    else if(items.count){NSDictionary *first=items.firstObject;self.productLabel.text=first[@"title"]?:@"购物车商品";self.detailLabel.text=[NSString stringWithFormat:@"%@ · %@ × %@%@",source,first[@"skuTitle"]?:@"默认规格",first[@"quantity"]?:@"?",items.count>1?[NSString stringWithFormat:@" · 共 %lu 件",(unsigned long)items.count]:@""];}
    else {self.productLabel.text=@"选择商品";self.detailLabel.text=@"默认跟随购物车勾选，点此手动指定";}
    BOOL active=[@[@"armed",@"firing",@"preheating",@"waitingSale",@"sending"] containsObject:phase],unknown=[phase isEqual:@"unknown"];
    // Keep-alive / background mode is internal: it stays in 导出诊断 only.
    NSUInteger attempt=[task[@"attempt"] unsignedIntegerValue];
    NSTimeInterval now=NSDate.date.timeIntervalSince1970;
    NSTimeInterval windowLeft=[task[@"retryWindowEndsAt"] isKindOfClass:NSNumber.class]?[task[@"retryWindowEndsAt"] doubleValue]-now:-1;
    NSString *lastError=[task[@"lastError"] isKindOfClass:NSString.class]?task[@"lastError"]:@"";
    NSString *status=nil;
    if([@[@"armed",@"waitingSale"] containsObject:phase]){
        status=[NSString stringWithFormat:@"等待开抢 · %@",WDGCountdownText([task[@"dueAt"] doubleValue]-now)];
    } else if([phase isEqual:@"sending"]&&attempt>1){
        NSString *err=WDGShortError(lastError);
        status=err.length?[NSString stringWithFormat:@"第 %lu 次重试 · %@",(unsigned long)(attempt-1),err]:
            (windowLeft>0?[NSString stringWithFormat:@"第 %lu 次重试 · 剩余 %.0f 秒",(unsigned long)(attempt-1),ceil(windowLeft)]:[NSString stringWithFormat:@"第 %lu 次重试",(unsigned long)(attempt-1)]);
    } else if([phase isEqual:@"sending"]&&attempt==1){
        status=windowLeft>0?[NSString stringWithFormat:@"正在提交 · 剩余 %.0f 秒",ceil(windowLeft)]:@"已提交 · 等待结果";
    } else if([phase isEqual:@"preheating"]&&windowLeft>0&&[task[@"dueAt"] doubleValue]<=now){
        status=[NSString stringWithFormat:@"到点确认中 · 剩余 %.0f 秒",ceil(windowLeft)];
    } else {
        status=@{@"idle":@"尚未设置",@"firing":@"正在提交",@"preheating":@"正在确认订单",@"sending":@"已提交 · 等待结果",@"apiSucceeded":@"下单成功 · 请核对订单",@"failed":@"抢购未成功",@"cancelled":@"已取消",@"fired":@"演练完成",@"unknown":@"结果未知 · 请核对订单"}[phase?:@""]?:@"尚未设置";
    }
    self.statusLabel.text=status;
    NSUInteger lanes=(active||unknown)?MAX((NSUInteger)1,[task[@"concurrentLanes"] unsignedIntegerValue]):self.concurrentLanes;
    self.lanesBadge.text=[NSString stringWithFormat:@"⚠︎ %lu 路并发 · 可能多单",(unsigned long)lanes];
    self.lanesBadge.hidden=lanes<2;
    NSString *reason=[task[@"reason"] isKindOfClass:NSString.class]?task[@"reason"]:@"";
    if(lastError.length&&(active||unknown||[phase isEqual:@"failed"])&&[reason rangeOfString:lastError].location==NSNotFound)
        reason=reason.length?[NSString stringWithFormat:@"%@\n最近错误：%@",reason,lastError]:[@"最近错误：" stringByAppendingString:lastError];
    self.statusDetail.text=reason;self.statusDetail.hidden=!reason.length;
    UIColor *statusColor=[phase isEqual:@"apiSucceeded"]?UIColor.systemGreenColor:((unknown||[phase isEqual:@"failed"])?UIColor.systemOrangeColor:(active?[self accent]:UIColor.tertiaryLabelColor));
    self.statusDot.backgroundColor=statusColor;
    self.primaryButton.hidden=active;self.cancelButton.hidden=!active;
    self.primaryButton.enabled=!active&&!unknown;self.primaryButton.alpha=self.primaryButton.enabled?1:0.5;
    NSString *primaryTitle=unknown?@"请先核对订单结果":@"设置抢购";
    if(![[self.primaryButton titleForState:UIControlStateNormal] isEqualToString:primaryTitle])[self.primaryButton setTitle:primaryTitle forState:UIControlStateNormal];
    self.datePicker.enabled=!active&&!unknown;self.timeButton.enabled=!active&&!unknown;self.timeButton.alpha=self.timeButton.enabled?1:0.5;self.maximumAmount.enabled=!active&&!unknown;
    self.clockDetail.text=[self clockRowSummary:state];
    if([state[@"calibration"][@"state"] isEqual:@"running"])[self.clockSpinner startAnimating];else [self.clockSpinner stopAnimating];
    self.settingsDetail.text=[self settingsSummary];
    self.versionLabel.text=[NSString stringWithFormat:@"微店助手 %@ · %@",state[@"version"],state[@"build"]];
}
- (void)alert:(NSString *)title message:(NSString *)message {
    NSString *line=[[(message?:@"") stringByReplacingOccurrencesOfString:@"\n" withString:@" "] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if([line isEqualToString:title?:@""])line=@"";
    UIAlertController *a=[UIAlertController alertControllerWithTitle:title message:line.length?line:nil preferredStyle:UIAlertControllerStyleAlert];[a addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];[self.window.rootViewController presentViewController:a animated:YES completion:nil];
}
- (CGFloat)overlayCardWidth {
    CGFloat width=CGRectGetWidth(self.card.bounds);
    if(!(width>0))width=MIN(kWDGCardMaxWidth,self.window.bounds.size.width-kWDGCardScreenMargin);
    return width;
}
- (WDGOverlayView *)beginOverlayWithIdentifier:(NSString *)identifier {
    return [self beginOverlayWithIdentifier:identifier maxHeightRatio:kWDGOverlayMaxHeightRatio];
}
- (WDGOverlayView *)beginOverlayWithIdentifier:(NSString *)identifier maxHeightRatio:(CGFloat)ratio {
    if(self.overlay||self.overlayBusy)return nil;
    UIView *root=self.window.rootViewController.view;if(!root)return nil;
    WDGOverlayView *overlay=[[WDGOverlayView alloc] initWithCardWidth:[self overlayCardWidth] maxHeightRatio:ratio];
    overlay.accessibilityIdentifier=identifier;[root addSubview:overlay];
    [NSLayoutConstraint activateConstraints:@[
        [overlay.leadingAnchor constraintEqualToAnchor:root.leadingAnchor],
        [overlay.trailingAnchor constraintEqualToAnchor:root.trailingAnchor],
        [overlay.topAnchor constraintEqualToAnchor:root.topAnchor],
        [overlay.bottomAnchor constraintEqualToAnchor:root.bottomAnchor]]];
    self.overlay=overlay;self.overlayBusy=NO;self.menuItems=nil;self.activeSheet=nil;
    // Hide the panel card while a modal overlay is up: leaving the red primary
    // button visible under the scrim reads as a second, clipped button.
    // The panel scrim hides too: the overlay has its own scrim, and two
    // full-screen scrims stack to ~47% black instead of one even dim.
    self.card.hidden=YES;self.scrim.hidden=YES;
    __weak WDGPanel *weakSelf=self;
    overlay.scrimAction=^{WDGPanel *panel=weakSelf;if(panel)[panel dismissOverlayWithAction:nil];};
    [root layoutIfNeeded];
    return overlay;
}
// Menu rows: [icon] title ........ value [switch | ✓ | ›]. One builder for
// every list (pickers, settings, ···), so rows look and behave the same.
- (WDGRowControl *)menuRowForItem:(WDGMenuItem *)item index:(NSUInteger)index separator:(BOOL)separator {
    WDGRowControl *row=[WDGRowControl new];row.translatesAutoresizingMaskIntoConstraints=NO;row.tag=(NSInteger)index;
    row.accessibilityIdentifier=item.identifier?:[NSString stringWithFormat:@"WDG.MenuRow.%lu",(unsigned long)index];
    row.accessibilityLabel=item.value.length?[NSString stringWithFormat:@"%@，%@",item.title,item.value]:item.title;
    if(item.checked)row.accessibilityTraits=UIAccessibilityTraitSelected;
    CGFloat textLeading=16;
    NSMutableArray<NSLayoutConstraint *> *rules=[NSMutableArray arrayWithObject:[row.heightAnchor constraintGreaterThanOrEqualToConstant:kWDGMenuRowHeight]];
    UIColor *titleColor=item.destructive?UIColor.systemRedColor:UIColor.labelColor;
    if(item.symbol.length){
        UIImageSymbolConfiguration *config=[UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightMedium];
        UIImageView *icon=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:item.symbol withConfiguration:config]];
        icon.tintColor=item.destructive?UIColor.systemRedColor:WDGSheetAccent();icon.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
        icon.contentMode=UIViewContentModeCenter;icon.translatesAutoresizingMaskIntoConstraints=NO;icon.userInteractionEnabled=NO;[row addSubview:icon];
        [rules addObjectsFromArray:@[[icon.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:12],[icon.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],[icon.widthAnchor constraintEqualToConstant:24],[icon.heightAnchor constraintEqualToConstant:24]]];
        textLeading=48;
    }
    if(separator){
        UIView *line=[self menuHairline];[row addSubview:line];
        [rules addObjectsFromArray:@[[line.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:textLeading],[line.trailingAnchor constraintEqualToAnchor:row.trailingAnchor],[line.topAnchor constraintEqualToAnchor:row.topAnchor]]];
    }
    UILabel *label=[UILabel new];label.translatesAutoresizingMaskIntoConstraints=NO;label.userInteractionEnabled=NO;
    label.font=[UIFont systemFontOfSize:16 weight:UIFontWeightRegular];label.textColor=titleColor;label.text=item.title;
    label.numberOfLines=2;label.lineBreakMode=NSLineBreakByTruncatingTail;[row addSubview:label];
    [label setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh+1 forAxis:UILayoutConstraintAxisHorizontal];
    [rules addObjectsFromArray:@[[label.leadingAnchor constraintEqualToAnchor:row.leadingAnchor constant:textLeading],[label.centerYAnchor constraintEqualToAnchor:row.centerYAnchor],[label.topAnchor constraintGreaterThanOrEqualToAnchor:row.topAnchor constant:10],[label.bottomAnchor constraintLessThanOrEqualToAnchor:row.bottomAnchor constant:-10]]];
    UIView *accessory=nil;
    if(item.isSwitch){
        WDGSwitch *toggle=[WDGSwitch new];toggle.translatesAutoresizingMaskIntoConstraints=NO;toggle.onTintColor=WDGSheetAccent();toggle.on=item.switchOn;
        toggle.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;toggle.accessibilityLabel=item.title;toggle.enabled=item.enabled;
        void (^handler)(BOOL)=[item.switchHandler copy];
        __weak WDGSwitch *weakToggle=toggle;
        toggle.onToggle=^(BOOL value){if(handler)handler(value);if(weakToggle)[weakToggle setOn:value animated:YES];};
        [toggle addTarget:toggle action:@selector(fireToggle) forControlEvents:UIControlEventValueChanged];
        [row addSubview:toggle];accessory=toggle;
        [row addTarget:self action:@selector(tapSwitchRow:) forControlEvents:UIControlEventTouchUpInside];
    } else {
        NSString *symbol=item.checked?@"checkmark":(item.showsChevron?@"chevron.right":nil);
        if(symbol){
            UIImageSymbolConfiguration *config=[UIImageSymbolConfiguration configurationWithPointSize:item.checked?15:13 weight:UIImageSymbolWeightSemibold];
            UIImageView *mark=[[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:config]];
            mark.tintColor=item.checked?WDGSheetAccent():UIColor.tertiaryLabelColor;mark.tintAdjustmentMode=UIViewTintAdjustmentModeNormal;
            mark.contentMode=UIViewContentModeCenter;mark.translatesAutoresizingMaskIntoConstraints=NO;mark.userInteractionEnabled=NO;[row addSubview:mark];
            [rules addObjectsFromArray:@[[mark.widthAnchor constraintEqualToConstant:kWDGMenuCheckSide],[mark.heightAnchor constraintEqualToConstant:kWDGMenuCheckSide]]];
            accessory=mark;
        }
        [row addTarget:self action:@selector(menuRowTapped:) forControlEvents:UIControlEventTouchUpInside];
    }
    if(accessory)[rules addObjectsFromArray:@[[accessory.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],[accessory.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]]];
    UIView *right=accessory;
    if(item.value.length){
        UILabel *value=[UILabel new];value.translatesAutoresizingMaskIntoConstraints=NO;value.userInteractionEnabled=NO;
        value.font=[UIFont systemFontOfSize:16 weight:UIFontWeightRegular];value.textColor=UIColor.secondaryLabelColor;value.text=item.value;value.numberOfLines=1;value.textAlignment=NSTextAlignmentRight;
        [value setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
        [row addSubview:value];
        [rules addObjectsFromArray:@[right?[value.trailingAnchor constraintEqualToAnchor:right.leadingAnchor constant:-8]:[value.trailingAnchor constraintEqualToAnchor:row.trailingAnchor constant:-12],[value.centerYAnchor constraintEqualToAnchor:row.centerYAnchor]]];
        right=value;
    }
    [rules addObject:right?[label.trailingAnchor constraintLessThanOrEqualToAnchor:right.leadingAnchor constant:-8]:[label.trailingAnchor constraintLessThanOrEqualToAnchor:row.trailingAnchor constant:-12]];
    [NSLayoutConstraint activateConstraints:rules];
    row.enabled=item.enabled;if(!item.enabled)row.alpha=0.4;
    item.rowView=row;
    return row;
}
- (void)setMenuItem:(WDGMenuItem *)item enabled:(BOOL)enabled {
    item.enabled=enabled;
    UIControl *row=item.rowView;if(!row)return;
    row.enabled=enabled;[UIView animateWithDuration:0.15 animations:^{row.alpha=enabled?1:0.4;}];
}
- (void)tapSwitchRow:(WDGRowControl *)sender {
    for(UIView *view in sender.subviews) if([view isKindOfClass:WDGSwitch.class]){WDGSwitch *toggle=(WDGSwitch *)view;if(!toggle.enabled)return;[toggle setOn:!toggle.isOn animated:YES];[toggle fireToggle];return;}
}
- (UIView *)menuHairline {
    UIView *line=[UIView new];line.translatesAutoresizingMaskIntoConstraints=NO;line.userInteractionEnabled=NO;
    line.backgroundColor=UIColor.separatorColor;
    [line.heightAnchor constraintEqualToConstant:kWDGHairlineHeight].active=YES;return line;
}
- (void)menuRowTapped:(WDGRowControl *)sender {
    if(self.overlayBusy||!self.overlay||!sender.enabled)return;
    NSInteger index=sender.tag;WDGMenuItem *item=nil;
    if(index>=0){
        if((NSUInteger)index>=self.menuItems.count)return;
        item=self.menuItems[(NSUInteger)index];
        if(!item.enabled)return;
    }
    WDGSheetBlock action=[item.action copy];
    [self dismissOverlayWithAction:action];
}
- (void)menuDismissTapped {
    if(self.overlayBusy||!self.overlay)return;
    [self dismissOverlayWithAction:nil];
}
- (void)installMenuTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<WDGMenuItem *> *)items dismissTitle:(NSString *)dismissTitle inCard:(UIView *)card {
    UIScrollView *scroll=[UIScrollView new];scroll.translatesAutoresizingMaskIntoConstraints=NO;
    scroll.showsVerticalScrollIndicator=NO;scroll.showsHorizontalScrollIndicator=NO;scroll.alwaysBounceVertical=NO;scroll.alwaysBounceHorizontal=NO;
    scroll.contentInsetAdjustmentBehavior=UIScrollViewContentInsetAdjustmentNever;[card addSubview:scroll];
    // Dismiss is a neutral filled button pinned under the list: 取消 for
    // pickers, 完成 for settings whose switches apply immediately.
    UIButton *dismiss=WDGFilledButton(dismissTitle.length?dismissTitle:@"取消",UIColor.tertiarySystemFillColor);
    [dismiss setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
    dismiss.accessibilityIdentifier=@"WDG.MenuCancel";[dismiss addTarget:self action:@selector(menuDismissTapped) forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:dismiss];
    NSLayoutConstraint *fitsContent=[scroll.heightAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.heightAnchor];fitsContent.priority=UILayoutPriorityDefaultHigh;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:kWDGPadding],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-kWDGPadding],
        [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:kWDGPadding+8],
        [scroll.bottomAnchor constraintEqualToAnchor:dismiss.topAnchor constant:-kWDGPadding],
        [dismiss.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:kWDGPadding],
        [dismiss.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-kWDGPadding],
        [dismiss.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-kWDGPadding],
        fitsContent]];
    UIStackView *stack=[UIStackView new];stack.axis=UILayoutConstraintAxisVertical;stack.spacing=0;stack.translatesAutoresizingMaskIntoConstraints=NO;[scroll addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [stack.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor]]];
    UILabel *titleLabel=[UILabel new];titleLabel.translatesAutoresizingMaskIntoConstraints=NO;titleLabel.font=[UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];titleLabel.textColor=UIColor.labelColor;titleLabel.numberOfLines=0;titleLabel.text=title;titleLabel.textAlignment=NSTextAlignmentCenter;titleLabel.accessibilityTraits=UIAccessibilityTraitHeader;
    [stack addArrangedSubview:titleLabel];[stack setCustomSpacing:subtitle.length?4:16 afterView:titleLabel];
    if(subtitle.length){
        UILabel *subtitleLabel=[UILabel new];subtitleLabel.translatesAutoresizingMaskIntoConstraints=NO;subtitleLabel.font=[UIFont systemFontOfSize:13 weight:UIFontWeightRegular];
        subtitleLabel.textColor=UIColor.secondaryLabelColor;subtitleLabel.numberOfLines=0;subtitleLabel.text=subtitle;subtitleLabel.textAlignment=NSTextAlignmentCenter;
        [stack addArrangedSubview:subtitleLabel];[stack setCustomSpacing:16 afterView:subtitleLabel];
    }
    // Items are grouped into inset boxes; an item with `section` starts a new
    // box (with a caption when the section has a name), `footer` explains it.
    __block UIStackView *groupStack=nil;
    __block UIView *lastView=nil;
    void (^closeGroup)(NSString *)=^(NSString *footer){
        if(!groupStack)return;
        UIView *group=WDGGroupBox();[group addSubview:groupStack];
        [NSLayoutConstraint activateConstraints:@[[groupStack.leadingAnchor constraintEqualToAnchor:group.leadingAnchor],[groupStack.trailingAnchor constraintEqualToAnchor:group.trailingAnchor],[groupStack.topAnchor constraintEqualToAnchor:group.topAnchor],[groupStack.bottomAnchor constraintEqualToAnchor:group.bottomAnchor]]];
        [stack addArrangedSubview:group];lastView=group;
        if(footer.length){[stack setCustomSpacing:6 afterView:group];UIView *caption=WDGGroupCaption(footer,NO);[stack addArrangedSubview:caption];lastView=caption;}
        [stack setCustomSpacing:16 afterView:lastView];
        groupStack=nil;
    };
    __block NSString *pendingFooter=nil;
    [items enumerateObjectsUsingBlock:^(WDGMenuItem *item,NSUInteger index,__unused BOOL *stop){
        if(!groupStack||item.section){
            closeGroup(pendingFooter);pendingFooter=nil;
            if(item.section.length){UIView *caption=WDGGroupCaption(item.section,NO);[stack addArrangedSubview:caption];[stack setCustomSpacing:6 afterView:caption];}
            groupStack=[UIStackView new];groupStack.axis=UILayoutConstraintAxisVertical;groupStack.spacing=0;groupStack.translatesAutoresizingMaskIntoConstraints=NO;
        }
        BOOL separator=groupStack.arrangedSubviews.count>0;
        [groupStack addArrangedSubview:[self menuRowForItem:item index:index separator:separator]];
        if(item.footer.length)pendingFooter=item.footer;
    }];
    closeGroup(pendingFooter);
}
- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<WDGMenuItem *> *)items {
    [self presentMenuWithTitle:title subtitle:subtitle items:items dismissTitle:@"取消"];
}
- (void)presentMenuWithTitle:(NSString *)title subtitle:(NSString *)subtitle items:(NSArray<WDGMenuItem *> *)items dismissTitle:(NSString *)dismissTitle {
    WDGOverlayView *overlay=[self beginOverlayWithIdentifier:@"WDG.Menu"];
    if(!overlay)return;
    self.menuItems=[items copy];
    [self installMenuTitle:title subtitle:subtitle items:items dismissTitle:dismissTitle inCard:overlay.card];
    [self.window.rootViewController.view layoutIfNeeded];
    __weak WDGPanel *weakSelf=self;
    [overlay presentWithCompletion:^{WDGPanel *panel=weakSelf;if(panel&&panel.overlay==overlay&&!panel.overlayBusy)panel.card.hidden=YES;}];
}
- (void)presentSheet:(WDGSheetController *)sheet {
    if(!sheet)return;
    WDGOverlayView *overlay=[self beginOverlayWithIdentifier:@"WDG.Sheet"];
    if(!overlay)return;
    self.activeSheet=sheet;
    __weak WDGPanel *weakSelf=self;
    sheet.requestClose=^(WDGSheetBlock action){WDGPanel *panel=weakSelf;if(panel)[panel dismissOverlayWithAction:action];};
    UIView *content=sheet.contentView;[overlay.card addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.leadingAnchor constraintEqualToAnchor:overlay.card.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:overlay.card.trailingAnchor],
        [content.topAnchor constraintEqualToAnchor:overlay.card.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:overlay.card.bottomAnchor]]];
    [self.window.rootViewController.view layoutIfNeeded];
    [overlay presentWithCompletion:^{WDGPanel *panel=weakSelf;if(panel&&panel.overlay==overlay&&!panel.overlayBusy)panel.card.hidden=YES;}];
}
- (void)dismissOverlayWithAction:(WDGSheetBlock)action {
    if(!self.overlay||self.overlayBusy)return;
    WDGOverlayView *overlay=self.overlay;
    self.overlayBusy=YES;
    if(self.activeSheet)self.activeSheet.dismissed=YES;
    // Bring the panel card and scrim back in sync with the overlay fade-out
    // instead of popping them in at the end: if the card was hidden, fade it
    // (and the scrim) from 0 while the overlay fades to 0.
    BOOL cardWasHidden=self.card.hidden;
    self.card.hidden=NO;self.scrim.hidden=NO;
    if(cardWasHidden){self.card.alpha=0;self.scrim.alpha=0;[UIView animateWithDuration:kWDGOverlayDuration delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{self.card.alpha=1;self.scrim.alpha=1;} completion:nil];}
    [overlay dismissWithCompletion:^{
        BOOL tornDown=overlay.tornDown;
        if(self.overlay==overlay)self.overlay=nil;
        self.overlayBusy=NO;self.activeSheet=nil;self.menuItems=nil;
        self.card.hidden=NO;self.card.alpha=1;self.scrim.alpha=1;
        if(!tornDown&&action)action();
    }];
}
- (void)removeOverlayImmediately {
    WDGOverlayView *overlay=self.overlay;
    self.overlay=nil;self.overlayBusy=NO;self.activeSheet=nil;self.menuItems=nil;
    self.card.hidden=NO;self.card.alpha=1;self.scrim.hidden=NO;self.scrim.alpha=1;
    [self.datePicker removeFromSuperview];
    [overlay removeImmediately];
}
- (void)chooseCartTarget {
    NSArray *rows=[[NSArray alloc] initWithArray:WDGCartCandidates() copyItems:YES];
    if(!rows.count){[self alert:@"购物车还没加载" message:@"先打开微店购物车刷新一次，再回来选择。未开售的商品也可以选。"];return;}
    BOOL explicit=[WDGCartDiagnostics()[@"selectionSource"] isEqual:@"assistant_explicit"];
    NSMutableArray<WDGMenuItem *> *items=[NSMutableArray array];
    WDGMenuItem *follow=[WDGMenuItem itemWithTitle:@"跟随购物车勾选" checked:!explicit destructive:NO action:^{if(![rows isEqual:WDGCartCandidates()]){[self alert:@"购物车已变化" message:@"请重新选择商品。"];return;}WDGCartChooseLine(nil);[self refresh];}];
    follow.symbol=@"cart";follow.footer=@"默认选项：抢购物车里已勾选的商品。";follow.identifier=@"WDG.MenuRow.0";[items addObject:follow];
    BOOL first=YES;
    for(NSDictionary *row in rows){NSString *key=[row[@"lineKey"] copy];NSDictionary *raw=[WDGCartRawLine(key) copy];NSString *title=[NSString stringWithFormat:@"%@ · %@ × %@",row[@"title"]?:@"商品",row[@"skuTitle"]?:@"默认规格",row[@"quantity"]?:@"?"];WDGMenuItem *item=[WDGMenuItem itemWithTitle:title checked:NO destructive:NO action:^{if(!raw||![raw isEqual:WDGCartRawLine(key)]||!WDGCartChooseLine(key)){[self alert:@"商品已变化" message:@"规格或数量有更新，请重新选择。"];return;}[self refresh];}];if(first){item.section=@"手动指定一件";first=NO;}[items addObject:item];}
    [self presentMenuWithTitle:@"选择商品" subtitle:@"只决定抢哪件，不会改动购物车" items:items];
}
- (NSDate *)selectedMinute {
    NSCalendar *c=[(self.datePicker.calendar?:NSCalendar.currentCalendar) copy];c.timeZone=self.datePicker.timeZone?:NSTimeZone.localTimeZone;
    NSDateComponents *p=[c components:(NSCalendarUnitYear|NSCalendarUnitMonth|NSCalendarUnitDay|NSCalendarUnitHour|NSCalendarUnitMinute) fromDate:self.datePicker.date];p.second=0;p.nanosecond=0;return [c dateFromComponents:p];
}
- (NSDecimalNumber *)maximumValue {
    NSString *text=[self.maximumAmount.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    NSRegularExpression *p=[NSRegularExpression regularExpressionWithPattern:@"\\A[0-9]+(?:\\.[0-9]{1,2})?\\z" options:0 error:NULL];
    if(!text.length||[p numberOfMatchesInString:text options:0 range:NSMakeRange(0,text.length)]!=1){[self alert:@"请填写最高实付" message:@"含运费，最多两位小数。确认页金额超过它就不下单。"];return nil;}
    NSDecimalNumber *value=[NSDecimalNumber decimalNumberWithString:text locale:@{NSLocaleDecimalSeparator:@"."}];
    if([value isEqual:NSDecimalNumber.notANumber]||[value compare:NSDecimalNumber.zero]!=NSOrderedDescending){[self alert:@"最高实付需大于 0" message:nil];return nil;}return value;
}
- (NSString *)formattedAmount:(NSDecimalNumber *)amount {
    NSNumberFormatter *formatter=[NSNumberFormatter new];formatter.locale=[[NSLocale alloc] initWithLocaleIdentifier:@"zh_CN"];formatter.numberStyle=NSNumberFormatterDecimalStyle;formatter.usesGroupingSeparator=NO;formatter.minimumFractionDigits=2;formatter.maximumFractionDigits=2;return [formatter stringFromNumber:amount]?:amount.stringValue;
}
// offsetMs = 微店服务器时间 - 手机时间 (positive: the phone is behind).
static NSString *WDGCalibratedText(double offsetMs, double errorMs) {
    NSString *text=[NSString stringWithFormat:@"已校准 · 偏差 %+.2f 秒",offsetMs/1000.0];
    if(isfinite(errorMs)&&errorMs>=0)text=[text stringByAppendingFormat:@" · 误差 ±%.2f 秒",MAX(0.01,ceil(errorMs/10.0)/100.0)];
    return text;
}
// Summary of a frozen clock sample (confirm sheets).
- (NSString *)clockSummary:(NSDictionary *)clock {
    if([clock[@"valid"] boolValue]&&[clock[@"offsetMs"] isKindOfClass:NSNumber.class]){
        if([clock[@"status"] isEqual:@"measured"])return WDGCalibratedText([clock[@"offsetMs"] doubleValue],[clock[@"errorMs"] doubleValue]);
        if([clock[@"status"] isEqual:@"native_recent"])return WDGCalibratedText([clock[@"offsetMs"] doubleValue],NAN);
    }
    NSString *cal=[clock[@"calibrationState"] isKindOfClass:NSString.class]?clock[@"calibrationState"]:WDGServerClockCalibration()[@"state"];
    return [cal isEqual:@"failed"]?@"校准失败 · 按手机时间开抢":@"未校准 · 按手机时间开抢";
}
// Live summary for the 时间校准 row.
- (NSString *)clockRowSummary:(NSDictionary *)state {
    NSDictionary *cal=[state[@"calibration"] isKindOfClass:NSDictionary.class]?state[@"calibration"]:@{};
    NSString *phase=cal[@"state"];
    if([phase isEqual:@"running"])return @"正在校准…";
    if([phase isEqual:@"ok"]&&[cal[@"fresh"] boolValue]&&[cal[@"offsetMs"] isKindOfClass:NSNumber.class])
        return WDGCalibratedText([cal[@"offsetMs"] doubleValue],[cal[@"errorMs"] doubleValue]);
    NSDictionary *clock=state[@"clock"];
    if([clock[@"valid"] boolValue]&&[clock[@"status"] isEqual:@"native_recent"])return WDGCalibratedText([clock[@"offsetMs"] doubleValue],NAN);
    return [phase isEqual:@"failed"]?@"校准失败 · 按手机时间开抢":@"未校准 · 按手机时间开抢";
}
- (void)recalibrateClock {
    if([WDGCore.shared.status[@"calibration"][@"state"] isEqual:@"running"])return;
    [WDGCore.shared calibrateServerClockMaxAge:0 completion:nil];[self refresh];
}
// Run before a confirm sheet: reuse a calibration under 10 minutes old,
// otherwise measure first (<=12 s, the row shows a spinner meanwhile).
- (void)afterClockCalibration:(void (^)(void))then {
    if(self.waitingForClock)return;
    self.waitingForClock=YES;[self refresh];
    __weak WDGPanel *weakSelf=self;
    [WDGCore.shared calibrateServerClockMaxAge:600 completion:^{
        WDGPanel *panel=weakSelf;if(!panel)return;
        panel.waitingForClock=NO;[panel refresh];
        if(panel.card&&!panel.card.hidden)then();
    }];
}
- (NSDate *)localDeadlineForDate:(NSDate *)date clockSnapshot:(NSDictionary **)snapshot {
    [WDGCore.shared refreshServerClock];
    NSDictionary *clock=[WDGCore.shared.status[@"clock"] copy];NSString *reason=nil;
    NSDate *local=WDGLocalDeadlineFromClock(date,clock,&reason);
    if(!local){
        local=date;NSMutableDictionary *fallback=[clock mutableCopy];
        fallback[@"valid"]=@NO;fallback[@"offsetMs"]=NSNull.null;
        fallback[@"reason"]=[clock[@"valid"] boolValue]?(reason?:@"读取样本已失效"):(clock[@"reason"]?:reason?:@"尚无有效校准样本");clock=[fallback copy];
    }
    if(snapshot)*snapshot=clock;
    NSTimeInterval now=NSDate.date.timeIntervalSince1970,announcedDelta=date.timeIntervalSince1970-now,localDelta=local.timeIntervalSince1970-now;
    if(!date||!isfinite(announcedDelta)||announcedDelta<2||announcedDelta>43200||!isfinite(localDelta)||localDelta<2||localDelta>43200){
        [self alert:@"开抢时间不可用" message:@"请选择 2 秒后到 12 小时内的时间（按校准后的时间计算）。"];return nil;
    }
    return local;
}
- (void)schedule {
    if(![self maximumValue])return;[self endEditing];
    [self afterClockCalibration:^{[self scheduleCalibrated];}];
}
- (void)scheduleCalibrated {
    NSDecimalNumber *maximum=[self maximumValue];if(!maximum)return;[self endEditing];
    NSArray *items=[[NSArray alloc] initWithArray:WDGCartSelectedLines() copyItems:YES];NSString *key=[WDGCartSnapshotKey() copy];NSArray *keys=[[items valueForKey:@"lineKey"] sortedArrayUsingSelector:@selector(compare:)];
    if(!items.count||!key.length){[self alert:@"还没选商品" message:@"在微店购物车勾选商品，或点面板上的商品行手动指定。"];return;}
    NSDate *date=[self selectedMinute];NSDictionary *clock=nil;
    if(![self localDeadlineForDate:date clockSnapshot:&clock])return;
    NSUInteger lanes=self.concurrentLanes;
    NSDecimalNumber *total=[maximum decimalNumberByMultiplyingBy:[NSDecimalNumber decimalNumberWithMantissa:lanes exponent:0 isNegative:NO]];
    NSDictionary *first=items.firstObject;
    NSMutableDictionary *productRow=[WDGSheetRow(@"商品",[NSString stringWithFormat:@"%@ · %@ × %@%@",first[@"title"]?:@"商品",first[@"skuTitle"]?:@"默认规格",first[@"quantity"]?:@"?",items.count>1?[NSString stringWithFormat:@" · 共 %lu 件",(unsigned long)items.count]:@""],NO) mutableCopy];
    productRow[@"middle"]=@YES;
    NSDictionary *core=WDGCore.shared.status;
    BOOL retryOn=[core[@"retryEnabled"] boolValue];
    NSUInteger window=[core[@"retryWindow"] unsignedIntegerValue]?:60,maxCalls=[core[@"retryMaxCalls"] unsignedIntegerValue]?:200;
    NSMutableArray<NSString *> *notes=[NSMutableArray array];
    [notes addObject:[NSString stringWithFormat:@"• 到点直接下单，实付超过 ¥%@ 就不下单；不会自动付款。",[self formattedAmount:maximum]]];
    if(retryOn)[notes addObject:[NSString stringWithFormat:@"• 失败后约每 0.3 秒重试，最长 %lu 秒、最多 %lu 次请求，遇到售罄等明确失败即停止。",(unsigned long)window,(unsigned long)maxCalls]];
    else [notes addObject:@"• 自动重试已关闭，只提交一次。"];
    if(lanes>1)[notes addObject:[NSString stringWithFormat:@"• 每次同时发出 %lu 路请求，最多可能下 %lu 单，合计最高 ¥%@。",(unsigned long)lanes,(unsigned long)lanes,[self formattedAmount:total]]];
    if(retryOn||lanes>1)[notes addObject:@"• 结果未知的请求可能多出未付款订单，请到微店订单列表核对。"];
    NSString *sheetTitle=lanes>1?[NSString stringWithFormat:@"确认 %lu 路抢购",(unsigned long)lanes]:@"确认抢购";
    NSString *primaryTitle=lanes>1?[NSString stringWithFormat:@"确认 %lu 路 · 可能多单",(unsigned long)lanes]:@"确认抢购";
    NSString *retryValue=retryOn?[NSString stringWithFormat:@"开 · 最长 %lu 秒",(unsigned long)window]:@"关 · 只提交一次";
    NSMutableArray<NSDictionary *> *rows=[NSMutableArray arrayWithObjects:productRow,WDGSheetRow(@"开抢时间",self.timeValue.text?:@"",YES),WDGSheetRow(@"最高实付",[NSString stringWithFormat:@"¥%@",[self formattedAmount:maximum]],YES),WDGSheetRow(@"自动重试",retryValue,NO),nil];
    [rows addObject:WDGSheetRow(@"并发",lanes>1?[NSString stringWithFormat:@"%lu 路 · 最多 %lu 单",(unsigned long)lanes,(unsigned long)lanes]:@"单路",NO)];
    [rows addObject:WDGSheetRow(@"时间校准",[self clockSummary:clock],NO)];
    WDGSheetController *sheet=[WDGSheetController sheetWithTitle:sheetTitle
        rows:rows
        footnote:[notes componentsJoinedByString:@"\n"] warning:lanes>1
        primaryTitle:primaryTitle
        primaryAction:^{NSArray *nowKeys=[[WDGCartSelectedLines() valueForKey:@"lineKey"] sortedArrayUsingSelector:@selector(compare:)];if(![key isEqual:WDGCartSnapshotKey()]||![keys isEqual:nowKeys]){[self alert:@"商品已变化" message:@"购物车勾选有更新，请重新核对后再设置。"];return;}NSError *error=nil;if(![WDGCore.shared armCartAt:date maximumTotal:maximum concurrentLanes:lanes clockSnapshot:clock error:&error])[self alert:@"设置失败" message:error.localizedDescription];}
        secondaryTitle:@"取消"];
    sheet.symbolName=lanes>1?@"exclamationmark.triangle.fill":@"bag.fill";
    [self presentSheet:sheet];
}
// 详情页直提：复用同一套时间选择与确认 sheet，但确认后只 arm detailOnce；
// 到点由 WDGCore 先点页面自己的「立即购买」，再提交新出现的确认页。
- (void)scheduleDetailOnce {
    [self endEditing];
    NSString *detailReason=nil;
    if(!WDGVisibleDetailController(&detailReason)){[self alert:@"请先打开商品详情页" message:detailReason];return;}
    [self afterClockCalibration:^{[self scheduleDetailOnceCalibrated];}];
}
- (void)scheduleDetailOnceCalibrated {
    [self endEditing];
    NSString *detailReason=nil;
    if(!WDGVisibleDetailController(&detailReason)){[self alert:@"请先打开商品详情页" message:detailReason];return;}
    NSDate *date=[self selectedMinute];NSDictionary *clock=nil;
    if(![self localDeadlineForDate:date clockSnapshot:&clock])return;
    NSTimeInterval delta=date.timeIntervalSince1970-NSDate.date.timeIntervalSince1970;
    if(!isfinite(delta)||delta<2||delta>590){[self alert:@"开抢时间不可用" message:@"详情页直提只支持 10 分钟内开抢。"];return;}
    WDGSheetController *sheet=[WDGSheetController sheetWithTitle:@"确认详情页直提"
        rows:@[WDGSheetRow(@"商品",@"当前详情页的商品",NO),WDGSheetRow(@"开抢时间",self.timeValue.text?:@"",YES),WDGSheetRow(@"时间校准",[self clockSummary:clock],NO)]
        footnote:@"• 到点自动点「立即购买」并提交订单，不会自动付款。\n• 比购物车模式多一步跳转，成功率略低。\n• 需要选规格时会停下等你选，选完自动提交。"
        warning:YES
        primaryTitle:@"确认直提"
        primaryAction:^{NSString *reason=nil;if(!WDGVisibleDetailController(&reason)){[self alert:@"详情页已关闭" message:reason?:@"请回到商品详情页再试。"];return;}NSError *error=nil;if(![WDGCore.shared armAt:date action:@"detailOnce" payType:nil error:&error])[self alert:@"设置失败" message:error.localizedDescription];}
        secondaryTitle:@"取消"];
    sheet.symbolName=@"bolt.fill";
    [self presentSheet:sheet];
}
// 取消抢购需要二次确认：已发出的请求无法撤回，说清楚后果。
- (void)confirmCancel {
    NSDictionary *task=WDGCore.shared.status[@"task"];
    BOOL sent=[task[@"state"] isEqual:@"sending"]||[task[@"attempt"] unsignedIntegerValue]>0;
    WDGSheetController *sheet=[WDGSheetController sheetWithTitle:@"取消抢购？"
        rows:@[]
        footnote:sent?@"已发出的下单请求无法撤回，取消后不再重试。请到微店订单列表核对是否已下单。":@"取消后到点不会提交订单。"
        warning:NO
        primaryTitle:@"取消抢购"
        primaryAction:^{[self cancel];}
        secondaryTitle:@"继续抢购"];
    sheet.primaryDestructive=YES;sheet.symbolName=@"xmark.octagon.fill";
    [self presentSheet:sheet];
}
- (void)cancel {[WDGCore.shared cancelTask:@"已手动取消"];}
- (void)export {
    NSError *error=nil;NSString *file=[WDGCore.shared exportReport:&error];if(!file){[self alert:@"导出失败" message:error.localizedDescription?:@"请稍后再试。"];return;}
    UIActivityViewController *a=[[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:file]] applicationActivities:nil];a.popoverPresentationController.sourceView=self.card;a.popoverPresentationController.sourceRect=self.card.bounds;[self.window.rootViewController presentViewController:a animated:YES completion:nil];
}
- (void)chooseConcurrentLanes {
    NSMutableArray<WDGMenuItem *> *items=[NSMutableArray array];
    NSArray<NSString *> *titles=@[@"单路（推荐）",@"2 路",@"4 路"];
    NSArray<NSString *> *values=@[@"",@"最多 2 单",@"最多 4 单"];
    NSArray<NSNumber *> *lanesValues=@[@1,@2,@4];
    for(NSUInteger index=0;index<titles.count;index++){
        NSUInteger lanes=lanesValues[index].unsignedIntegerValue;
        WDGMenuItem *item=[WDGMenuItem itemWithTitle:titles[index] checked:self.concurrentLanes==lanes destructive:NO action:^{self.concurrentLanes=lanes;[self refresh];[self showSettings];}];
        item.value=values[index];[items addObject:item];
    }
    [self presentMenuWithTitle:@"并发路数" subtitle:@"多路同时提交更快，但每一路都可能成功，会重复下单。确认时会列出最多单数和合计金额。" items:items];
}
- (void)chooseRetryWindow {
    NSMutableArray<WDGMenuItem *> *items=[NSMutableArray array];
    NSUInteger current=[WDGCore.shared.status[@"retryWindow"] unsignedIntegerValue]?:60;
    for(NSNumber *value in @[@10,@30,@60,@120]){
        NSUInteger seconds=value.unsignedIntegerValue;
        NSString *title=seconds==60?@"60 秒（默认）":[NSString stringWithFormat:@"%lu 秒",(unsigned long)seconds];
        [items addObject:[WDGMenuItem itemWithTitle:title checked:current==seconds destructive:NO action:^{[WDGCore.shared setRetryEnabled:YES window:(NSTimeInterval)seconds];[self refresh];[self showSettings];}]];
    }
    [self presentMenuWithTitle:@"重试时长" subtitle:@"到点后在这段时间内持续重试，直到成功、售罄或时间用完。" items:items];
}
// 抢购设置：常用参数集中在一张分组列表里，开关即时生效，点「完成」返回。
- (void)showSettings {
    [self endEditing];
    NSMutableArray<WDGMenuItem *> *items=[NSMutableArray array];
    BOOL retryOn=[WDGCore.shared.status[@"retryEnabled"] boolValue];
    NSUInteger window=[WDGCore.shared.status[@"retryWindow"] unsignedIntegerValue]?:60;
    WDGMenuItem *duration=[WDGMenuItem itemWithTitle:@"重试时长" checked:NO destructive:NO action:^{[self chooseRetryWindow];}];
    duration.value=[NSString stringWithFormat:@"%lu 秒",(unsigned long)window];duration.symbol=@"timer";duration.showsChevron=YES;duration.enabled=retryOn;duration.identifier=@"WDG.RetryWindow";
    duration.footer=@"失败后持续重试，直到成功、售罄或时间用完。结果未知的请求可能多出未付款订单。";
    __weak WDGMenuItem *weakDuration=duration;
    WDGMenuItem *retry=[WDGMenuItem switchItemWithTitle:@"失败自动重试" on:retryOn handler:^(BOOL on){[WDGCore.shared setRetryEnabled:on window:window];WDGMenuItem *row=weakDuration;if(row)[self setMenuItem:row enabled:on];[self refresh];}];
    retry.symbol=@"arrow.clockwise";retry.section=@"重试";retry.identifier=@"WDG.RetryToggle";
    [items addObject:retry];[items addObject:duration];
    WDGMenuItem *lanes=[WDGMenuItem itemWithTitle:@"并发路数" checked:NO destructive:NO action:^{[self chooseConcurrentLanes];}];
    lanes.value=self.concurrentLanes>1?[NSString stringWithFormat:@"%lu 路",(unsigned long)self.concurrentLanes]:@"单路";
    lanes.symbol=@"square.stack.3d.up";lanes.showsChevron=YES;lanes.enabled=![self taskLocked];lanes.section=@"并发";lanes.identifier=@"WDG.Lanes";
    lanes.footer=[self taskLocked]?@"抢购进行中，结束后才能修改。":@"多路可能重复下单，一般用单路即可。";
    [items addObject:lanes];
    [self presentMenuWithTitle:@"抢购设置" subtitle:nil items:items dismissTitle:@"完成"];
}
// ···：不常用的功能。
- (void)showMore {
    [self endEditing];
    NSMutableArray<WDGMenuItem *> *items=[NSMutableArray array];
    NSString *detailReason=nil;
    BOOL detailReady=WDGVisibleDetailController(&detailReason)!=nil;
    WDGMenuItem *detail=[WDGMenuItem itemWithTitle:@"详情页直提" checked:NO destructive:NO action:^{[self scheduleDetailOnce];}];
    detail.symbol=@"bolt";detail.showsChevron=YES;detail.enabled=detailReady&&![self taskLocked];detail.identifier=@"WDG.DetailOnce";
    detail.footer=[self taskLocked]?@"抢购进行中，结束后才能使用。":(detailReady?@"在当前商品详情页，到点自动点「立即购买」并提交。":(detailReason?:@"请先打开商品详情页。"));
    [items addObject:detail];
    BOOL adsOn=[WDGCore.shared.status[@"ads"][@"enabled"] boolValue];
    WDGMenuItem *ads=[WDGMenuItem switchItemWithTitle:@"屏蔽广告" on:adsOn handler:^(BOOL on){[WDGCore.shared setAdsEnabled:on];}];
    ads.symbol=@"eye.slash";ads.section=@"";ads.identifier=@"WDG.Ads";[items addObject:ads];
    WDGMenuItem *exportItem=[WDGMenuItem itemWithTitle:@"导出诊断" checked:NO destructive:NO action:^{[self export];}];
    exportItem.symbol=@"square.and.arrow.up";exportItem.showsChevron=YES;exportItem.identifier=@"WDG.ExportDiagnostics";[items addObject:exportItem];
    [self presentMenuWithTitle:@"更多" subtitle:nil items:items dismissTitle:@"完成"];
}
@end
void WDGShowOverlay(void) {
    if(!NSThread.isMainThread){dispatch_async(dispatch_get_main_queue(),^{WDGShowOverlay();});return;}
    [[WDGPanel shared] ensureWindow];
}
