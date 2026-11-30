// Video tools:
//  - search YouTube videos and use the subtitles of the chosen video as this song's lyrics
//  - watch the music video in YouTube's official embedded player (IFrame Player API)
//
// Clean policy: the official embed is used as is (its ads and controls are untouched), no media
// streams are extracted or downloaded, and Picture in Picture / background playback stay disabled.

#import <UIKit/UIKit.h>
#import "IVLModels.h"

NS_ASSUME_NONNULL_BEGIN

/// YouTube video search. Default: tapping a result lists its subtitles, a pick pins them to the song.
/// watchMode: tapping a result opens the video instead.
@interface IVLVideoCaptionSearchViewController : UITableViewController
@property (nonatomic, strong, nullable) IVLTrack *track;
@property (nonatomic, assign) BOOL watchMode;
@property (nonatomic, copy, nullable) NSString *initialQuery;
@end

/// Official YouTube embedded player in a sheet.
/// sync = muted and following YouTube Music's playback position; otherwise the video plays with
/// its own sound and YouTube Music is paused until the sheet closes.
@interface IVLVideoViewerViewController : UIViewController
- (instancetype)initWithVideoID:(NSString *)videoID title:(nullable NSString *)title sync:(BOOL)sync;
/// Resolves the music video of the song that is playing (song/video switch of the app).
- (instancetype)initForCurrentTrack;
@end

void IVLPresentVideoCaptionSearch(UIViewController *presenter);
void IVLPresentMusicVideo(UIViewController *presenter);

NS_ASSUME_NONNULL_END
