// Video tools: YouTube video search -> subtitles as lyrics, and the music video in YouTube's
// official embedded player (see IVLVideoTools.h for the clean-policy notes).

#import "IVLVideoTools.h"
#import <WebKit/WebKit.h>
#import "IVLLyricsService.h"
#import "IVLLyricsService+Private.h"
#import "IVLPlaybackManager.h"
#import "IVLRemoteControl.h"
#import "IVLLocalization.h"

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

#pragma mark - Official embedded player

/// The page origin doubles as the embed's HTTP Referer (YouTube requires embeds to identify the app).
static NSString *IVLVTEmbedOrigin(void) {
    NSString *bid = NSBundle.mainBundle.bundleIdentifier.lowercaseString ?: @"";
    NSCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyz0123456789.-"] invertedSet];
    bid = [[bid componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@""];
    if (!bid.length) bid = @"com.google.ios.youtubemusic";
    return [@"https://" stringByAppendingString:bid];
}

// YouTube IFrame Player API, used as documented. Placeholders: __VID__ __ORIGIN__ __MUTED__ __START__
static NSString *const kIVLVTEmbedHTML =
    @"<!doctype html><html><head><meta charset=\"utf-8\">"
    "<meta name=\"viewport\" content=\"width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no\">"
    "<meta name=\"referrer\" content=\"strict-origin-when-cross-origin\">"
    "<style>html,body{margin:0;padding:0;width:100%;height:100%;background:#000;overflow:hidden}"
    "#p{position:absolute;left:0;top:0;width:100%;height:100%}</style>"
    "</head><body><div id=\"p\"></div><script>"
    "var player=null,ready=false,muted=__MUTED__;"
    "function post(m){try{window.webkit.messageHandlers.ivl.postMessage(m);}catch(e){}}"
    "function onYouTubeIframeAPIReady(){player=new YT.Player('p',{width:'100%',height:'100%',videoId:'__VID__',"
    "playerVars:{playsinline:1,autoplay:1,rel:0,start:__START__,origin:'__ORIGIN__'},"
    "events:{onReady:function(e){ready=true;if(muted){e.target.mute();}else{e.target.unMute();}e.target.playVideo();"
    "post({t:'ready',d:e.target.getDuration()});},"
    "onStateChange:function(e){post({t:'state',s:e.data,d:player.getDuration()});},"
    "onError:function(e){post({t:'error',c:e.data});}}});}"
    "function ivlSetMuted(m){muted=m;if(!ready)return;if(m){player.mute();}else{player.unMute();}}"
    "function ivlPlay(){if(ready)player.playVideo();}"
    "function ivlPause(){if(ready)player.pauseVideo();}"
    "function ivlStop(){if(ready)player.stopVideo();}"
    "function ivlSync(t,playing){if(!ready)return;var s=player.getPlayerState();"
    "if(playing){if(Math.abs(player.getCurrentTime()-t)>0.8)player.seekTo(t,true);if(s!==1&&s!==3)player.playVideo();}"
    "else{if(s===1||s===3)player.pauseVideo();if(s!==-1&&s!==5&&Math.abs(player.getCurrentTime()-t)>0.8)player.seekTo(t,true);}}"
    "</script><script src=\"https://www.youtube.com/iframe_api\"></script></body></html>";

/// WKUserContentController retains its handlers: forward weakly to avoid a retain cycle.
@interface IVLVTScriptProxy : NSObject <WKScriptMessageHandler>
@property (nonatomic, weak) id<WKScriptMessageHandler> target;
@end

@implementation IVLVTScriptProxy
- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    [self.target userContentController:controller didReceiveScriptMessage:message];
}
@end

@interface IVLVideoViewerViewController () <WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate>
@end

@implementation IVLVideoViewerViewController {
    NSString *_vid, *_videoTitle;
    IVLTrack *_track;
    BOOL _sync, _ready, _failed, _resolveCurrent, _pausedYTM, _started;
    double _offset, _videoDuration;
    WKWebView *_web;
    UIView *_videoBox;
    UIActivityIndicatorView *_spinner;
    UILabel *_titleLabel, *_status, *_offsetLabel;
    UISegmentedControl *_mode;
    UIStackView *_offsetRow;
    UIButton *_openButton, *_searchButton;
    NSTimer *_timer;
}

- (instancetype)initWithVideoID:(NSString *)videoID title:(NSString *)title sync:(BOOL)sync {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _vid = IVLVTValidID(videoID) ? [videoID copy] : nil;
        _videoTitle = [title copy];
        _sync = sync;
        _track = [IVLPlaybackManager shared].track;
    }
    return self;
}

- (instancetype)initForCurrentTrack {
    if ((self = [super initWithNibName:nil bundle:nil])) {
        _track = [IVLPlaybackManager shared].track;
        _videoTitle = [_track.title copy];
        _sync = YES;
        _resolveCurrent = YES;
    }
    return self;
}

- (void)dealloc {
    [_timer invalidate];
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

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = IVLLoc(@"mv_title");
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    if (self.navigationController.viewControllers.firstObject == self) {
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    }

    WKWebViewConfiguration *cfg = [WKWebViewConfiguration new];
    cfg.allowsInlineMediaPlayback = YES;
    cfg.allowsPictureInPictureMediaPlayback = NO;   // no Picture in Picture (clean policy)
    cfg.mediaTypesRequiringUserActionForPlayback = WKAudiovisualMediaTypeNone;
    IVLVTScriptProxy *proxy = [IVLVTScriptProxy new];
    proxy.target = self;
    [cfg.userContentController addScriptMessageHandler:proxy name:@"ivl"];
    _web = [[WKWebView alloc] initWithFrame:CGRectZero configuration:cfg];
    _web.opaque = NO;
    _web.backgroundColor = UIColor.blackColor;
    _web.scrollView.backgroundColor = UIColor.blackColor;
    _web.scrollView.scrollEnabled = NO;
    _web.navigationDelegate = self;
    _web.UIDelegate = self;
    _web.translatesAutoresizingMaskIntoConstraints = NO;

    _videoBox = [UIView new];
    _videoBox.backgroundColor = UIColor.blackColor;
    _videoBox.layer.cornerRadius = 12;
    _videoBox.layer.cornerCurve = kCACornerCurveContinuous;
    _videoBox.clipsToBounds = YES;
    _videoBox.translatesAutoresizingMaskIntoConstraints = NO;
    [_videoBox addSubview:_web];

    _spinner = [[UIActivityIndicatorView alloc] initWithActivityIndicatorStyle:UIActivityIndicatorViewStyleLarge];
    _spinner.color = UIColor.whiteColor;
    _spinner.hidesWhenStopped = YES;
    _spinner.translatesAutoresizingMaskIntoConstraints = NO;
    [_videoBox addSubview:_spinner];
    [_spinner startAnimating];

    _titleLabel = [UILabel new];
    _titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    _titleLabel.numberOfLines = 2;
    _titleLabel.text = _videoTitle;

    _status = [UILabel new];
    _status.font = [UIFont systemFontOfSize:13];
    _status.textColor = UIColor.secondaryLabelColor;
    _status.numberOfLines = 0;

    _mode = [[UISegmentedControl alloc] initWithItems:@[IVLLoc(@"mv_mode_sync"), IVLLoc(@"mv_mode_sound")]];
    _mode.selectedSegmentIndex = _sync ? 0 : 1;
    [_mode addTarget:self action:@selector(modeChanged) forControlEvents:UIControlEventValueChanged];

    UILabel *offTitle = [UILabel new];
    offTitle.text = IVLLoc(@"mv_offset");
    offTitle.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    offTitle.textColor = UIColor.secondaryLabelColor;
    [offTitle setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    _offsetLabel = [UILabel new];
    _offsetLabel.font = [UIFont monospacedDigitSystemFontOfSize:14 weight:UIFontWeightBold];
    _offsetLabel.textAlignment = NSTextAlignmentCenter;
    _offsetLabel.userInteractionEnabled = YES;
    [_offsetLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(resetOffset)]];
    [_offsetLabel.widthAnchor constraintGreaterThanOrEqualToConstant:64].active = YES;
    __weak typeof(self) ws = self;
    UIButton *(^step)(NSString *, double) = ^UIButton *(NSString *t, double delta) {
        UIButtonConfiguration *c = [UIButtonConfiguration grayButtonConfiguration];
        c.title = t;
        c.cornerStyle = UIButtonConfigurationCornerStyleCapsule;
        c.contentInsets = NSDirectionalEdgeInsetsMake(6, 8, 6, 8);
        return [UIButton buttonWithConfiguration:c primaryAction:[UIAction actionWithHandler:^(UIAction *a) { [ws adjustOffset:delta]; }]];
    };
    UIView *spacer = [UIView new];
    [spacer setContentHuggingPriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    [spacer setContentCompressionResistancePriority:1 forAxis:UILayoutConstraintAxisHorizontal];
    _offsetRow = [[UIStackView alloc] initWithArrangedSubviews:@[offTitle, spacer, step(@"−1", -1.0), step(@"−0.2", -0.2), _offsetLabel, step(@"+0.2", 0.2), step(@"+1", 1.0)]];
    _offsetRow.axis = UILayoutConstraintAxisHorizontal;
    _offsetRow.alignment = UIStackViewAlignmentCenter;
    _offsetRow.spacing = 6;
    [self refreshOffsetLabel];

    _searchButton = [self buttonWithTitle:IVLLoc(@"mv_search_videos") symbol:@"magnifyingglass" filled:YES action:@selector(searchVideos)];
    _searchButton.hidden = YES;
    _openButton = [self buttonWithTitle:IVLLoc(@"mv_open_youtube") symbol:@"arrow.up.right.square" filled:NO action:@selector(openInYouTube)];
    _openButton.hidden = YES;

    UILabel *footer = [UILabel new];
    footer.text = IVLLoc(@"mv_footer");
    footer.font = [UIFont systemFontOfSize:12];
    footer.textColor = UIColor.tertiaryLabelColor;
    footer.numberOfLines = 0;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[_videoBox, _titleLabel, _status, _mode, _offsetRow, _searchButton, _openButton, footer]];
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 12;
    [stack setCustomSpacing:8 afterView:_titleLabel];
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
        [_web.topAnchor constraintEqualToAnchor:_videoBox.topAnchor],
        [_web.bottomAnchor constraintEqualToAnchor:_videoBox.bottomAnchor],
        [_web.leadingAnchor constraintEqualToAnchor:_videoBox.leadingAnchor],
        [_web.trailingAnchor constraintEqualToAnchor:_videoBox.trailingAnchor],
        [_spinner.centerXAnchor constraintEqualToAnchor:_videoBox.centerXAnchor],
        [_spinner.centerYAnchor constraintEqualToAnchor:_videoBox.centerYAnchor],
    ]];

    NSNotificationCenter *nc = [NSNotificationCenter defaultCenter];
    [nc addObserver:self selector:@selector(appWillResignActive) name:UIApplicationWillResignActiveNotification object:nil];
    [nc addObserver:self selector:@selector(appDidBecomeActive) name:UIApplicationDidBecomeActiveNotification object:nil];

    _offsetRow.hidden = !_sync;
    [self start];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self startTimer];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self stopTimer];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    BOOL leaving = self.isMovingFromParentViewController || self.isBeingDismissed || self.navigationController.isBeingDismissed || !self.navigationController;
    if (leaving) {
        [_web evaluateJavaScript:@"ivlStop()" completionHandler:nil];
        [_web loadHTMLString:@"<html></html>" baseURL:nil];
        _ready = NO;
        [self resumeYTM];
    } else if (_ready) {
        [_web evaluateJavaScript:@"ivlPause()" completionHandler:nil];   // covered by another screen
    }
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }

#pragma mark Loading

- (void)start {
    if (_started) return;
    _started = YES;
    if (_vid) { [self loadPlayer]; return; }
    if (!_resolveCurrent || !_track) { [self showNotFound]; return; }
    _status.text = IVLLoc(@"mv_finding");
    NSString *base = [[IVLPlaybackManager shared] captionVideoIDForTrack:_track] ?: _track.youtubeVideoID;
    if (IVLVTValidID(base)) { [self resolveFrom:base]; return; }
    __weak typeof(self) ws = self;
    [[IVLLyricsService shared] youtubeVideoIDForTrack:_track completion:^(NSString *vid) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (IVLVTValidID(vid)) [ws resolveFrom:vid]; else [ws showNotFound];
        });
    }];
}

- (void)resolveFrom:(NSString *)vid {
    __weak typeof(self) ws = self;
    IVLVTMusicVideoFor(vid, ^(NSString *mv) {
        __strong typeof(ws) ss = ws;
        if (!ss) return;
        if (!IVLVTValidID(mv)) { [ss showNotFound]; return; }
        ss->_vid = mv;
        [ss loadPlayer];
    });
}

- (void)showNotFound {
    [_spinner stopAnimating];
    _status.text = IVLLoc(@"mv_not_found");
    _status.textColor = UIColor.secondaryLabelColor;
    _searchButton.hidden = NO;
    _mode.enabled = NO;
}

- (double)targetTime { return [IVLPlaybackManager shared].rawTimeMs / 1000.0 + _offset; }

- (void)loadPlayer {
    if (!IVLVTValidID(_vid)) return;
    _failed = NO;
    _ready = NO;
    _status.text = nil;
    _searchButton.hidden = YES;
    _openButton.hidden = NO;
    _mode.enabled = YES;
    [_spinner startAnimating];
    NSString *origin = IVLVTEmbedOrigin();
    long start = _sync ? (long)floor(MAX(0, [self targetTime])) : 0;
    NSString *html = kIVLVTEmbedHTML;
    html = [html stringByReplacingOccurrencesOfString:@"__VID__" withString:_vid];
    html = [html stringByReplacingOccurrencesOfString:@"__ORIGIN__" withString:origin];
    html = [html stringByReplacingOccurrencesOfString:@"__MUTED__" withString:(_sync ? @"true" : @"false")];
    html = [html stringByReplacingOccurrencesOfString:@"__START__" withString:[NSString stringWithFormat:@"%ld", start]];
    [_web loadHTMLString:html baseURL:[NSURL URLWithString:[origin stringByAppendingString:@"/"]]];
    if (!_sync) [self pauseYTM];
}

#pragma mark Modes & sync

- (void)pauseYTM {
    if (!_pausedYTM && [IVLRemoteControl isPlaying]) _pausedYTM = [IVLRemoteControl pause];
}

- (void)resumeYTM {
    if (!_pausedYTM) return;
    _pausedYTM = NO;
    [IVLRemoteControl play];
}

- (void)modeChanged {
    [[UISelectionFeedbackGenerator new] selectionChanged];
    _sync = _mode.selectedSegmentIndex == 0;
    [self applyMode];
}

- (void)applyMode {
    _offsetRow.hidden = !_sync;
    if (_ready) [_web evaluateJavaScript:[NSString stringWithFormat:@"ivlSetMuted(%@)", _sync ? @"true" : @"false"] completionHandler:nil];
    if (_sync) {
        [self resumeYTM];
        [self startTimer];
        [self syncNow];
    } else {
        [self stopTimer];
        [self pauseYTM];
        if (_ready) [_web evaluateJavaScript:@"ivlPlay()" completionHandler:nil];
    }
}

- (void)startTimer {
    if (_timer || !_sync || !_ready || _failed) return;
    __weak typeof(self) ws = self;
    _timer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *t) { [ws syncNow]; }];
}

- (void)stopTimer {
    [_timer invalidate];
    _timer = nil;
}

- (void)syncNow {
    if (!_ready || !_sync || _failed) return;
    // YouTube Music keeps running in the background: never drive the video from there
    if (UIApplication.sharedApplication.applicationState != UIApplicationStateActive) return;
    double t = [self targetTime];
    BOOL playing = [IVLRemoteControl isPlaying] && t >= 0 && (_videoDuration <= 0 || t < _videoDuration - 0.25);
    t = MAX(0, _videoDuration > 0 ? MIN(t, _videoDuration) : t);
    [_web evaluateJavaScript:[NSString stringWithFormat:@"ivlSync(%.3f,%@)", t, playing ? @"true" : @"false"] completionHandler:nil];
}

- (void)appWillResignActive {
    [self stopTimer];
    if (_ready) [_web evaluateJavaScript:@"ivlPause()" completionHandler:nil];   // no background / PiP playback
}

- (void)appDidBecomeActive {
    if (self.viewIfLoaded.window) [self startTimer];
}

- (void)adjustOffset:(double)delta {
    _offset = round((_offset + delta) * 10.0) / 10.0;
    [[UISelectionFeedbackGenerator new] selectionChanged];
    [self refreshOffsetLabel];
    [self syncNow];
}

- (void)resetOffset {
    _offset = 0;
    [self refreshOffsetLabel];
    [self syncNow];
}

- (void)refreshOffsetLabel { _offsetLabel.text = [NSString stringWithFormat:@"%+.1fs", _offset]; }

- (void)updateLengthNote {
    double song = _track.duration;
    if (_failed || song <= 0 || _videoDuration <= 0) return;
    double diff = _videoDuration - song;
    if (fabs(diff) <= 2.5) { _status.text = nil; return; }
    _status.text = [NSString stringWithFormat:IVLLoc(@"mv_length_diff_fmt"), diff];
    _status.textColor = UIColor.secondaryLabelColor;
}

#pragma mark Actions

- (void)openInYouTube {
    if (!IVLVTValidID(_vid)) return;
    NSURL *u = [NSURL URLWithString:[NSString stringWithFormat:@"https://www.youtube.com/watch?v=%@", _vid]];
    [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
}

- (void)searchVideos {
    IVLVideoCaptionSearchViewController *s = [IVLVideoCaptionSearchViewController new];
    s.track = _track;
    s.watchMode = YES;
    [self.navigationController pushViewController:s animated:YES];
}

#pragma mark WebKit

- (void)userContentController:(WKUserContentController *)controller didReceiveScriptMessage:(WKScriptMessage *)message {
    NSDictionary *b = IVLVTDict(message.body);
    NSString *type = IVLVTStr(b[@"t"]);
    id d = b[@"d"];
    if ([d respondsToSelector:@selector(doubleValue)] && [d doubleValue] > 0) _videoDuration = [d doubleValue];
    if ([type isEqualToString:@"ready"]) {
        _ready = YES;
        [_spinner stopAnimating];
        [self applyMode];
        [self updateLengthNote];
    } else if ([type isEqualToString:@"state"]) {
        [_spinner stopAnimating];
        [self updateLengthNote];
    } else if ([type isEqualToString:@"error"]) {
        id code = b[@"c"];
        long c = [code respondsToSelector:@selector(longValue)] ? [code longValue] : 0;
        _failed = YES;
        [self stopTimer];
        [self resumeYTM];
        [_spinner stopAnimating];
        _status.text = [NSString stringWithFormat:IVLLoc(@"mv_embed_error_fmt"), c];
        _status.textColor = UIColor.systemOrangeColor;
        _openButton.hidden = NO;
    }
}

- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    // links inside the player (YouTube logo, title, end screen) open outside instead of replacing the embed
    if (action.targetFrame.isMainFrame && action.navigationType == WKNavigationTypeLinkActivated) {
        NSURL *u = action.request.URL;
        if (u) [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}

- (WKWebView *)webView:(WKWebView *)webView createWebViewWithConfiguration:(WKWebViewConfiguration *)configuration
   forNavigationAction:(WKNavigationAction *)action windowFeatures:(WKWindowFeatures *)windowFeatures {
    NSURL *u = action.request.URL;
    if ([u.scheme isEqualToString:@"https"] || [u.scheme isEqualToString:@"http"]) {
        [UIApplication.sharedApplication openURL:u options:@{} completionHandler:nil];
    }
    return nil;
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView {
    if (_vid && !_failed && self.viewIfLoaded.window) [self loadPlayer];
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
