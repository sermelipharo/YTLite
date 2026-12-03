// YTPlusToYTKACE: copies YouTube Plus settings into YTKACE once, so switching from
// YT Plus keeps the tab bar, SponsorBlock, speed and interface choices.
// Reads the YT Plus domain (com.dvntm.ytlite), writes YTKACE keys to the app's
// standard defaults, and logs what it did to Documents/ytkace-migration.log.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

static NSString * const kDoneKey = @"YTPlusToYTKACE.Migrated.v1";
static NSString * const kPrefix = @"YTKACE.Preference.";

static NSMutableArray<NSString *> *gLog;

static void Set(NSUserDefaults *to, NSString *key, id value) {
    if (!value) return;
    [to setObject:value forKey:[kPrefix stringByAppendingString:key]];
    [gLog addObject:[NSString stringWithFormat:@"%@ = %@", key, value]];
}

// Copies a YT Plus boolean, optionally inverted, when YT Plus has it set.
static void CopyBool(NSUserDefaults *from, NSUserDefaults *to, NSString *ytp, NSString *key, BOOL invert) {
    id v = [from objectForKey:ytp];
    if (![v respondsToSelector:@selector(boolValue)]) return;
    Set(to, key, @([v boolValue] != invert));
}

static NSString *HexFromArchivedColor(id data) {
    if (![data isKindOfClass:[NSData class]]) return nil;
    UIColor *color = [NSKeyedUnarchiver unarchivedObjectOfClass:[UIColor class] fromData:data error:nil];
    CGFloat r, g, b, a;
    if (![color getRed:&r green:&g blue:&b alpha:&a]) return nil;
    return [NSString stringWithFormat:@"#%02X%02X%02X",
            (int)lround(MAX(0, MIN(1, r)) * 255), (int)lround(MAX(0, MIN(1, g)) * 255), (int)lround(MAX(0, MIN(1, b)) * 255)];
}

// YT Plus tab ids (browse ids) -> YTKACE tab tokens and their hide keys.
static NSDictionary<NSString *, NSArray<NSString *> *> *TabMap(void) {
    return @{
        @"FEwhat_to_watch": @[@"home", @"Home"],
        @"FEshorts": @[@"shorts", @"Shorts"],
        @"FEuploads": @[@"create", @"Create"],
        @"FEsubscriptions": @[@"subscriptions", @"Subscriptions"],
        @"FElibrary": @[@"you", @"Library"],
        @"FEhistory": @[@"history", @"History"],
        @"VLWL": @[@"watchlater", @"WatchLater"],
        @"FEnotifications_inbox": @[@"notifications", @"Notifs"],
        @"FEplaylist_aggregation": @[@"playlists", @"Playlists"],
        @"FEpost_home": @[@"posts", @"Posts"],
    };
}

static void MigrateTabs(NSUserDefaults *from, NSUserDefaults *to) {
    NSArray *active = [from arrayForKey:@"activeTabs"];
    if (active.count == 0) return;
    NSDictionary *map = TabMap();
    NSMutableArray *order = [NSMutableArray array];
    NSMutableSet *shown = [NSMutableSet set];
    for (NSString *tab in active) {
        NSArray *entry = map[tab];
        if (!entry) { [gLog addObject:[NSString stringWithFormat:@"tab %@: no YTKACE equivalent", tab]]; continue; }
        [order addObject:entry[0]];
        [shown addObject:entry[1]];
    }
    // Every tab YTKACE can show is hidden unless YT Plus had it on the bar,
    // including the YTKACE tab itself (YT Plus had none).
    for (NSString *hide in @[@"Home", @"Shorts", @"Create", @"Subscriptions", @"Library", @"History", @"WatchLater",
                              @"Notifs", @"Playlists", @"Posts", @"Music", @"Live", @"Gaming", @"News", @"Sports",
                              @"Learning", @"Fashion", @"CustomPlaylist", @"YTKACETab"])
        Set(to, [@"Tabs.Hidden." stringByAppendingString:hide], @(![shown containsObject:hide]));
    Set(to, @"Tabs.Order", order);
    NSString *startup = map[[from stringForKey:@"startupTab"] ?: @""][0];
    if (startup) Set(to, @"Tabs.Startup", startup);
    CopyBool(from, to, @"removeLabels", @"Tabs.LabelsHidden", NO);
    CopyBool(from, to, @"removeIndicators", @"Tabs.DotsHidden", NO);
}

static void MigrateSponsorBlock(NSUserDefaults *from, NSUserDefaults *to) {
    Set(to, @"SponsorBlock.Enabled", @([from objectForKey:@"sponsorBlock"] ? [from boolForKey:@"sponsorBlock"] : YES));
    // YT Plus: 0 off, 1 auto-skip, 2 ask, 3 show in player. YTKACE: 0 auto-skip, 1 ask, 2 off, 3 marker.
    NSDictionary *mode = @{@0: @2, @1: @0, @2: @1, @3: @3};
    for (NSString *cat in @[@"sponsor", @"selfpromo", @"interaction", @"intro", @"outro", @"preview",
                            @"music_offtopic", @"filler", @"poi_highlight"]) {
        id v = [from objectForKey:[@"sb_" stringByAppendingString:cat]];
        NSNumber *mapped = v ? mode[@([v integerValue])] : ([cat isEqualToString:@"sponsor"] ? @0 : nil);
        if (mapped) Set(to, [@"SponsorBlock.Behavior." stringByAppendingString:cat], mapped);
        NSString *hex = HexFromArchivedColor([from objectForKey:[NSString stringWithFormat:@"sb_%@_color", cat]]);
        if (hex) Set(to, [@"SponsorBlock.Color." stringByAppendingString:cat], hex);
    }
    if ([from objectForKey:@"sbNotifications"]) Set(to, @"SponsorBlock.NotificationMode", @([from boolForKey:@"sbNotifications"] ? 0 : 2));
    if ([from objectForKey:@"sbSkippedDuration"]) Set(to, @"SponsorBlock.SkipAlertSeconds", @([from doubleForKey:@"sbSkippedDuration"]));
    if ([from objectForKey:@"sbDuration"]) Set(to, @"SponsorBlock.UnskipAlertSeconds", @([from doubleForKey:@"sbDuration"]));
    CopyBool(from, to, @"sbAudio", @"SponsorBlock.AudioFeedback", NO);
    CopyBool(from, to, @"sbPlayerButton", @"SponsorBlock.OverlayButton", NO);
}

static void MigrateRest(NSUserDefaults *from, NSUserDefaults *to) {
    // Default playback rate: YT Plus picks from 0.25x, 0.5x, 0.75x, 1x, 1.25x, ... (index).
    NSArray *rates = @[@0.25, @0.5, @0.75, @1.0, @1.25, @1.5, @1.75, @2.0, @3.0, @4.0, @5.0];
    id rateIndex = [from objectForKey:@"autoSpeedIndex"];
    if (rateIndex && [rateIndex integerValue] >= 0 && [rateIndex integerValue] < (NSInteger)rates.count) {
        NSNumber *rate = rates[[rateIndex integerValue]];
        Set(to, @"Player.StartRate", [rate doubleValue] == 1.0 ? @0 : @(-2));
        if ([rate doubleValue] != 1.0) Set(to, @"Player.CustomRate", rate);
    }
    // YT Plus speeds the video up on a long press; YTKACE has the same as Hold for Speed.
    Set(to, @"Player.HoldSpeedEnabled", @YES);

    CopyBool(from, to, @"hideShorts", @"Shorts.FeedHidden", NO);
    CopyBool(from, to, @"hidePlayables", @"Feed.PlayablesHidden", NO);
    CopyBool(from, to, @"disableAmbientMode", @"Player.AmbientDisabled", NO);
    CopyBool(from, to, @"playerNoClip", @"ActionBar.ClipHidden", NO);
    CopyBool(from, to, @"playerNoHype", @"ActionBar.HypeHidden", NO);
    CopyBool(from, to, @"playerNoRemix", @"ActionBar.RemixHidden", NO);
    CopyBool(from, to, @"playerNoThanks", @"ActionBar.ThanksHidden", NO);
    CopyBool(from, to, @"removeYTMMenu", @"Menu.YouTubeMusicHidden", NO);
    CopyBool(from, to, @"removeDownloadMenu", @"Menu.DownloadHidden", NO);
    CopyBool(from, to, @"noWatermarks", @"Overlay.WatermarkHidden", NO);
    CopyBool(from, to, @"premiumYTLogo", @"Navigation.PremiumLogo", NO);
    CopyBool(from, to, @"noYTLogo", @"Navigation.LogoHidden", NO);
    CopyBool(from, to, @"noCast", @"Navigation.CastHidden", NO);
    CopyBool(from, to, @"videoEndTime", @"Overlay.EndTimeShown", NO);
    CopyBool(from, to, @"exitFullscreen", @"Player.ExitFullscreenAtEnd", NO);
    CopyBool(from, to, @"twoFingerTap", @"Gestures.TwoFingerTap", NO);
    CopyBool(from, to, @"oledTheme", @"Appearance.OLED", NO);
    CopyBool(from, to, @"copyWithTimestamp", @"Sharing.Timestamp", NO);
    CopyBool(from, to, @"noShareChunk", @"Sharing.CleanLinks", NO);
    if ([from boolForKey:@"replacePrevNext"]) Set(to, @"Overlay.PreviousNextSeek", @10);

    // What the replaced tweaks did in the YT Plus build: background play, PiP (YouPiP),
    // dislikes (Return YouTube Dislikes), playback fix (YouFixPlaybackIssues), and
    // YT Plus's download button under the player (plus playlists, which it could not do).
    Set(to, @"Playback.BackgroundAudio", @YES);
    Set(to, @"Player.PiP", @YES);
    Set(to, @"ActionBar.ReturnDislike", @YES);
    Set(to, @"Playback.Fix", @YES);
    Set(to, @"Downloads.Placement", @2);
    Set(to, @"Downloads.PlaylistEnabled", @YES);
}

__attribute__((constructor)) static void YTPlusToYTKACEInit(void) {
    @autoreleasepool {
        NSUserDefaults *to = NSUserDefaults.standardUserDefaults;
        if ([to boolForKey:kDoneKey]) return;
        NSUserDefaults *from = [[NSUserDefaults alloc] initWithSuiteName:@"com.dvntm.ytlite"];
        if (![from objectForKey:@"activeTabs"] && ![from objectForKey:@"autoSpeedIndex"]) return;
        gLog = [NSMutableArray array];
        MigrateTabs(from, to);
        MigrateSponsorBlock(from, to);
        MigrateRest(from, to);
        [to setBool:YES forKey:kDoneKey];
        [to synchronize];
        NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        [[gLog componentsJoinedByString:@"\n"] writeToFile:[docs stringByAppendingPathComponent:@"ytkace-migration.log"]
                                                 atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
}
