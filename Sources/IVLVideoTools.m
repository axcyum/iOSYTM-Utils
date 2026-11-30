// Video tools: YouTube video search -> subtitles as lyrics, and native YouTube Music MV viewer
// (borrows YouTube Music's own YTPlayerViewController.view — zero WebKit, uses existing Google login).

#import "IVLVideoTools.h"
#import "IVLLyricsService.h"
#import "IVLLyricsService+Private.h"
#import "IVLPlaybackManager.h"
#import "IVLRemoteControl.h"
#import "IVLSettings.h"
#import "IVLLocalization.h"
#import "YTMHeaders.h"

#pragma mark - Helpers

static NSDictionary *IVLVTDict(id v) { return [v isKindOfClass:[NSDictionary class]] ? v : nil; }
static NSArray *IVLVTArray(id v) { return [v isKindOfClass:[NSArray class]] ? v : nil; }
static NSString *IVLVTStr(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }

/// Depth-first search (arrays in order) for the first value stored under `key`.
static id IVLVTFind(id node, NSString *key, NSUInteger depth) {
    if (!node || depth > 40) return nil;
    if ([node isKindOfClass:[NSDictionary class]]) {
        id hit = node[key];
        if (hit) return hit;
        for (id k in node) {
            id r = IVLVTFind(node[k], key, depth + 1);
            if (r) return r;
        }
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) {
            id r = IVLVTFind(v, key, depth + 1);
            if (r) return r;
        }
    }
    return nil;
}

/// Every dictionary stored under one of `keys`, in document order (does not descend into hits).
static void IVLVTCollect(id node, NSArray<NSString *> *keys, NSMutableArray *out, NSUInteger depth) {
    if (!node || depth > 48 || out.count >= 80) return;
    if ([node isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in keys) {
            NSDictionary *hit = IVLVTDict(node[k]);
            if (hit) { [out addObject:hit]; return; }
        }
        for (id k in node) IVLVTCollect(node[k], keys, out, depth + 1);
    } else if ([node isKindOfClass:[NSArray class]]) {
        for (id v in node) IVLVTCollect(v, keys, out, depth + 1);
    }
}

/// simpleText / runs / content of an InnerTube text object.
static NSString *IVLVTText(id node) {
    NSDictionary *d = IVLVTDict(node);
    if (!d) return IVLVTStr(node).length ? node : nil;
    NSString *s = IVLVTStr(d[@"simpleText"]) ?: IVLVTStr(d[@"content"]);
    if (s.length) return s;
    NSMutableString *m = [NSMutableString string];
    for (id r in IVLVTArray(d[@"runs"]) ?: @[]) [m appendString:IVLVTStr(IVLVTDict(r)[@"text"]) ?: @""];
    return m.length ? m : nil;
}

/// "4:12" / "1:02:03" -> seconds (0 when not a clock).
static double IVLVTClockSeconds(NSString *s) {
    if (!s.length) return 0;
    double total = 0;
    for (NSString *part in [s componentsSeparatedByString:@":"]) {
        NSString *p = [part stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!p.length || [p rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet.invertedSet].location != NSNotFound) return 0;
        total = total * 60 + p.doubleValue;
    }
    return total;
}

static NSString *IVLVTClockString(double seconds) {
    long v = (long)MAX(0, llround(seconds));
    if (v >= 3600) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", v / 3600, (v / 60) % 60, v % 60];
    return [NSString stringWithFormat:@"%ld:%02ld", v / 60, v % 60];
}

static BOOL IVLVTValidID(NSString *vid) {
    if (![vid isKindOfClass:[NSString class]] || vid.length != 11) return NO;
    static NSCharacterSet *bad;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bad = [[NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_-"] invertedSet];
    });
    return [vid rangeOfCharacterFromSet:bad].location == NSNotFound;
}

static NSString *IVLVTLanguage(void) {
    NSString *pref = [NSLocale preferredLanguages].firstObject ?: @"en";
    return [[pref componentsSeparatedByString:@"-"] firstObject] ?: @"en";
}

static NSString *IVLVTRegion(void) {
    NSString *r = [[NSLocale currentLocale] objectForKey:NSLocaleCountryCode];
    return r.length == 2 ? r : @"US";
}

static NSString *const kIVLVTDesktopUA = @"Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Safari/605.1.15";

static NSMutableURLRequest *IVLVTInnerTubeRequest(NSString *url, NSString *origin, NSDictionary *body) {
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:url]];
    req.HTTPMethod = @"POST";
    req.timeoutInterval = 12;
    req.HTTPBody = [NSJSONSerialization dataWithJSONObject:body options:0 error:nil];
    [req setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    [req setValue:origin forHTTPHeaderField:@"Origin"];
    [req setValue:kIVLVTDesktopUA forHTTPHeaderField:@"User-Agent"];
    return req;
}

#pragma mark - YouTube video search

/// {id, title, channel, length, duration(seconds), cc, thumb} from a (compact) videoRenderer.
static NSDictionary *IVLVTResult(NSDictionary *r, BOOL ccFilter) {
    NSString *vid = IVLVTStr(r[@"videoId"]);
    if (!IVLVTValidID(vid)) return nil;
    NSString *len = IVLVTText(r[@"lengthText"]) ?: @"";
    if (!len.length) return nil;   // live streams / upcoming premieres
    NSString *title = IVLVTText(r[@"title"]) ?: IVLVTText(r[@"headline"]) ?: @"";
    NSString *channel = IVLVTText(r[@"ownerText"]) ?: IVLVTText(r[@"longBylineText"]) ?: IVLVTText(r[@"shortBylineText"]) ?: @"";
    BOOL cc = ccFilter;
    for (id b in IVLVTArray(r[@"badges"]) ?: @[]) {
        NSString *label = IVLVTStr(IVLVTDict(IVLVTDict(b)[@"metadataBadgeRenderer"])[@"label"]).uppercaseString ?: @"";
        if ([label isEqualToString:@"CC"] || [label containsString:@"字幕"] || [label containsString:@"자막"] || [label containsString:@"SUBTITLE"]) cc = YES;
    }
    return @{ @"id": vid, @"title": title, @"channel": channel, @"length": len,
              @"duration": @(IVLVTClockSeconds(len)), @"cc": @(cc),
              @"thumb": [NSString stringWithFormat:@"https://i.ytimg.com/vi/%@/mqdefault.jpg", vid] };
}

static void IVLVTSearchVideos(NSString *query, BOOL ccOnly, void (^completion)(NSArray<NSDictionary *> *results, NSString *_Nullable error)) {
    NSDictionary *client = @{ @"clientName": @"WEB", @"clientVersion": @"2.20250312.04.00", @"hl": IVLVTLanguage(), @"gl": IVLVTRegion() };
    // search filter: type = video (EgIQAQ), + features = subtitles/CC (EgQQASgB)
    NSDictionary *body = @{ @"context": @{ @"client": client }, @"query": query, @"params": ccOnly ? @"EgQQASgB" : @"EgIQAQ==" };
    NSMutableURLRequest *req = IVLVTInnerTubeRequest(@"https://www.youtube.com/youtubei/v1/search?prettyPrint=false", @"https://www.youtube.com", body);
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSInteger status = [resp isKindOfClass:[NSHTTPURLResponse class]] ? ((NSHTTPURLResponse *)resp).statusCode : 0;
        NSDictionary *json = IVLVTDict(data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil);
        NSMutableArray<NSDictionary *> *out = [NSMutableArray array];
        NSString *error = nil;
        if (status != 200 || !json) {
            error = err.localizedDescription ?: [NSString stringWithFormat:@"HTTP %ld", (long)status];
        } else {
            NSMutableArray *renderers = [NSMutableArray array];
            IVLVTCollect(json[@"contents"] ?: json, @[@"videoRenderer", @"videoWithContextRenderer", @"compactVideoRenderer"], renderers, 0);
            NSMutableSet<NSString *> *seen = [NSMutableSet set];
            for (NSDictionary *r in renderers) {
                NSDictionary *item = IVLVTResult(r, ccOnly);
                if (!item || [seen containsObject:item[@"id"]]) continue;
                [seen addObject:item[@"id"]];
                [out addObject:item];
                if (out.count >= 30) break;
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(out, error); });
    }] resume];
}

#pragma mark - Music video of a song

static BOOL IVLVTIsVideoType(NSString *type) {
    return [type isEqualToString:@"MUSIC_VIDEO_TYPE_OMV"] || [type isEqualToString:@"MUSIC_VIDEO_TYPE_UGC"] ||
           [type isEqualToString:@"MUSIC_VIDEO_TYPE_OFFICIAL_SOURCE_MUSIC"];
}

/// `vid` itself when it already is a video, else the video counterpart of the song (main queue).
static void IVLVTMusicVideoFor(NSString *vid, void (^completion)(NSString *_Nullable mv)) {
    NSDictionary *client = @{ @"clientName": @"WEB_REMIX", @"clientVersion": @"1.20250310.01.00", @"hl": IVLVTLanguage(), @"gl": IVLVTRegion() };
    NSMutableURLRequest *req = IVLVTInnerTubeRequest(@"https://music.youtube.com/youtubei/v1/next?prettyPrint=false", @"https://music.youtube.com",
                                                     @{ @"context": @{ @"client": client }, @"videoId": vid });
    [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        NSDictionary *root = IVLVTDict(data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil);
        NSString *found = nil;
        if (root) {
            NSString *type = IVLVTStr(IVLVTFind(root[@"currentVideoEndpoint"], @"musicVideoType", 0));
            NSDictionary *panel = IVLVTDict(IVLVTFind(root[@"contents"], @"playlistPanelRenderer", 0));
            for (id entry in IVLVTArray(panel[@"contents"]) ?: @[]) {
                NSDictionary *e = IVLVTDict(entry);
                NSDictionary *wrap = IVLVTDict(e[@"playlistPanelVideoWrapperRenderer"]);
                NSDictionary *primary = IVLVTDict(IVLVTDict(wrap[@"primaryRenderer"])[@"playlistPanelVideoRenderer"]) ?: IVLVTDict(e[@"playlistPanelVideoRenderer"]);
                if (![IVLVTStr(primary[@"videoId"]) isEqualToString:vid]) continue;
                if (!type.length) type = IVLVTStr(IVLVTFind(primary, @"musicVideoType", 0));
                if (IVLVTIsVideoType(type)) break;
                // the song/video switch: the counterpart carries the music video's id
                for (id cp in IVLVTArray(wrap[@"counterpart"]) ?: @[]) {
                    NSString *v = IVLVTStr(IVLVTFind(cp, @"videoId", 0));
                    if (IVLVTValidID(v) && ![v isEqualToString:vid]) { found = v; break; }
                }
                break;
            }
            if (!found && IVLVTIsVideoType(type)) found = vid;
        }
        dispatch_async(dispatch_get_main_queue(), ^{ completion(found); });
    }] resume];
}

#pragma mark - Sheets

static UINavigationController *IVLVTSheet(UIViewController *root, BOOL fitVideo) {
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:root];
    nav.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    UISheetPresentationController *sheet = nav.sheetPresentationController;
    if (fitVideo && sheet) {
        UISheetPresentationControllerDetent *fit = [UISheetPresentationControllerDetent customDetentWithIdentifier:@"ivl.video" resolver:^CGFloat(id<UISheetPresentationControllerDetentResolutionContext> context) {
            CGSize s = UIScreen.mainScreen.bounds.size;
            CGFloat w = MIN(s.width, s.height);
            return MIN(context.maximumDetentValue, (w - 32) * 9.0 / 16.0 + 330);
        }];
        sheet.detents = @[fit, UISheetPresentationControllerDetent.largeDetent];
        sheet.prefersGrabberVisible = YES;
    }
    return nav;
}

void IVLPresentVideoCaptionSearch(UIViewController *presenter) {
    if (!presenter) return;
    [presenter presentViewController:IVLVTSheet([IVLVideoCaptionSearchViewController new], NO) animated:YES completion:nil];
}

void IVLPresentMusicVideo(UIViewController *presenter) {
    if (!presenter) return;
    [presenter presentViewController:IVLVTSheet([[IVLVideoViewerViewController alloc] initForCurrentTrack], YES) animated:YES completion:nil];
}

#pragma mark - Native YouTube Music Song/Video Switch & Player View Borrowing

static BOOL IVLTextMatchesMode(NSString *s, BOOL wantVideo) {
    if (!s.length) return NO;
    NSString *low = [s.lowercaseString stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (wantVideo) {
        return [low isEqualToString:@"video"] || [low isEqualToString:@"動画"] || [low isEqualToString:@"동영상"] ||
               [low containsString:@"switch to video"] || [low containsString:@"動画に切り替え"] ||
               [low isEqualToString:@"av_switch_video"] || [low containsString:@"video_button"];
    }
    return [low isEqualToString:@"song"] || [low isEqualToString:@"曲"] || [low isEqualToString:@"노래"] ||
           [low containsString:@"switch to song"] || [low containsString:@"曲に切り替え"] ||
           [low isEqualToString:@"av_switch_song"] || [low containsString:@"song_button"];
}

static BOOL IVLTryToggleAVInView(UIView *v, BOOL wantVideo, NSUInteger depth) {
    if (!v || depth > 28) return NO;
    NSString *clsName = NSStringFromClass([v class]);
    // Never touch our own IVL* UI
    if ([clsName hasPrefix:@"IVL"]) return NO;

    if ([v isKindOfClass:[UISegmentedControl class]]) {
        UISegmentedControl *seg = (UISegmentedControl *)v;
        if (seg.numberOfSegments == 2 && seg.enabled && !seg.hidden) {
            NSString *t0 = [seg titleForSegmentAtIndex:0] ?: @"";
            NSString *t1 = [seg titleForSegmentAtIndex:1] ?: @"";
            if ((IVLTextMatchesMode(t0, NO) && IVLTextMatchesMode(t1, YES)) ||
                [clsName containsString:@"AVSwitch"] || [clsName containsString:@"AudioVideo"] || [clsName containsString:@"SongVideo"]) {
                NSInteger target = wantVideo ? 1 : 0;
                if (seg.selectedSegmentIndex != target) {
                    seg.selectedSegmentIndex = target;
                    [seg sendActionsForControlEvents:UIControlEventValueChanged];
                }
                return YES;
            }
        }
    }

    if ([v isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)v;
        if (btn.enabled && !btn.hidden) {
            NSString *title = btn.currentTitle ?: btn.titleLabel.text ?: @"";
            NSString *acc = btn.accessibilityLabel ?: @"";
            NSString *aid = btn.accessibilityIdentifier ?: @"";
            if (IVLTextMatchesMode(title, wantVideo) || IVLTextMatchesMode(acc, wantVideo) || IVLTextMatchesMode(aid, wantVideo)) {
                if (!btn.selected) {
                    [btn sendActionsForControlEvents:UIControlEventTouchUpInside];
                }
                return YES;
            }
        }
    }

    // Custom YTM AVSwitch containers (e.g. YTMAVSwitch / YTMAudioVideoSwitch)
    if ([clsName containsString:@"AVSwitch"] || [clsName containsString:@"AudioVideoSwitch"] || [clsName containsString:@"SongVideoSwitch"]) {
        SEL sel = wantVideo ? NSSelectorFromString(@"selectVideo") : NSSelectorFromString(@"selectSong");
        if ([v respondsToSelector:sel]) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
            [v performSelector:sel];
#pragma clang diagnostic pop
            return YES;
        }
    }

    for (UIView *sub in v.subviews) {
        if (IVLTryToggleAVInView(sub, wantVideo, depth + 1)) return YES;
    }
    return NO;
}

static BOOL IVLSwitchYTMToVideoMode(BOOL wantVideo) {
    for (UIScene *s in UIApplication.sharedApplication.connectedScenes) {
        if (![s isKindOfClass:[UIWindowScene class]]) continue;
        for (UIWindow *w in ((UIWindowScene *)s).windows) {
            if (IVLTryToggleAVInView(w, wantVideo, 0)) return YES;
        }
    }
    return NO;
}

@implementation IVLVideoViewerViewController {
    NSString *_vid, *_videoTitle;
    IVLTrack *_track;
    BOOL _resolveCurrent;
    BOOL _switchedToVideo;
    BOOL _attachedNative;

    // Saved original host state for YTPlayerViewController.view so we restore it 100% cleanly on close
    __weak UIView *_borrowedView;
    __weak UIView *_origSuperview;
    NSUInteger _origIndex;
    CGRect _origFrame;
    UIViewAutoresizing _origAutoresizing;
    BOOL _origTranslates;
    BOOL _origHidden;
    CGFloat _origAlpha;
    CGFloat _origCornerRadius;
    NSArray<NSLayoutConstraint *> *_savedConstraints;

    UIView *_videoBox;
    UILabel *_placeholderLabel;
    UILabel *_titleLabel, *_artistLabel, *_lyricLabel, *_status;
    UISegmentedControl *_avMode;
    UISlider *_scrubber;
    UILabel *_elapsedLabel, *_durationLabel;
    UIButton *_back10Btn, *_playBtn, *_fwd10Btn;
    UIButton *_playInYTMButton, *_searchButton, *_openButton;
    NSTimer *_timer;
    BOOL _scrubbing;
}

- (instancetype)initWithVideoID:(NSString *)videoID title:(NSString *)title sync:(BOOL)sync {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _vid = IVLVTValidID(videoID) ? [videoID copy] : nil;
        _videoTitle = [title copy];
        _track = [IVLPlaybackManager shared].track;
    }
    return self;
}

- (instancetype)initForCurrentTrack {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _track = [IVLPlaybackManager shared].track;
        _videoTitle = [_track.title copy];
        _resolveCurrent = YES;
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
    [self restoreNativePlayerView];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (UIButton *)buttonWithTitle:(NSString *)title symbol:(NSString *)symbol filled:(BOOL)filled action:(SEL)action {
    UIButtonConfiguration *cfg = filled ? [UIButtonConfiguration tintedButtonConfiguration] : [UIButtonConfiguration plainButtonConfiguration];
    cfg.title = title;
    if (symbol) cfg.image = [UIImage systemImageNamed:symbol];
    cfg.imagePadding = 6;
    cfg.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
    UIButton *b = [UIButton buttonWithConfiguration:cfg primaryAction:nil];
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (UIButton *)transportButton:(NSString *)symbol size:(CGFloat)pt action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *sc = [UIImageSymbolConfiguration configurationWithPointSize:pt weight:UIImageSymbolWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:sc] forState:UIControlStateNormal];
    b.tintColor = UIColor.labelColor;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IVLLoc(@"mv_title");
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    }

    _videoBox = [UIView new];
    _videoBox.backgroundColor = UIColor.blackColor;
    _videoBox.layer.cornerRadius = 12;
    _videoBox.layer.cornerCurve = kCACornerCurveContinuous;
    _videoBox.clipsToBounds = YES;
    _videoBox.translatesAutoresizingMaskIntoConstraints = NO;

    _placeholderLabel = [UILabel new];
    _placeholderLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _placeholderLabel.textColor = UIColor.secondaryLabelColor;
    _placeholderLabel.textAlignment = NSTextAlignmentCenter;
    _placeholderLabel.numberOfLines = 0;
    _placeholderLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_videoBox addSubview:_placeholderLabel];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _titleLabel.numberOfLines = 2;

    _artistLabel = [UILabel new];
    _artistLabel.font = [UIFont systemFontOfSize:13.5 weight:UIFontWeightRegular];
    _artistLabel.textColor = UIColor.secondaryLabelColor;
    _artistLabel.numberOfLines = 1;

    _lyricLabel = [UILabel new];
    _lyricLabel.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    _lyricLabel.textColor = UIColor.secondaryLabelColor;
    _lyricLabel.textAlignment = NSTextAlignmentCenter;
    _lyricLabel.numberOfLines = 2;

    _status = [UILabel new];
    _status.font = [UIFont systemFontOfSize:12.5];
    _status.textColor = UIColor.secondaryLabelColor;
    _status.numberOfLines = 0;

    // Native YouTube Music Song / Video toggle
    _avMode = [[UISegmentedControl alloc] initWithItems:@[@"曲 / Song", @"動画 / Video"]];
    _avMode.selectedSegmentIndex = 1;
    [_avMode addTarget:self action:@selector(avModeChanged) forControlEvents:UIControlEventValueChanged];

    // Native scrubber + elapsed / total
    _scrubber = [UISlider new];
    _scrubber.minimumValue = 0;
    _scrubber.maximumValue = 1;
    [_scrubber addTarget:self action:@selector(scrubBegin) forControlEvents:UIControlEventTouchDown];
    [_scrubber addTarget:self action:@selector(scrubChanged) forControlEvents:UIControlEventValueChanged];
    [_scrubber addTarget:self action:@selector(scrubEnd) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];

    _elapsedLabel = [UILabel new];
    _elapsedLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    _elapsedLabel.textColor = UIColor.secondaryLabelColor;
    _durationLabel = [UILabel new];
    _durationLabel.font = [UIFont monospacedDigitSystemFontOfSize:11.5 weight:UIFontWeightMedium];
    _durationLabel.textColor = UIColor.secondaryLabelColor;
    _durationLabel.textAlignment = NSTextAlignmentRight;
    UIStackView *timeRow = [[UIStackView alloc] initWithArrangedSubviews:@[_elapsedLabel, _durationLabel]];
    timeRow.axis = UILayoutConstraintAxisHorizontal;
    timeRow.distribution = UIStackViewDistributionFillEqually;

    // Transport buttons (-10s, Play/Pause, +10s)
    _back10Btn = [self transportButton:@"gobackward.10" size:22 action:@selector(skipBack10)];
    _playBtn = [self transportButton:@"pause.fill" size:28 action:@selector(togglePlayPause)];
    _fwd10Btn = [self transportButton:@"goforward.10" size:22 action:@selector(skipFwd10)];
    UIStackView *transport = [[UIStackView alloc] initWithArrangedSubviews:@[_back10Btn, _playBtn, _fwd10Btn]];
    transport.axis = UILayoutConstraintAxisHorizontal;
    transport.distribution = UIStackViewDistributionEqualSpacing;
    transport.alignment = UIStackViewAlignmentCenter;
    transport.layoutMargins = UIEdgeInsetsMake(0, 48, 0, 48);
    transport.layoutMarginsRelativeArrangement = YES;

    _playInYTMButton = [self buttonWithTitle:@"YouTube Music でこの動画を再生" symbol:@"play.circle.fill" filled:YES action:@selector(playSelectedInYTM)];
    _playInYTMButton.hidden = YES;
    _searchButton = [self buttonWithTitle:IVLLoc(@"mv_search_videos") symbol:@"magnifyingglass" filled:NO action:@selector(searchVideos)];
    _openButton = [self buttonWithTitle:IVLLoc(@"mv_open_youtube") symbol:@"arrow.up.right.square" filled:NO action:@selector(openInYouTube)];

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[
        _videoBox, _titleLabel, _artistLabel, _lyricLabel, _avMode, _scrubber, timeRow, transport, _status, _playInYTMButton, _searchButton, _openButton
    ]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 10;
    [stack setCustomSpacing:2 afterView:_titleLabel];
    [stack setCustomSpacing:2 afterView:_scrubber];
    stack.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [UIScrollView new];
    scroll.alwaysBounceVertical = YES;
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    [scroll addSubview:stack];
    [self.view addSubview:scroll];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [scroll.topAnchor constraintEqualToAnchor:safe.topAnchor],
        [scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [scroll.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor],
        [scroll.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor],
        [stack.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor constant:12],
        [stack.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor constant:-24],
        [stack.leadingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.leadingAnchor constant:16],
        [stack.trailingAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.trailingAnchor constant:-16],
        [_videoBox.heightAnchor constraintEqualToAnchor:_videoBox.widthAnchor multiplier:9.0 / 16.0],
        [_placeholderLabel.centerXAnchor constraintEqualToAnchor:_videoBox.centerXAnchor],
        [_placeholderLabel.centerYAnchor constraintEqualToAnchor:_videoBox.centerYAnchor],
        [_placeholderLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_videoBox.leadingAnchor constant:16],
        [_placeholderLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_videoBox.trailingAnchor constant:-16],
    ]];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(onTrackChanged) name:IVLTrackDidChangeNotification object:nil];
    [nc addObserver:self selector:@selector(refreshTick) name:IVLLyricsDidChangeNotification object:nil];

    [self refreshTrackMetadata];
    [self attachNativePlayerView];
    if (_resolveCurrent) {
        _switchedToVideo = IVLSwitchYTMToVideoMode(YES);
    } else if (_vid.length) {
        NSString *curVid = [IVLPlaybackManager shared].track.youtubeVideoID ?: [IVLPlaybackManager shared].track.videoID;
        if (![_vid isEqualToString:curVid ?: @""]) {
            _playInYTMButton.hidden = NO;
            _status.text = @"選択した動画は YouTube Music のネイティブプレイヤーで直接再生できます（ログイン済み・広告なし）。";
        } else {
            _switchedToVideo = IVLSwitchYTMToVideoMode(YES);
        }
    }
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    if (_borrowedView && _borrowedView.superview == _videoBox) {
        _borrowedView.frame = _videoBox.bounds;
    }
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    if (!_attachedNative) [self attachNativePlayerView];
    [self startTimer];
    [self refreshTick];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopTimer];
    BOOL leaving = self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed || !self.navigationController;
    if (leaving) {
        [self restoreNativePlayerView];
    }
}

- (void)close {
    [self restoreNativePlayerView];
    [self dismissViewControllerAnimated:YES completion:nil];
}

#pragma mark - Native YTPlayerViewController.view Borrowing

- (void)attachNativePlayerView {
    UIViewController *playerVC = [IVLPlaybackManager shared].player;
    UIView *pv = playerVC.view;
    if (!pv || pv == _videoBox || [pv isDescendantOfView:_videoBox]) {
        if (!pv) {
            _placeholderLabel.hidden = NO;
            _placeholderLabel.text = @"YouTube Music の再生画面から曲または動画を再生してください。";
        }
        return;
    }

    [self restoreNativePlayerView];

    UIView *origSuper = pv.superview;
    if (!origSuper) {
        _placeholderLabel.hidden = NO;
        _placeholderLabel.text = @"YouTube Music のネイティブプレイヤーを取得できませんでした。";
        return;
    }

    // Snapshot AutoLayout constraints referencing `pv` in its original superview so we restore them cleanly
    NSMutableArray<NSLayoutConstraint *> *saved = [NSMutableArray array];
    for (NSLayoutConstraint *c in origSuper.constraints) {
        if (c.firstItem == pv || c.secondItem == pv) [saved addObject:c];
    }
    _savedConstraints = saved;
    _borrowedView = pv;
    _origSuperview = origSuper;
    _origIndex = [origSuper.subviews indexOfObject:pv];
    _origFrame = pv.frame;
    _origAutoresizing = pv.autoresizingMask;
    _origTranslates = pv.translatesAutoresizingMaskIntoConstraints;
    _origHidden = pv.hidden;
    _origAlpha = pv.alpha;
    _origCornerRadius = pv.layer.cornerRadius;

    pv.translatesAutoresizingMaskIntoConstraints = YES;
    pv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    pv.frame = _videoBox.bounds;
    pv.hidden = NO;
    pv.alpha = 1.0;
    pv.layer.cornerRadius = 0;
    [_videoBox addSubview:pv];
    _placeholderLabel.hidden = YES;
    _attachedNative = YES;
}

- (void)restoreNativePlayerView {
    UIView *pv = _borrowedView;
    UIView *origSuper = _origSuperview;
    if (pv && origSuper && pv.superview == _videoBox) {
        [pv removeFromSuperview];
        pv.translatesAutoresizingMaskIntoConstraints = _origTranslates;
        pv.autoresizingMask = _origAutoresizing;
        pv.frame = _origFrame;
        pv.hidden = _origHidden;
        pv.alpha = _origAlpha;
        pv.layer.cornerRadius = _origCornerRadius;
        NSUInteger idx = MIN(_origIndex, origSuper.subviews.count);
        [origSuper insertSubview:pv atIndex:idx];
        if (_savedConstraints.count) {
            @try { [NSLayoutConstraint activateConstraints:_savedConstraints]; } @catch (__unused id e) {}
        }
        [origSuper setNeedsLayout];
        [origSuper layoutIfNeeded];
    }
    _borrowedView = nil;
    _origSuperview = nil;
    _savedConstraints = nil;
    _attachedNative = NO;
}

#pragma mark - Controls & Sync

- (void)onTrackChanged {
    _track = [IVLPlaybackManager shared].track;
    [self refreshTrackMetadata];
    if (!_attachedNative || _borrowedView.superview != _videoBox) {
        [self attachNativePlayerView];
    }
}

- (void)refreshTrackMetadata {
    IVLTrack *t = [IVLPlaybackManager shared].track;
    _track = t;
    _titleLabel.text = (_videoTitle.length && !_resolveCurrent) ? _videoTitle : (t.title ?: IVLLoc(@"nothing_playing"));
    _artistLabel.text = t.artist ?: @"";
    if (_resolveCurrent) {
        _vid = t.youtubeVideoID ?: t.videoID;
    }
    _openButton.hidden = !IVLVTValidID(_vid);
}

- (void)avModeChanged {
    [[UISelectionFeedbackGenerator new] selectionChanged];
    BOOL wantVideo = (_avMode.selectedSegmentIndex == 1);
    BOOL ok = IVLSwitchYTMToVideoMode(wantVideo);
    if (!ok) {
        _status.text = wantVideo ? @"この曲は動画版がないか、現在モード切替ボタンが利用できません。" : @"曲モードへ切り替えできませんでした。";
    } else {
        _status.text = nil;
    }
}

- (void)startTimer {
    if (_timer) return;
    __weak typeof(self) ws = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *t) { [ws refreshTick]; }];
}

- (void)stopTimer {
    [_timer invalidate];
    _timer = nil;
}

- (void)refreshTick {
    IVLPlaybackManager *pm = [IVLPlaybackManager shared];
    double dur = pm.track.duration;
    double cur = pm.rawTimeMs / 1000.0;
    if (!_scrubbing) {
        _scrubber.enabled = dur > 0;
        _scrubber.value = (dur > 0) ? (float)MAX(0.0, MIN(1.0, cur / dur)) : 0.0f;
        _elapsedLabel.text = IVLVTClockString(cur);
        _durationLabel.text = dur > 0 ? IVLVTClockString(dur) : @"--:--";
    }
    BOOL playing = [IVLRemoteControl isPlaying];
    UIImageSymbolConfiguration *sc = [UIImageSymbolConfiguration configurationWithPointSize:28 weight:UIImageSymbolWeightSemibold];
    [_playBtn setImage:[UIImage systemImageNamed:(playing ? @"pause.fill" : @"play.fill") withConfiguration:sc] forState:UIControlStateNormal];

    NSString *line = [pm currentLineText];
    _lyricLabel.text = [line isEqualToString:@"♪"] ? @"• • •" : (line ?: @"");
}

- (void)scrubBegin { _scrubbing = YES; }
- (void)scrubChanged {
    double dur = [IVLPlaybackManager shared].track.duration;
    _elapsedLabel.text = IVLVTClockString(_scrubber.value * dur);
}
- (void)scrubEnd {
    _scrubbing = NO;
    IVLPlaybackManager *pm = [IVLPlaybackManager shared];
    double dur = pm.track.duration;
    if (dur > 0) {
        NSInteger targetMs = (NSInteger)(_scrubber.value * dur * 1000.0);
        [pm seekToMs:targetMs + [IVLSettings integerForKey:IVLKeyGlobalOffset] + [pm songOffsetMs]];
    }
}

- (void)togglePlayPause {
    [[UIImpactFeedbackGenerator new] impactOccurred];
    [IVLRemoteControl togglePlayPause];
    [self refreshTick];
}

- (void)skipBack10 {
    [[UIImpactFeedbackGenerator new] impactOccurred];
    IVLPlaybackManager *pm = [IVLPlaybackManager shared];
    NSInteger raw = MAX(0, pm.rawTimeMs - 10000);
    [pm seekToMs:raw + [IVLSettings integerForKey:IVLKeyGlobalOffset] + [pm songOffsetMs]];
    [self refreshTick];
}

- (void)skipFwd10 {
    [[UIImpactFeedbackGenerator new] impactOccurred];
    IVLPlaybackManager *pm = [IVLPlaybackManager shared];
    NSInteger maxMs = pm.track.duration > 0 ? (NSInteger)(pm.track.duration * 1000.0) : (pm.rawTimeMs + 10000);
    NSInteger raw = MIN(maxMs, pm.rawTimeMs + 10000);
    [pm seekToMs:raw + [IVLSettings integerForKey:IVLKeyGlobalOffset] + [pm songOffsetMs]];
    [self refreshTick];
}

#pragma mark - Actions

- (void)playSelectedInYTM {
    if (!IVLVTValidID(_vid)) return;
    NSURL *ytmURL = [NSURL URLWithString:[NSString stringWithFormat:@"youtubemusic://watch?v=%@", _vid]];
    [self restoreNativePlayerView];
    [UIApplication.sharedApplication openURL:ytmURL options:@{} completionHandler:nil];
    _playInYTMButton.hidden = YES;
    _status.text = nil;
    __weak typeof(self) ws = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [ws attachNativePlayerView];
    });
}

- (void)openInYouTube {
    if (!IVLVTValidID(_vid)) return;
    // Pause YouTube Music first so YouTube's audio session / Picture in Picture isn't interrupted
    if ([IVLRemoteControl isPlaying]) {
        [IVLRemoteControl pause];
    }
    NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", _vid]];
    [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
}

- (void)searchVideos {
    IVLVideoCaptionSearchViewController *s = [IVLVideoCaptionSearchViewController new];
    s.track = _track;
    s.watchMode = YES;
    [self.navigationController pushViewController:s animated:YES];
}

@end

#pragma mark - Subtitle tracks of one video

@interface IVLVideoCaptionPickViewController : UITableViewController
@property (nonatomic, strong, nullable) IVLTrack *track;
@property (nonatomic, copy) NSString *videoID;
@property (nonatomic, copy) NSString *videoTitle;
@property (nonatomic, assign) double videoDuration;
@end

@implementation IVLVideoCaptionPickViewController {
    NSArray<NSDictionary *> *_tracks;
    NSString *_failure;
    BOOL _loading;
    NSInteger _busyRow;
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.videoTitle.length ? self.videoTitle : IVLLoc(@"vcap_title");
    _loading = YES;
    _busyRow = -1;
    UIBarButtonItem *watch = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"play.rectangle"] style:UIBarButtonItemStylePlain target:self action:@selector(watch)];
    watch.accessibilityLabel = IVLLoc(@"vcap_watch");
    self.navigationItem.rightBarButtonItem = watch;

    IVLTrack *track = self.track;
    __weak typeof(self) ws = self;
    [[IVLLyricsService shared] innerTubePlayer:self.videoID completion:^(NSDictionary *player) {
        NSArray<NSDictionary *> *all = IVLCaptionTracksFromPlayerJSON(player);
        NSMutableArray<NSDictionary *> *manual = [NSMutableArray array], *asr = [NSMutableArray array];
        for (NSDictionary *t in all) [([t[@"asr"] boolValue] ? asr : manual) addObject:t];
        NSDictionary *best = track ? IVLPickCaptionTrack(all, track) : nil;   // manual tracks only
        if (best && [manual containsObject:best]) { [manual removeObject:best]; [manual insertObject:best atIndex:0]; }
        NSDictionary *details = IVLVTDict(player[@"videoDetails"]);
        id lenObj = details[@"lengthSeconds"];
        double len = [lenObj respondsToSelector:@selector(doubleValue)] ? [lenObj doubleValue] : 0;
        NSDictionary *playability = IVLVTDict(player[@"playabilityStatus"]);
        NSString *status = IVLVTStr(playability[@"status"]), *reason = IVLVTStr(playability[@"reason"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            ss->_loading = NO;
            ss->_tracks = [manual arrayByAddingObjectsFromArray:asr];
            if (len > 0) ss.videoDuration = len;
            if (!ss->_tracks.count) {
                if (!player) ss->_failure = IVLLoc(@"vcap_search_failed");
                else if (status.length && ![status isEqualToString:@"OK"]) ss->_failure = [NSString stringWithFormat:@"%@ (%@)", IVLLoc(@"vcap_tracks_none"), reason.length ? reason : status];
                else ss->_failure = IVLLoc(@"vcap_tracks_none");
            }
            [ss.tableView reloadData];
        });
    }];
}

- (void)watch {
    double song = self.track.duration;
    BOOL sync = self.videoDuration > 0 && song > 0 && fabs(self.videoDuration - song) <= 3.0;
    IVLVideoViewerViewController *v = [[IVLVideoViewerViewController alloc] initWithVideoID:self.videoID title:self.videoTitle sync:sync];
    [self.navigationController pushViewController:v animated:YES];
}

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (_loading || !_tracks.count) ? 1 : (NSInteger)_tracks.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    double song = self.track.duration;
    if (self.videoDuration <= 0 || song <= 0) return nil;
    NSString *s = [NSString stringWithFormat:IVLLoc(@"vcap_length_fmt"), IVLVTClockString(self.videoDuration), IVLVTClockString(song)];
    double diff = self.videoDuration - song;
    return fabs(diff) <= 2.0 ? [NSString stringWithFormat:@"%@ · %@", s, IVLLoc(@"vcap_len_match")] : [NSString stringWithFormat:@"%@ (%+.0fs)", s, diff];
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section { return IVLLoc(@"vcap_tracks_footer"); }

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:nil];
    c.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    if (_loading || !_tracks.count) {
        c.textLabel.text = _loading ? IVLLoc(@"loading") : (_failure ?: IVLLoc(@"vcap_tracks_none"));
        c.textLabel.numberOfLines = 0;
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        if (_loading) {
            UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
            [sp startAnimating];
            c.accessoryView = sp;
        }
        return c;
    }
    NSDictionary *t = _tracks[indexPath.row];
    c.textLabel.text = [t[@"name"] length] ? t[@"name"] : t[@"lang"];
    BOOL asr = [t[@"asr"] boolValue];
    c.detailTextLabel.text = asr ? [NSString stringWithFormat:@"%@ · %@", t[@"lang"] ?: @"", IVLLoc(@"vcap_auto_generated")] : t[@"lang"];
    c.imageView.image = [UIImage systemImageNamed:asr ? @"waveform" : @"captions.bubble"];
    if (indexPath.row == _busyRow) {
        UIActivityIndicatorView *sp = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
        [sp startAnimating];
        c.accessoryView = sp;
    }
    return c;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_loading || indexPath.row >= (NSInteger)_tracks.count || _busyRow >= 0) return;
    _busyRow = indexPath.row;
    [tableView reloadData];
    NSDictionary *t = _tracks[indexPath.row];
    NSString *label = IVLLoc(@"vcap_source");
    __weak typeof(self) ws = self;
    [[IVLLyricsService shared] fetchCaptionTrack:t durationMs:(NSInteger)(self.track.duration * 1000) label:label completion:^(IVLLyrics *ly, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            ss->_busyRow = -1;
            [ss.tableView reloadData];
            if (!ly.lines.count) {
                UIAlertController *a = [UIAlertController alertControllerWithTitle:IVLLoc(@"not_found") message:err.localizedDescription preferredStyle:UIAlertControllerStyleAlert];
                [a addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
                [ss presentViewController:a animated:YES completion:nil];
                return;
            }
            [[IVLPlaybackManager shared] useManualLyrics:ly providerID:@"captions_manual"];
            [[UINotificationFeedbackGenerator new] notificationOccurred:UINotificationFeedbackTypeSuccess];
            [ss.navigationController dismissViewControllerAnimated:YES completion:nil];
        });
    }];
}

@end

#pragma mark - Video search

@interface IVLVideoCaptionSearchViewController () <UISearchBarDelegate>
@end

@implementation IVLVideoCaptionSearchViewController {
    UISearchController *_search;
    UIActivityIndicatorView *_spinner;
    UIBarButtonItem *_ccItem;
    NSArray<NSDictionary *> *_results;
    NSString *_error;
    BOOL _loading, _searched, _ccOnly;
    NSUInteger _token;
    NSCache<NSString *, UIImage *> *_thumbs;
    NSMutableSet<NSString *> *_loadingThumbs;
}

- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    if (!self.track) self.track = [IVLPlaybackManager shared].track;
    self.title = self.watchMode ? IVLLoc(@"mv_search_title") : IVLLoc(@"vcap_title");
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    }
    _thumbs = [NSCache new];
    _thumbs.countLimit = 80;
    _loadingThumbs = [NSMutableSet set];
    _ccOnly = !self.watchMode;

    _search = [[UISearchController alloc] initWithSearchResultsController:nil];
    _search.obscuresBackgroundDuringPresentation = NO;
    _search.searchBar.delegate = self;
    _search.searchBar.placeholder = IVLLoc(@"vcap_placeholder");
    self.navigationItem.searchController = _search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleMedium];
    _spinner.hidesWhenStopped = YES;
    UIBarButtonItem *spin = [[UIBarButtonItem alloc] initWithCustomView:_spinner];
    if (self.watchMode) {
        self.navigationItem.rightBarButtonItem = spin;
    } else {
        _ccItem = [[UIBarButtonItem alloc] initWithImage:nil style:UIBarButtonItemStylePlain target:self action:@selector(toggleCC)];
        self.navigationItem.rightBarButtonItems = @[_ccItem, spin];
        [self refreshCCItem];
    }

    NSString *q = self.initialQuery;
    if (!q.length && self.track.title.length) {
        q = [NSString stringWithFormat:@"%@ %@", [IVLLyricsService cleanTitle:self.track.title], [IVLLyricsService cleanArtist:self.track.artist ?: @""]];
    }
    _search.searchBar.text = q;
    if (q.length) [self runSearch:q];
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!_search.searchBar.text.length) [_search.searchBar becomeFirstResponder];
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

- (void)refreshCCItem {
    _ccItem.image = [UIImage systemImageNamed:_ccOnly ? @"captions.bubble.fill" : @"captions.bubble"];
    _ccItem.accessibilityLabel = _ccOnly ? IVLLoc(@"vcap_cc_only_on") : IVLLoc(@"vcap_cc_only_off");
}

- (void)toggleCC {
    _ccOnly = !_ccOnly;
    [[UISelectionFeedbackGenerator new] selectionChanged];
    [self refreshCCItem];
    [self runSearch:_search.searchBar.text];
}

- (void)searchBarSearchButtonClicked:(UISearchBar *)searchBar {
    [self runSearch:searchBar.text];
    [searchBar resignFirstResponder];
}

- (void)runSearch:(NSString *)q {
    q = [q ?: @"" stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if (!q.length) return;
    NSUInteger token = ++_token;
    _loading = YES;
    _searched = YES;
    _error = nil;
    [_spinner startAnimating];
    [self.tableView reloadData];
    __weak typeof(self) ws = self;
    IVLVTSearchVideos(q, _ccOnly, ^(NSArray<NSDictionary *> *results, NSString *error) {
        __strong typeof(ws) ss = ws;
        if (!ss || token != ss->_token) return;
        ss->_loading = NO;
        ss->_results = results;
        ss->_error = error;
        [ss->_spinner stopAnimating];
        [ss.tableView reloadData];
    });
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (_loading || !_results.count) ? 1 : (NSInteger)_results.count;
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    if (self.watchMode) return IVLLoc(@"mv_footer");
    return [NSString stringWithFormat:@"%@\n%@", _ccOnly ? IVLLoc(@"vcap_cc_only_on") : IVLLoc(@"vcap_cc_only_off"), IVLLoc(@"vcap_footer")];
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    if (_loading || !_results.count) {
        UITableViewCell *c = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:nil];
        if (_loading) c.textLabel.text = IVLLoc(@"loading");
        else if (_error) c.textLabel.text = [NSString stringWithFormat:@"%@\n%@", IVLLoc(@"vcap_search_failed"), _error];
        else c.textLabel.text = _searched ? IVLLoc(@"vcap_no_results") : @"";
        c.textLabel.numberOfLines = 0;
        c.textLabel.textColor = UIColor.secondaryLabelColor;
        c.selectionStyle = UITableViewCellSelectionStyleNone;
        return c;
    }
    NSDictionary *r = _results[indexPath.row];
    UITableViewCell *c = [tableView dequeueReusableCellWithIdentifier:@"ivlVideo"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleDefault reuseIdentifier:@"ivlVideo"];
    UIListContentConfiguration *cfg = [UIListContentConfiguration subtitleCellConfiguration];
    cfg.text = r[@"title"];
    cfg.textProperties.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    cfg.textProperties.numberOfLines = 2;

    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if ([r[@"channel"] length]) [parts addObject:r[@"channel"]];
    if ([r[@"length"] length]) [parts addObject:r[@"length"]];
    if ([r[@"cc"] boolValue]) [parts addObject:@"CC"];
    double dur = [r[@"duration"] doubleValue], song = self.track.duration;
    if (dur > 0 && song > 0) {
        double diff = dur - song;
        [parts addObject:fabs(diff) <= 2.0 ? [@"✓ " stringByAppendingString:IVLLoc(@"vcap_len_match")] : [NSString stringWithFormat:@"%+.0fs", diff]];
    }
    cfg.secondaryText = [parts componentsJoinedByString:@" · "];
    cfg.secondaryTextProperties.color = UIColor.secondaryLabelColor;
    cfg.secondaryTextProperties.numberOfLines = 2;

    cfg.image = [_thumbs objectForKey:r[@"id"]];
    cfg.imageProperties.maximumSize = CGSizeMake(96, 54);
    cfg.imageProperties.reservedLayoutSize = CGSizeMake(96, 54);
    cfg.imageProperties.cornerRadius = 6;
    c.contentConfiguration = cfg;

    if (self.watchMode) {
        c.accessoryView = nil;
        c.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    } else {
        UIButton *play = [UIButton buttonWithType:UIButtonTypeSystem];
        [play setImage:[UIImage systemImageNamed:@"play.rectangle"] forState:UIControlStateNormal];
        play.frame = CGRectMake(0, 0, 40, 40);
        play.tag = indexPath.row;
        play.accessibilityLabel = IVLLoc(@"vcap_watch");
        [play addTarget:self action:@selector(watchTapped:) forControlEvents:UIControlEventTouchUpInside];
        c.accessoryType = UITableViewCellAccessoryNone;
        c.accessoryView = play;
    }
    [self loadThumbFor:r];
    return c;
}

- (void)loadThumbFor:(NSDictionary *)r {
    NSString *vid = r[@"id"];
    NSURL *url = [NSURL URLWithString:r[@"thumb"] ?: @""];
    if (!vid || !url || [_thumbs objectForKey:vid] || [_loadingThumbs containsObject:vid]) return;
    [_loadingThumbs addObject:vid];
    __weak typeof(self) ws = self;
    [[[NSURLSession sharedSession] dataTaskWithURL:url completionHandler:^(NSData *data, NSURLResponse *resp, NSError *e) {
        UIImage *img = data.length ? [UIImage imageWithData:data] : nil;
        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(ws) ss = ws;
            if (!ss) return;
            [ss->_loadingThumbs removeObject:vid];
            if (!img) return;
            [ss->_thumbs setObject:img forKey:vid];
            if (ss->_loading) return;
            for (NSUInteger i = 0; i < ss->_results.count; i++) {
                if (![ss->_results[i][@"id"] isEqualToString:vid]) continue;
                NSIndexPath *ip = [NSIndexPath indexPathForRow:(NSInteger)i inSection:0];
                if ([ss.tableView.indexPathsForVisibleRows containsObject:ip]) {
                    [ss.tableView reloadRowsAtIndexPaths:@[ip] withRowAnimation:UITableViewRowAnimationNone];
                }
                break;
            }
        });
    }] resume];
}

- (void)watch:(NSDictionary *)r {
    double dur = [r[@"duration"] doubleValue], song = self.track.duration;
    BOOL sync = dur > 0 && song > 0 && fabs(dur - song) <= 3.0;
    IVLVideoViewerViewController *v = [[IVLVideoViewerViewController alloc] initWithVideoID:r[@"id"] title:r[@"title"] sync:sync];
    [self.navigationController pushViewController:v animated:YES];
}

- (void)watchTapped:(UIButton *)sender {
    if (_loading || sender.tag < 0 || sender.tag >= (NSInteger)_results.count) return;
    [self watch:_results[sender.tag]];
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    if (_loading || indexPath.row >= (NSInteger)_results.count) return;
    NSDictionary *r = _results[indexPath.row];
    if (self.watchMode) { [self watch:r]; return; }
    IVLVideoCaptionPickViewController *p = [IVLVideoCaptionPickViewController new];
    p.track = self.track;
    p.videoID = r[@"id"];
    p.videoTitle = r[@"title"];
    p.videoDuration = [r[@"duration"] doubleValue];
    [self.navigationController pushViewController:p animated:YES];
}

@end
