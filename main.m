// Sweep: swipe through your photo library.
//   left  = mark for deletion (nothing is deleted until you confirm on Review; iOS then keeps
//           them in Recently Deleted for 30 days)
//   right = keep
//   up    = pick a Shared Album for it from a tray of buckets. Apple doesn't let other apps add
//           to iCloud Shared Albums directly, so each album's photos are posted in one batch
//           through the share sheet. Posted photos then wait in Review with the left swipes, and
//           are only deleted once Sweep can find them in their shared album.

#import <UIKit/UIKit.h>
#import <Photos/Photos.h>
#import <PhotosUI/PhotosUI.h>
#import <AVFoundation/AVFoundation.h>
#import <CoreData/CoreData.h>
#import <CoreLocation/CoreLocation.h>
#import <objc/message.h>
#import <objc/runtime.h>

typedef NS_ENUM(NSInteger, SWAction) { SWActionDelete = 0, SWActionKeep = 1, SWActionShare = 2, SWActionSkip = 3 };

// The Hidden album lives in the same queue as shared albums, under a key no real album can have.
static NSString *const SWHiddenKey = @"\u2063hidden";
static NSString *SWAlbumName(NSString *album) { return [album isEqualToString:SWHiddenKey] ? @"Hidden" : album; }

#pragma mark - Store (decisions survive app restarts)

@interface SWStore : NSObject
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *kept;
@property (nonatomic, strong) NSMutableOrderedSet<NSString *> *trash;
// Shared Album queue: album name -> photos waiting to be posted there, in swipe order.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableOrderedSet<NSString *> *> *albums;
@property (nonatomic, strong) NSMutableArray<NSString *> *recentAlbums; // most recently used first
@property (nonatomic, strong) NSMutableArray<NSString *> *quickAlbums;  // the two quick-drop buttons, in fixed slots
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *lastPhoto; // album -> last photo sent there
// Posted to a Shared Album and now waiting in Review. photo id -> batch id; batch id ->
// {album, photos: [ids], albumAssets: [ids of the copies that appeared in the shared album]}.
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSString *> *postedTo;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSMutableDictionary *> *batches;
- (void)forgetPosted:(NSString *)ident;
@property (nonatomic) long long freedBytes;
// Lifetime numbers for the Stats page: counters, postedByAlbum {album: n}, days {yyyy-MM-dd: swipes}.
@property (nonatomic, strong) NSMutableDictionary *stats;
- (void)bump:(NSString *)key by:(NSInteger)n;
- (void)bumpAlbum:(NSString *)album by:(NSInteger)n;
- (void)bumpToday:(NSInteger)n;
+ (instancetype)shared;
- (void)save;
- (NSUInteger)queuedCount;
- (NSArray<NSString *> *)queuedAlbums; // albums with something waiting, most recent first
- (void)queue:(NSString *)ident album:(NSString *)album;
- (void)unqueue:(NSString *)ident;
- (void)useAlbum:(NSString *)album;
- (NSArray<NSString *> *)albumChoices; // Photos' shared albums + any used here, recent first
@end

@implementation SWStore
+ (instancetype)shared {
    static SWStore *s;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [SWStore new]; });
    return s;
}
- (instancetype)init {
    if ((self = [super init])) {
        NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
        _kept = [NSMutableOrderedSet orderedSetWithArray:[d arrayForKey:@"kept"] ?: @[]];
        _trash = [NSMutableOrderedSet orderedSetWithArray:[d arrayForKey:@"trash"] ?: @[]];
        _albums = [NSMutableDictionary dictionary];
        NSDictionary *saved = [d dictionaryForKey:@"sharedAlbums"];
        for (NSString *name in saved) {
            id ids = saved[name];
            if ([ids isKindOfClass:NSArray.class] && [ids count]) _albums[name] = [NSMutableOrderedSet orderedSetWithArray:ids];
        }
        _recentAlbums = [[d arrayForKey:@"recentAlbums"] mutableCopy] ?: [NSMutableArray array];
        _quickAlbums = [[d arrayForKey:@"quickAlbums"] mutableCopy] ?: [NSMutableArray array];
        if (!_quickAlbums.count) for (NSString *name in _recentAlbums) if (_quickAlbums.count < 2) [_quickAlbums addObject:name];
        _lastPhoto = [[d dictionaryForKey:@"lastPhoto"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _postedTo = [[d dictionaryForKey:@"postedTo"] mutableCopy] ?: [NSMutableDictionary dictionary];
        _batches = [NSMutableDictionary dictionary];
        NSDictionary *b = [d dictionaryForKey:@"batches"];
        for (NSString *k in b) if ([b[k] isKindOfClass:NSDictionary.class]) _batches[k] = [b[k] mutableCopy];
        _freedBytes = [[d objectForKey:@"freedBytes"] longLongValue];
        _stats = [NSMutableDictionary dictionary];
        NSDictionary *st = [d dictionaryForKey:@"stats"];
        for (NSString *k in st) _stats[k] = [st[k] isKindOfClass:NSDictionary.class] ? [st[k] mutableCopy] : st[k];
        if (!_stats[@"since"]) {
            _stats[@"since"] = [NSDate date];
            _stats[@"swipedKeep"] = @(_kept.count); // decisions made before stats existed
        }
        if (!_stats[@"days"]) _stats[@"days"] = [NSMutableDictionary dictionary];
        if (!_stats[@"postedByAlbum"]) _stats[@"postedByAlbum"] = [NSMutableDictionary dictionary];
    }
    return self;
}
- (void)bump:(NSString *)key by:(NSInteger)n {
    self.stats[key] = @(MAX(0, [self.stats[key] integerValue] + n));
}
- (void)bumpAlbum:(NSString *)album by:(NSInteger)n {
    NSMutableDictionary *m = self.stats[@"postedByAlbum"];
    m[album] = @(MAX(0, [m[album] integerValue] + n));
}
static NSString *SWDayKey(NSDate *d) {
    static NSDateFormatter *f;
    if (!f) { f = [NSDateFormatter new]; f.dateFormat = @"yyyy-MM-dd"; f.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"]; }
    return [f stringFromDate:d];
}
- (void)bumpToday:(NSInteger)n {
    NSMutableDictionary *days = self.stats[@"days"];
    NSString *k = SWDayKey([NSDate date]);
    days[k] = @(MAX(0, [days[k] integerValue] + n));
}
- (void)save {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    [d setObject:self.kept.array forKey:@"kept"];
    [d setObject:self.trash.array forKey:@"trash"];
    NSMutableDictionary *albums = [NSMutableDictionary dictionary];
    for (NSString *name in self.albums) if (self.albums[name].count) albums[name] = self.albums[name].array;
    [d setObject:albums forKey:@"sharedAlbums"];
    [d setObject:self.recentAlbums forKey:@"recentAlbums"];
    [d setObject:self.quickAlbums forKey:@"quickAlbums"];
    [d setObject:self.lastPhoto forKey:@"lastPhoto"];
    [d setObject:self.postedTo forKey:@"postedTo"];
    [d setObject:self.batches forKey:@"batches"];
    [d setObject:@(self.freedBytes) forKey:@"freedBytes"];
    [d setObject:self.stats forKey:@"stats"];
}
- (void)forgetPosted:(NSString *)ident {
    NSString *batch = self.postedTo[ident];
    if (!batch) return;
    [self.postedTo removeObjectForKey:ident];
    if (![self.postedTo.allValues containsObject:batch]) [self.batches removeObjectForKey:batch];
}
- (NSUInteger)queuedCount {
    NSUInteger n = 0;
    for (NSString *name in self.albums) n += self.albums[name].count;
    return n;
}
- (NSArray<NSString *> *)queuedAlbums {
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *name in self.recentAlbums) if (self.albums[name].count) [out addObject:name];
    for (NSString *name in [self.albums.allKeys sortedArrayUsingSelector:@selector(localizedCaseInsensitiveCompare:)])
        if (self.albums[name].count && ![out containsObject:name]) [out addObject:name];
    return out;
}
- (void)queue:(NSString *)ident album:(NSString *)album {
    [self unqueue:ident];
    if (!self.albums[album]) self.albums[album] = [NSMutableOrderedSet orderedSet];
    [self.albums[album] addObject:ident];
    if (![album isEqualToString:SWHiddenKey]) self.lastPhoto[album] = ident;
    [self useAlbum:album];
}
- (void)unqueue:(NSString *)ident {
    for (NSString *name in self.albums.allKeys) {
        [self.albums[name] removeObject:ident];
        if (!self.albums[name].count) [self.albums removeObjectForKey:name];
    }
}
- (void)useAlbum:(NSString *)album {
    [self.recentAlbums removeObject:album];
    [self.recentAlbums insertObject:album atIndex:0];
    while (self.recentAlbums.count > 30) [self.recentAlbums removeLastObject];
    // Quick-drop slots stay put; a new album replaces whichever slot was used longer ago.
    if ([self.quickAlbums containsObject:album]) return;
    if (self.quickAlbums.count < 2) { [self.quickAlbums addObject:album]; return; }
    NSUInteger a = [self.recentAlbums indexOfObject:self.quickAlbums[0]];
    NSUInteger b = [self.recentAlbums indexOfObject:self.quickAlbums[1]];
    self.quickAlbums[(a == NSNotFound || (b != NSNotFound && a > b)) ? 0 : 1] = album;
}
- (NSArray<NSString *> *)albumChoices {
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in self.recentAlbums) if (![out containsObject:name] && ![name isEqualToString:SWHiddenKey]) [out addObject:name];
    for (NSString *name in self.albums) if (![out containsObject:name] && ![name isEqualToString:SWHiddenKey]) [out addObject:name];
    // Shared albums that exist in Photos, the one with the newest photo first.
    PHFetchResult<PHAssetCollection *> *r = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
        subtype:PHAssetCollectionSubtypeAlbumCloudShared options:nil];
    NSMutableArray<NSDictionary *> *fromPhotos = [NSMutableArray array];
    [r enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
        if (!c.localizedTitle.length) return;
        PHFetchOptions *o = [PHFetchOptions new];
        o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
        o.fetchLimit = 1;
        NSDate *newest = [PHAsset fetchAssetsInAssetCollection:c options:o].firstObject.creationDate ?: [NSDate distantPast];
        [fromPhotos addObject:@{@"name": c.localizedTitle, @"date": newest}];
    }];
    [fromPhotos sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) { return [b[@"date"] compare:a[@"date"]]; }];
    for (NSDictionary *e in fromPhotos) if (![out containsObject:e[@"name"]]) [out addObject:e[@"name"]];
    return out;
}
@end

#pragma mark - Helpers

static NSString *SWFormatCount(NSUInteger n) {
    static NSNumberFormatter *f;
    if (!f) { f = [NSNumberFormatter new]; f.numberStyle = NSNumberFormatterDecimalStyle; }
    return [f stringFromNumber:@(n)];
}

static NSString *SWPlural(NSUInteger n, NSString *word) {
    return [NSString stringWithFormat:@"%@ %@%@", SWFormatCount(n), word, n == 1 ? @"" : @"s"];
}

static NSString *SWDuration(NSTimeInterval t) {
    int s = (int)round(t);
    return [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

static UIColor *SWHex(uint32_t rgb) {
    return [UIColor colorWithRed:((rgb >> 16) & 0xFF) / 255.0 green:((rgb >> 8) & 0xFF) / 255.0 blue:(rgb & 0xFF) / 255.0 alpha:1];
}

static PHFetchResult<PHAsset *> *SWFetch(BOOL ascending, NSPredicate *predicate) {
    PHFetchOptions *o = [PHFetchOptions new];
    o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:ascending]];
    o.predicate = predicate;
    return [PHAsset fetchAssetsWithOptions:o];
}

static UIButton *SWMakePill(NSString *symbol, UIColor *color) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    b.backgroundColor = color;
    b.tintColor = UIColor.whiteColor;
    [b setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [b setImage:[UIImage systemImageNamed:symbol] forState:UIControlStateNormal];
    b.contentEdgeInsets = UIEdgeInsetsMake(10, 16, 10, 20);
    b.titleEdgeInsets = UIEdgeInsetsMake(0, 8, 0, -8);
    b.layer.cornerRadius = 21;
    b.layer.shadowColor = UIColor.blackColor.CGColor;
    b.layer.shadowOpacity = 0.2;
    b.layer.shadowRadius = 8;
    b.layer.shadowOffset = CGSizeMake(0, 3);
    return b;
}

#pragma mark - Shared Album posting

@interface SWSharedPoster : NSObject
// One album queued: posts it. Several: asks which album to post first.
+ (void)postFrom:(UIViewController *)vc source:(UIView *)source done:(dispatch_block_t)done;
+ (void)postAlbum:(NSString *)album from:(UIViewController *)vc source:(UIView *)source done:(dispatch_block_t)done;
// Pick (or name a new) shared album. Calls back with nil if cancelled.
+ (void)pickAlbumFrom:(UIViewController *)vc source:(UIView *)source title:(NSString *)title done:(void (^)(NSString *album))done;
+ (void)newAlbumFrom:(UIViewController *)vc done:(void (^)(NSString *album))done;
// Hides everything queued for Hidden (one iOS permission prompt for the batch).
+ (void)hideQueuedFrom:(UIViewController *)vc done:(dispatch_block_t)done;
@end

#pragma mark - Album picker (visual)

static void SWRunSelfTest(UIWindow *win) __attribute__((unused));
static UIBarButtonItem *SWReviewItem(id target, SEL action) {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightBold];
    b.contentEdgeInsets = UIEdgeInsetsMake(7, 13, 7, 15);
    b.layer.cornerRadius = 17;
    b.layer.shadowOffset = CGSizeMake(0, 2);
    b.layer.shadowRadius = 8;
    b.tag = -1;
    [b addTarget:target action:action forControlEvents:UIControlEventTouchUpInside];
    return [[UIBarButtonItem alloc] initWithCustomView:b];
}
static void SWSetReviewCount(UIBarButtonItem *it, NSUInteger n) {
    UIButton *b = (UIButton *)it.customView;
    if (![b isKindOfClass:UIButton.class]) return;
    UIColor *ink = n ? UIColor.whiteColor : UIColor.secondaryLabelColor;
    [b setTitle:n ? [NSString stringWithFormat:@"Review %@", SWFormatCount(n)] : @"Review" forState:UIControlStateNormal];
    [b setTitleColor:ink forState:UIControlStateNormal];
    b.backgroundColor = n ? UIColor.systemBlueColor : UIColor.tertiarySystemFillColor;
    b.layer.shadowColor = UIColor.systemBlueColor.CGColor;
    b.layer.shadowOpacity = n ? 0.55 : 0;
    [b sizeToFit];
    NSInteger old = b.tag;
    b.tag = (NSInteger)n;
    if (old >= 0 && (NSInteger)n > old) { // a little bounce when something new is marked
        [UIView animateWithDuration:0.1 animations:^{ b.transform = CGAffineTransformMakeScale(1.12, 1.12); } completion:^(BOOL f) {
            [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.5 initialSpringVelocity:0 options:0 animations:^{ b.transform = CGAffineTransformIdentity; } completion:nil];
        }];
    }
}

static UIBarButtonItem *SWSelectItem(id target, SEL action, BOOL selecting) {
    if (selecting) return [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:target action:action];
    UIBarButtonItem *b = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle"]
                                                          style:UIBarButtonItemStylePlain target:target action:action];
    b.accessibilityLabel = @"Select";
    return b;
}

// The navigation item to use: the container's when a screen is shown inside one.
static UINavigationItem *SWNavItem(UIViewController *vc) {
    UIViewController *p = vc.parentViewController;
    return (!p || [p isKindOfClass:UINavigationController.class]) ? vc.navigationItem : p.navigationItem;
}
static NSString *const SWNewAlbumKey = @"⁣new";

// Shared albums by name, and each album's photos, kept for a minute: Photos is slow to ask
// (there are over a hundred albums), and the tray asks about each one several times.
static NSMutableDictionary *SWAlbumBox(void) { // @synchronized
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static void SWForgetAlbumCaches(void) {
    NSMutableDictionary *d = SWAlbumBox();
    @synchronized (d) { [d removeAllObjects]; }
}

// Shared album collections in Photos with this name.
static NSArray<PHAssetCollection *> *SWCollectionsNamed(NSString *album) {
    NSMutableDictionary *box = SWAlbumBox();
    @synchronized (box) {
        NSDate *t = box[@"t"];
        if (!t || -t.timeIntervalSinceNow > 60) {
            NSMutableDictionary *m = [NSMutableDictionary dictionary];
            PHFetchResult<PHAssetCollection *> *r = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
                subtype:PHAssetCollectionSubtypeAlbumCloudShared options:nil];
            [r enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
                NSString *title = c.localizedTitle ?: @"";
                if (!m[title]) m[title] = [NSMutableArray array];
                [m[title] addObject:c];
            }];
            box[@"m"] = m;
            box[@"t"] = [NSDate date];
            box[@"assets"] = [NSMutableDictionary dictionary];
        }
        return [box[@"m"][album] copy] ?: @[];
    }
}

static id SWValue(id o, NSString *key) {
    @try { return [o respondsToSelector:NSSelectorFromString(key)] ? [o valueForKey:key] : nil; } @catch (id e) { return nil; }
}

// First non-empty string in v (a string, or a list of them).
static NSString *SWStr(id v) {
    if ([v isKindOfClass:NSString.class] && [(NSString *)v length]) return v;
    if ([v isKindOfClass:NSArray.class] || [v isKindOfClass:NSOrderedSet.class] || [v isKindOfClass:NSSet.class])
        for (id x in v) if ([x isKindOfClass:NSString.class] && [(NSString *)x length]) return x;
    return nil;
}

// Every property name an object has (Core Data attributes included).
static NSArray<NSString *> *SWKeysOf(id o) {
    NSMutableOrderedSet<NSString *> *keys = [NSMutableOrderedSet orderedSet];
    if ([o isKindOfClass:NSManagedObject.class]) [keys addObjectsFromArray:((NSManagedObject *)o).entity.attributesByName.allKeys];
    for (Class c = [o class]; c && c != NSObject.class && c != NSManagedObject.class; c = class_getSuperclass(c)) {
        unsigned n = 0;
        objc_property_t *ps = class_copyPropertyList(c, &n);
        for (unsigned i = 0; i < n; i++) [keys addObject:@(property_getName(ps[i]))];
        free(ps);
    }
    return keys.array;
}

static BOOL SWIsEmail(NSString *x) { return [x containsString:@"@"]; }

// The people an album is shared with, read from Photos' own records: [{name, email, state}],
// state is member / invited / left. nil if this iOS version won't say. trace gets field names only.
static NSArray<NSDictionary *> *SWSubscribers(PHAssetCollection *c, NSMutableString *trace) {
    @try {
        id lib = PHPhotoLibrary.sharedPhotoLibrary, pl = nil;
        for (NSString *k in @[@"photoLibrary", @"photoLibraryForCurrentQueueQoS"]) if ((pl = SWValue(lib, k))) break;
        NSManagedObjectContext *ctx = SWValue(pl, @"managedObjectContext");
        NSManagedObjectID *oid = SWValue(c, @"objectID");
        if (![ctx isKindOfClass:NSManagedObjectContext.class] || ![oid isKindOfClass:NSManagedObjectID.class]) { [trace appendString:@" no-ctx"]; return nil; }
        __block NSMutableArray<NSDictionary *> *out = nil;
        [ctx performBlockAndWait:^{
            @try {
                id mo = [ctx existingObjectWithID:oid error:nil];
                id records = SWValue(mo, @"cloudAlbumSubscriberRecords");
                [trace appendFormat:@" records=%s n=%lu", object_getClassName(records), (unsigned long)[records count]];
                if (![records count]) {
                    NSString *guid = SWValue(mo, @"cloudGUID");
                    if ([guid isKindOfClass:NSString.class]) {
                        NSFetchRequest *fr = [NSFetchRequest fetchRequestWithEntityName:@"CloudSharedAlbumInvitationRecord"];
                        fr.predicate = [NSPredicate predicateWithFormat:@"albumGUID == %@", guid];
                        NSError *err = nil;
                        NSArray *found = [ctx executeFetchRequest:fr error:&err];
                        [trace appendFormat:@" fetched=%@ err=%ld", found ? @(found.count) : @"nil", (long)err.code];
                        if (found.count) records = found;
                    }
                }
                if (![records respondsToSelector:@selector(countByEnumeratingWithState:objects:count:)]) return;
                out = [NSMutableArray array];
                BOOL listed = NO;
                for (id r in records) {
                    NSArray<NSString *> *keys = SWKeysOf(r);
                    if (!listed) { // field names that have something in them — never the values
                        listed = YES;
                        NSMutableArray *filled = [NSMutableArray array];
                        for (NSString *k in keys) if (SWValue(r, k)) [filled addObject:k];
                        [trace appendFormat:@" class=%s fields=%@", object_getClassName(r), [filled componentsJoinedByString:@","]];
                    }
                    NSString *first = SWStr(SWValue(r, @"inviteeFirstName")), *last = SWStr(SWValue(r, @"inviteeLastName"));
                    NSString *name = [[NSString stringWithFormat:@"%@ %@", first ?: @"", last ?: @""]
                                      stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
                    for (NSString *k in @[@"inviteeFullName", @"inviteeDisplayName", @"fullName", @"displayName"])
                        if (!name.length) name = SWStr(SWValue(r, k));
                    SEL sel = NSSelectorFromString(@"inviteeDisplayNameIncludingEmail:");
                    if (!name.length && [r respondsToSelector:sel]) {
                        NSString *d = ((id (*)(id, SEL, BOOL))objc_msgSend)(r, sel, NO);
                        if ([d isKindOfClass:NSString.class] && d.length && !SWIsEmail(d)) name = d;
                    }
                    for (NSString *k in keys) { // any other name field this iOS has
                        if (name.length) break;
                        NSString *lk = k.lowercaseString;
                        if (![lk containsString:@"name"] || [lk containsString:@"hash"] || [lk containsString:@"email"] || [lk containsString:@"id"]) continue;
                        NSString *v = SWStr(SWValue(r, k));
                        if (v.length && !SWIsEmail(v)) name = v;
                    }
                    NSString *email = SWStr(SWValue(r, @"inviteeEmails"));
                    for (NSString *k in keys) {
                        if (email.length) break;
                        NSString *lk = k.lowercaseString;
                        if (![lk containsString:@"email"] || [lk containsString:@"hash"]) continue;
                        NSString *v = SWStr(SWValue(r, k));
                        if (SWIsEmail(v)) email = v;
                    }
                    NSString *phone = SWStr(SWValue(r, @"inviteePhones"));
                    if (!name.length) name = email ?: phone;
                    if (!name.length) continue;
                    NSString *lower = [SWValue(r, @"invitationStateDescription") description].lowercaseString ?: @"";
                    NSString *state = ([lower containsString:@"unsubscrib"] || [lower containsString:@"declin"]) ? @"left"
                                    : ([lower containsString:@"invit"] || [lower containsString:@"pend"]) ? @"invited" : @"member";
                    NSMutableDictionary *d = [@{@"name": name, @"state": state} mutableCopy];
                    if (email.length && ![email isEqualToString:name]) d[@"email"] = email;
                    [out addObject:d];
                }
                [trace appendFormat:@" n=%lu", (unsigned long)out.count];
            } @catch (id e) { [trace appendFormat:@" exc=%@", e]; out = nil; }
        }];
        return out;
    } @catch (id e) { [trace appendFormat:@" exc=%@", e]; return nil; }
}

// Who's in an album: {owner, ownerEmail, mine, open, people}. people is missing when iOS won't say.
static NSDictionary *SWAlbumPeopleTrace(NSString *album, NSMutableString *trace) {
    PHAssetCollection *c = SWCollectionsNamed(album).firstObject;
    if (!c) return nil;
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSString *owner = SWStr(SWValue(c, @"cloudOwnerFullName"));
    if (!owner) {
        NSString *f = SWStr(SWValue(c, @"cloudOwnerFirstName")), *l = SWStr(SWValue(c, @"cloudOwnerLastName"));
        owner = [[NSString stringWithFormat:@"%@ %@", f ?: @"", l ?: @""] stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    }
    if (owner.length) out[@"owner"] = owner;
    NSString *ownerEmail = SWStr(SWValue(c, @"cloudOwnerEmail"));
    if (SWIsEmail(ownerEmail)) out[@"ownerEmail"] = ownerEmail;
    out[@"mine"] = @([SWValue(c, @"isOwnedCloudSharedAlbum") boolValue]);
    id open = SWValue(c, @"isCloudMultipleContributorsEnabled") ?: SWValue(c, @"isMultipleContributorCloudSharedAlbum");
    if (open) out[@"open"] = @([open boolValue]);
    [trace appendFormat:@" owner=%@ ownerEmail=%@ mine=%@", owner.length ? @"yes" : @"no", ownerEmail ? @"yes" : @"no", out[@"mine"]];
    NSArray *people = SWSubscribers(c, trace);
    if (people) out[@"people"] = people;
    return out;
}
static NSDictionary *SWAlbumPeople(NSString *album) { return SWAlbumPeopleTrace(album, [NSMutableString string]); }

// One line for headers: "Your album · Sam, Priya +2"
static NSString *SWPeopleLine(NSDictionary *info) {
    if (!info) return @"Not in Photos yet";
    NSMutableArray *bits = [NSMutableArray array];
    [bits addObject:[info[@"mine"] boolValue] ? @"Your album" : [NSString stringWithFormat:@"Owner: %@", info[@"owner"] ?: @"someone else"]];
    if (info[@"people"]) {
        NSMutableArray *names = [NSMutableArray array];
        for (NSDictionary *pp in info[@"people"]) if (![pp[@"state"] isEqualToString:@"left"]) [names addObject:pp[@"name"]];
        if (!names.count) [bits addObject:@"no one else yet"];
        else {
            NSMutableArray *firsts = [NSMutableArray array];
            for (NSString *n in names) {
                if (firsts.count == 2) break;
                [firsts addObject:[n componentsSeparatedByString:@" "].firstObject];
            }
            NSString *list = [firsts componentsJoinedByString:@", "];
            if (names.count > 2) list = [list stringByAppendingFormat:@" +%lu", (unsigned long)(names.count - 2)];
            [bits addObject:list];
        }
    }
    return [bits componentsJoinedByString:@"  ·  "];
}

static UIImage *SWInitialsImage(NSString *name, CGFloat side) {
    NSMutableString *ini = [NSMutableString string];
    for (NSString *w in [name componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet]) {
        if (w.length && ini.length < 2 && [NSCharacterSet.letterCharacterSet characterIsMember:[w characterAtIndex:0]])
            [ini appendString:[[w substringToIndex:1] uppercaseString]];
    }
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
    return [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        NSArray *g = @[(id)[UIColor colorWithWhite:0.66 alpha:1].CGColor, (id)[UIColor colorWithWhite:0.50 alpha:1].CGColor];
        CGGradientRef grad = CGGradientCreateWithColors(cs, (__bridge CFArrayRef)g, NULL);
        CGContextAddEllipseInRect(ctx.CGContext, CGRectMake(0, 0, side, side));
        CGContextClip(ctx.CGContext);
        CGContextDrawLinearGradient(ctx.CGContext, grad, CGPointZero, CGPointMake(0, side), 0);
        CGGradientRelease(grad);
        CGColorSpaceRelease(cs);
        NSString *t = ini.length ? ini : @"?";
        NSDictionary *at = @{NSFontAttributeName: [UIFont systemFontOfSize:side * 0.4 weight:UIFontWeightSemibold],
                             NSForegroundColorAttributeName: UIColor.whiteColor};
        CGSize ts = [t sizeWithAttributes:at];
        [t drawAtPoint:CGPointMake((side - ts.width) / 2, (side - ts.height) / 2) withAttributes:at];
    }];
}

// Who's in a shared album, laid out like Photos' own list: everyone with their email, owner marked.
@interface SWPeopleViewController : UITableViewController
@property (nonatomic, copy) NSString *album;
@property (nonatomic, strong) NSArray<NSDictionary *> *sections; // {title, rows: [{name, email, tag}]}
@property (nonatomic, copy) NSString *footer;
@end

@implementation SWPeopleViewController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = SWAlbumName(self.album);
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemDone target:self action:@selector(close)];
    self.tableView.rowHeight = 60;
    NSDictionary *info = SWAlbumPeople(self.album);
    NSMutableArray *sections = [NSMutableArray array];
    if (!info) {
        self.footer = @"This album isn't in Photos yet, so it has no members.";
    } else {
        NSMutableArray *rows = [NSMutableArray array], *left = [NSMutableArray array];
        BOOL mine = [info[@"mine"] boolValue];
        NSMutableDictionary *owner = [@{@"name": mine ? @"You" : (info[@"owner"] ?: @"Owner"), @"tag": @"Owner"} mutableCopy];
        if (info[@"ownerEmail"]) owner[@"email"] = info[@"ownerEmail"];
        [rows addObject:owner];
        if (!mine) [rows addObject:@{@"name": @"You"}];
        for (NSDictionary *pp in info[@"people"]) {
            NSMutableDictionary *r = [pp mutableCopy];
            if ([pp[@"state"] isEqualToString:@"left"]) { [left addObject:r]; continue; }
            if ([pp[@"state"] isEqualToString:@"invited"]) r[@"tag"] = @"Invited";
            [rows addObject:r];
        }
        [sections addObject:@{@"title": [NSString stringWithFormat:@"Participants · %lu", (unsigned long)rows.count], @"rows": rows}];
        if (left.count) [sections addObject:@{@"title": @"Left or declined", @"rows": left}];
        NSMutableArray *notes = [NSMutableArray array];
        if (![info[@"people"] count]) [notes addObject:@"iOS doesn't let other apps see who else is in a shared album. Photos has the full list: open the album and tap the person icon."];
        if (info[@"open"]) [notes addObject:[info[@"open"] boolValue] ? @"Members can add photos too." : @"Only the owner can add photos."];
        self.footer = [notes componentsJoinedByString:@" "];
    }
    self.sections = sections;
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return MAX(1, (NSInteger)self.sections.count); }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec {
    return sec < (NSInteger)self.sections.count ? [self.sections[sec][@"rows"] count] : 0;
}
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec {
    return sec < (NSInteger)self.sections.count ? self.sections[sec][@"title"] : nil;
}
- (NSString *)tableView:(UITableView *)tv titleForFooterInSection:(NSInteger)sec {
    return sec == MAX(1, (NSInteger)self.sections.count) - 1 ? self.footer : nil;
}

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"p"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:@"p"];
    NSDictionary *row = self.sections[ip.section][@"rows"][ip.row];
    cell.textLabel.text = row[@"name"];
    cell.textLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightMedium];
    cell.detailTextLabel.text = row[@"email"];
    cell.detailTextLabel.textColor = UIColor.secondaryLabelColor;
    cell.imageView.image = SWInitialsImage(row[@"name"], 38);
    cell.selectionStyle = UITableViewCellSelectionStyleNone;
    BOOL faded = [self.sections[ip.section][@"title"] hasPrefix:@"Left"];
    cell.textLabel.textColor = faded ? UIColor.secondaryLabelColor : UIColor.labelColor;
    UILabel *tag = nil;
    if (row[@"tag"]) {
        tag = [UILabel new];
        tag.text = row[@"tag"];
        tag.font = [UIFont systemFontOfSize:15];
        tag.textColor = UIColor.secondaryLabelColor;
        [tag sizeToFit];
    }
    cell.accessoryView = tag;
    return cell;
}
@end

static void SWShowPeople(UIViewController *vc, NSString *album) {
    SWPeopleViewController *pv = [SWPeopleViewController new];
    pv.album = album;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:pv];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wunguarded-availability-new"
    if ([nav respondsToSelector:@selector(sheetPresentationController)]) { // iOS 15+: half-height sheet
        nav.sheetPresentationController.detents = @[UISheetPresentationControllerDetent.mediumDetent, UISheetPresentationControllerDetent.largeDetent];
        nav.sheetPresentationController.prefersGrabberVisible = YES;
    }
#pragma clang diagnostic pop
    [vc presentViewController:nav animated:YES completion:nil];
}

// Writes Documents/sweep-probe.txt: what Sweep can see about each shared album. Field names and
// counts only, never names or emails, so it's safe to pull off the phone for debugging.
static void SWProbeIfAsked(void) {
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    NSMutableString *out = [NSMutableString string];
    PHFetchResult<PHAssetCollection *> *r = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
        subtype:PHAssetCollectionSubtypeAlbumCloudShared options:nil];
    [out appendFormat:@"auth=%ld albums=%lu\n", (long)[PHPhotoLibrary authorizationStatus], (unsigned long)r.count];
    NSUInteger i = 0;
    for (PHAssetCollection *c in r) {
        NSMutableString *t = [NSMutableString string];
        NSDictionary *info = SWAlbumPeopleTrace(c.localizedTitle, t);
        NSArray *people = info[@"people"];
        NSUInteger withEmail = 0;
        for (NSDictionary *pp in people) if (pp[@"email"]) withEmail++;
        [out appendFormat:@"album%lu:%@ people=%@ withEmail=%lu\n", (unsigned long)i++, t, people ? @(people.count) : @"nil", (unsigned long)withEmail];
    }
    // Map of the first few albums' records: relationships with counts, and the field names of
    // whatever they point to. Plus method names that mention members on the album classes.
    NSUInteger shown = 0;
    for (PHAssetCollection *c in r) {
        if (shown++ >= 3) break;
        @try {
            id lib = PHPhotoLibrary.sharedPhotoLibrary, pl = nil;
            for (NSString *k in @[@"photoLibrary", @"photoLibraryForCurrentQueueQoS"]) if ((pl = SWValue(lib, k))) break;
            NSManagedObjectContext *ctx = SWValue(pl, @"managedObjectContext");
            NSManagedObjectID *oid = SWValue(c, @"objectID");
            if (![ctx isKindOfClass:NSManagedObjectContext.class] || ![oid isKindOfClass:NSManagedObjectID.class]) continue;
            [ctx performBlockAndWait:^{
                @try {
                    NSManagedObject *mo = [ctx existingObjectWithID:oid error:nil];
                    [out appendFormat:@"\nmap%lu entity=%@ class=%s\n", (unsigned long)shown, mo.entity.name, object_getClassName(mo)];
                    NSMutableArray *attrs = [NSMutableArray array];
                    for (NSString *k in mo.entity.attributesByName) if ([mo valueForKey:k]) [attrs addObject:k];
                    [out appendFormat:@" attrs: %@\n", [attrs componentsJoinedByString:@","]];
                    [mo.entity.relationshipsByName enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSRelationshipDescription *rd, BOOL *stop) {
                        id v = [mo valueForKey:k];
                        NSUInteger n = rd.isToMany ? [v count] : (v ? 1 : 0);
                        [out appendFormat:@" rel %@ -> %@ n=%lu", k, rd.destinationEntity.name, (unsigned long)n];
                        id first = rd.isToMany ? ([v respondsToSelector:@selector(firstObject)] ? [v firstObject] : [v anyObject]) : v;
                        if (n && [first isKindOfClass:NSManagedObject.class] && n < 5000) {
                            NSMutableArray *f = [NSMutableArray array];
                            for (NSString *a in ((NSManagedObject *)first).entity.attributesByName) if ([first valueForKey:a]) [f addObject:a];
                            [out appendFormat:@" fields=%@", [f componentsJoinedByString:@","]];
                        }
                        [out appendString:@"\n"];
                    }];
                } @catch (id e) { [out appendFormat:@" map exc=%@\n", e]; }
            }];
        } @catch (id e) { [out appendFormat:@" map exc=%@\n", e]; }
    }
    @try {
        id lib = PHPhotoLibrary.sharedPhotoLibrary, pl = nil;
        for (NSString *k in @[@"photoLibrary", @"photoLibraryForCurrentQueueQoS"]) if ((pl = SWValue(lib, k))) break;
        NSManagedObjectContext *ctx = SWValue(pl, @"managedObjectContext");
        if ([ctx isKindOfClass:NSManagedObjectContext.class]) [ctx performBlockAndWait:^{
            @try {
                NSManagedObjectModel *model = ctx.persistentStoreCoordinator.managedObjectModel;
                for (NSEntityDescription *e in model.entities) {
                    NSString *ln = e.name.lowercaseString;
                    if (!([ln containsString:@"cloud"] || [ln containsString:@"comment"] || [ln containsString:@"invit"] || [ln containsString:@"person"] || [ln containsString:@"share"] || [ln containsString:@"particip"])) continue;
                    NSFetchRequest *fr = [NSFetchRequest fetchRequestWithEntityName:e.name];
                    NSUInteger n = [ctx countForFetchRequest:fr error:nil];
                    [out appendFormat:@"\nentity %@ n=%lu attrs=%@", e.name, (unsigned long)n, [e.attributesByName.allKeys componentsJoinedByString:@","]];
                }
                // Relationships of one asset in a shared album
                PHAssetCollection *c0 = r.firstObject;
                PHAsset *a0 = c0 ? [PHAsset fetchAssetsInAssetCollection:c0 options:nil].firstObject : nil;
                NSManagedObjectID *aid = SWValue(a0, @"objectID");
                NSManagedObject *am = [aid isKindOfClass:NSManagedObjectID.class] ? [ctx existingObjectWithID:aid error:nil] : nil;
                [am.entity.relationshipsByName enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSRelationshipDescription *rd, BOOL *stop) {
                    id v = [am valueForKey:k];
                    NSUInteger n = rd.isToMany ? [v count] : (v ? 1 : 0);
                    if (n) [out appendFormat:@"\nassetrel %@ -> %@ n=%lu", k, rd.destinationEntity.name, (unsigned long)n];
                }];
            } @catch (id e) { [out appendFormat:@"\nentity exc=%@", e]; }
        }];
    } @catch (id e) {}
    for (id obj in @[r.firstObject ?: NSNull.null]) {
        for (Class k = [obj class]; k && k != NSObject.class; k = class_getSuperclass(k)) {
            unsigned n = 0;
            Method *ms = class_copyMethodList(k, &n);
            NSMutableArray *hits = [NSMutableArray array];
            for (unsigned i = 0; i < n; i++) {
                NSString *m = NSStringFromSelector(method_getName(ms[i])), *lm = m.lowercaseString;
                if ([lm containsString:@"subscri"] || [lm containsString:@"invit"] || [lm containsString:@"particip"] || [lm containsString:@"member"] || [lm containsString:@"owner"])
                    [hits addObject:m];
            }
            free(ms);
            if (hits.count) [out appendFormat:@"\nmethods %s: %@\n", class_getName(k), [hits componentsJoinedByString:@" "]];
        }
    }
    [out writeToFile:[docs stringByAppendingPathComponent:@"sweep-probe.txt"] atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static NSString *SWMonthYear(NSDate *d) {
    static NSDateFormatter *f;
    if (!f) { f = [NSDateFormatter new]; f.dateFormat = @"MMM ’yy"; }
    return d ? [f stringFromDate:d] : @"";
}

static NSString *SWDateRange(NSDate *first, NSDate *last) {
    if (!first || !last) return @"";
    NSString *a = SWMonthYear(first), *b = SWMonthYear(last);
    return [a isEqualToString:b] ? a : [NSString stringWithFormat:@"%@ – %@", a, b];
}

// Capture dates of what's in an album: {first, last, median} (any may be missing).
// Albums Sweep knows about but that aren't in Photos yet use the photos waiting for them.
static NSDictionary *SWAlbumDates(NSString *album) {
    NSMutableArray<NSDate *> *firsts = [NSMutableArray array], *lasts = [NSMutableArray array];
    NSDate *median = nil;
    NSUInteger biggest = 0;
    PHFetchOptions *o = [PHFetchOptions new];
    o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:YES]];
    for (PHAssetCollection *c in SWCollectionsNamed(album)) {
        PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsInAssetCollection:c options:o];
        if (!r.count) continue;
        if (r.firstObject.creationDate) [firsts addObject:r.firstObject.creationDate];
        if (r.lastObject.creationDate) [lasts addObject:r.lastObject.creationDate];
        if (r.count > biggest) { biggest = r.count; median = r[r.count / 2].creationDate; }
    }
    if (!biggest) {
        NSArray *waiting = SWStore.shared.albums[album].array;
        if (waiting.count) {
            PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:waiting options:o];
            if (r.count) {
                if (r.firstObject.creationDate) [firsts addObject:r.firstObject.creationDate];
                if (r.lastObject.creationDate) [lasts addObject:r.lastObject.creationDate];
                median = r[r.count / 2].creationDate;
            }
        }
    }
    NSMutableDictionary *out = [NSMutableDictionary dictionary];
    NSDate *first = [firsts valueForKeyPath:@"@min.self"], *last = [lasts valueForKeyPath:@"@max.self"];
    if (first) out[@"first"] = first;
    if (last) out[@"last"] = last;
    if (median) out[@"median"] = median;
    return out;
}

// Full look inside an album (defined further down).
@interface SWAlbumBrowserViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, copy) NSString *album;
@property (nonatomic) BOOL cameraRoll; // your whole library instead of an album
@property (nonatomic, strong) PHAssetCollection *collection; // any other Photos album
@property (nonatomic, copy) dispatch_block_t onChoose; // shows a "Drop it here" button when set
@end

// Up to `limit` of the most recently added items in an album (newest first), plus its total.
static NSArray<PHAsset *> *SWAlbumPeek(NSString *album, NSUInteger limit, NSUInteger *total) {
    NSMutableArray<PHAsset *> *out = [NSMutableArray array];
    NSUInteger n = 0;
    for (PHAssetCollection *c in SWCollectionsNamed(album)) {
        PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsInAssetCollection:c options:nil];
        n += r.count;
        for (NSInteger i = (NSInteger)r.count - 1; i >= 0 && out.count < limit; i--) [out addObject:r[i]];
    }
    // Not in Photos yet (named in Sweep, never posted): show what's waiting for it.
    if (out.count < limit) {
        NSArray *waiting = SWStore.shared.albums[album].array.reverseObjectEnumerator.allObjects;
        if (waiting.count) {
            PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:waiting options:nil];
            [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
                if (out.count < limit) [out addObject:a]; else *stop = YES;
            }];
        }
    }
    if (total) *total = n;
    return out;
}

static void SWLoadThumb(PHAsset *a, UIImageView *iv, CGFloat side) {
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    CGFloat px = side * UIScreen.mainScreen.scale;
    NSString *ident = a.localIdentifier;
    iv.accessibilityIdentifier = ident;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(px, px)
        contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if (img && [iv.accessibilityIdentifier isEqualToString:ident]) iv.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
}

@interface SWAlbumTile : UICollectionViewCell
@property (nonatomic, strong) UIView *mosaic;
@property (nonatomic, strong) NSArray<UIImageView *> *quads;
@property (nonatomic, strong) UIImageView *big;
@property (nonatomic, strong) UILabel *nameLabel, *detailLabel, *datesLabel;
@end

@implementation SWAlbumTile
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _mosaic = [UIView new];
        _mosaic.clipsToBounds = YES;
        _mosaic.layer.cornerRadius = 14;
        _mosaic.backgroundColor = UIColor.tertiarySystemFillColor;
        [self.contentView addSubview:_mosaic];
        NSMutableArray *q = [NSMutableArray array];
        for (int i = 0; i < 4; i++) {
            UIImageView *iv = [UIImageView new];
            iv.contentMode = UIViewContentModeScaleAspectFill;
            iv.clipsToBounds = YES;
            [_mosaic addSubview:iv];
            [q addObject:iv];
        }
        _quads = q;
        _big = [UIImageView new];
        _big.contentMode = UIViewContentModeScaleAspectFill;
        _big.clipsToBounds = YES;
        [_mosaic addSubview:_big];

        _nameLabel = [UILabel new];
        _nameLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
        [self.contentView addSubview:_nameLabel];
        _detailLabel = [UILabel new];
        _detailLabel.font = [UIFont systemFontOfSize:12];
        _detailLabel.textColor = UIColor.secondaryLabelColor;
        [self.contentView addSubview:_detailLabel];
        _datesLabel = [UILabel new];
        _datesLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightMedium];
        _datesLabel.textColor = UIColor.secondaryLabelColor;
        [self.contentView addSubview:_datesLabel];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = self.contentView.bounds.size.width;
    self.mosaic.frame = CGRectMake(0, 0, w, w);
    self.big.frame = self.mosaic.bounds;
    CGFloat h = (w - 2) / 2;
    for (int i = 0; i < 4; i++) self.quads[i].frame = CGRectMake((i % 2) * (h + 2), (i / 2) * (h + 2), h, h);
    self.nameLabel.frame = CGRectMake(2, w + 6, w - 4, 19);
    self.detailLabel.frame = CGRectMake(2, w + 25, w - 4, 16);
    self.datesLabel.frame = CGRectMake(2, w + 41, w - 4, 16);
}
- (void)prepareForReuse {
    [super prepareForReuse];
    for (UIImageView *iv in self.quads) { iv.image = nil; iv.accessibilityIdentifier = nil; iv.hidden = YES; }
    self.big.image = nil; self.big.accessibilityIdentifier = nil; self.big.hidden = YES;
    self.big.contentMode = UIViewContentModeScaleAspectFill;
    self.mosaic.backgroundColor = UIColor.tertiarySystemFillColor;
}
@end

// Long-press preview: a bigger look at what's in an album.
@interface SWAlbumPreviewController : UIViewController
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, copy) NSString *name;
@end
@implementation SWAlbumPreviewController
- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    CGFloat W = 300, gap = 2, side = (W - 2 * gap) / 3;
    UILabel *t = [[UILabel alloc] initWithFrame:CGRectMake(12, 8, W - 24, 24)];
    t.text = self.name;
    t.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    [self.view addSubview:t];
    NSUInteger rows = MAX(1, (self.assets.count + 2) / 3);
    for (NSUInteger i = 0; i < self.assets.count; i++) {
        UIImageView *iv = [[UIImageView alloc] initWithFrame:CGRectMake((i % 3) * (side + gap), 40 + (i / 3) * (side + gap), side, side)];
        iv.contentMode = UIViewContentModeScaleAspectFill;
        iv.clipsToBounds = YES;
        iv.backgroundColor = UIColor.tertiarySystemFillColor;
        [self.view addSubview:iv];
        SWLoadThumb(self.assets[i], iv, side);
    }
    self.preferredContentSize = CGSizeMake(W, 40 + rows * (side + gap) - gap);
}
@end

@interface SWAlbumPickerViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate, UISearchResultsUpdating, UIAdaptivePresentationControllerDelegate>
@property (nonatomic, copy) void (^done)(NSString *album);
@property (nonatomic, weak) UIViewController *presenter;
@property (nonatomic, strong) NSArray<NSDictionary *> *entries, *shown;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic) BOOL finished;
+ (void)presentFrom:(UIViewController *)vc title:(NSString *)title done:(void (^)(NSString *album))done;
@end

@implementation SWAlbumPickerViewController

+ (void)presentFrom:(UIViewController *)vc title:(NSString *)title done:(void (^)(NSString *))done {
    SWAlbumPickerViewController *p = [SWAlbumPickerViewController new];
    p.title = title;
    p.done = done;
    p.presenter = vc;
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:p];
    nav.modalPresentationStyle = UIModalPresentationPageSheet;
    nav.presentationController.delegate = p;
    [vc presentViewController:nav animated:YES completion:nil];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel target:self action:@selector(cancel)];
    UISearchController *sc = [[UISearchController alloc] initWithSearchResultsController:nil];
    sc.searchResultsUpdater = self;
    sc.obscuresBackgroundDuringPresentation = NO;
    sc.searchBar.placeholder = @"Search albums";
    self.navigationItem.searchController = sc;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 14;
    self.layout.minimumLineSpacing = 18;
    self.layout.sectionInset = UIEdgeInsetsMake(12, 16, 24, 16);
    self.collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:self.layout];
    self.collectionView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.keyboardDismissMode = UIScrollViewKeyboardDismissModeOnDrag;
    [self.collectionView registerClass:SWAlbumTile.class forCellWithReuseIdentifier:@"a"];
    [self.view addSubview:self.collectionView];

    // Build the list off the main thread (counts and previews for every album).
    NSArray<NSString *> *names = SWStore.shared.albumChoices;
    NSDictionary *waiting = [SWStore.shared.albums copy];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray *entries = [NSMutableArray array];
        [entries addObject:@{@"key": SWNewAlbumKey, @"name": @"New Album", @"detail": @"Name a new shared album"}];
        for (NSString *name in names) {
            NSUInteger total = 0;
            NSArray *peek = SWAlbumPeek(name, 9, &total);
            NSUInteger w = [waiting[name] count];
            NSString *detail = total ? SWPlural(total, @"item") : @"Not in Photos yet";
            if (w) detail = [detail stringByAppendingFormat:@" · %@ waiting", SWFormatCount(w)];
            NSDictionary *dates = SWAlbumDates(name);
            NSString *range = SWDateRange(dates[@"first"], dates[@"last"]);
            [entries addObject:@{@"key": name, @"name": name, @"detail": detail, @"peek": peek,
                                 @"dates": range.length ? [@"📅 " stringByAppendingString:range] : @""}];
        }
        NSUInteger hw = [waiting[SWHiddenKey] count];
        [entries addObject:@{@"key": SWHiddenKey, @"name": @"Hidden",
                             @"detail": hw ? [NSString stringWithFormat:@"%@ waiting", SWFormatCount(hw)] : @"Hide from your library"}];
        dispatch_async(dispatch_get_main_queue(), ^{
            self.entries = entries;
            self.shown = entries;
            [self.collectionView reloadData];
        });
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width - 32;
    if (w <= 0) return;
    NSInteger cols = w > 560 ? 4 : (w > 380 ? 3 : 2);
    CGFloat side = floor((w - 14 * (cols - 1)) / cols);
    CGSize size = CGSizeMake(side, side + 60);
    if (!CGSizeEqualToSize(self.layout.itemSize, size)) self.layout.itemSize = size;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)sc {
    NSString *q = [sc.searchBar.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    if (!q.length) { self.shown = self.entries; }
    else {
        self.shown = [self.entries filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSDictionary *e, NSDictionary *b) {
            return [e[@"name"] rangeOfString:q options:NSCaseInsensitiveSearch | NSDiacriticInsensitiveSearch].location != NSNotFound;
        }]];
    }
    [self.collectionView reloadData];
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return self.shown.count; }

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWAlbumTile *cell = [cv dequeueReusableCellWithReuseIdentifier:@"a" forIndexPath:ip];
    [cell prepareForReuse];
    NSDictionary *e = self.shown[ip.item];
    cell.nameLabel.text = e[@"name"];
    cell.detailLabel.text = e[@"detail"];
    cell.datesLabel.text = e[@"dates"];
    NSString *key = e[@"key"];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:34 weight:UIImageSymbolWeightSemibold];
    if ([key isEqualToString:SWNewAlbumKey] || [key isEqualToString:SWHiddenKey]) {
        BOOL isNew = [key isEqualToString:SWNewAlbumKey];
        cell.big.hidden = NO;
        cell.big.contentMode = UIViewContentModeCenter;
        cell.big.tintColor = isNew ? UIColor.systemBlueColor : UIColor.whiteColor;
        cell.big.image = [UIImage systemImageNamed:isNew ? @"plus" : @"eye.slash.fill" withConfiguration:cfg];
        cell.mosaic.backgroundColor = isNew ? UIColor.tertiarySystemFillColor : UIColor.systemGray2Color;
        return cell;
    }
    NSArray<PHAsset *> *peek = e[@"peek"];
    CGFloat side = self.layout.itemSize.width;
    if (peek.count >= 4) {
        for (int i = 0; i < 4; i++) { cell.quads[i].hidden = NO; SWLoadThumb(peek[i], cell.quads[i], side / 2); }
    } else if (peek.count > 0) {
        cell.big.hidden = NO;
        SWLoadThumb(peek[0], cell.big, side);
    } else {
        cell.big.hidden = NO;
        cell.big.contentMode = UIViewContentModeCenter;
        cell.big.tintColor = UIColor.systemBlueColor;
        cell.big.image = [UIImage systemImageNamed:@"person.2.fill" withConfiguration:cfg];
    }
    return cell;
}

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)cv contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    NSDictionary *e = self.shown[ip.item];
    NSArray *peek = e[@"peek"];
    if (!peek.count) return nil;
    __weak typeof(self) w = self;
    NSString *key = e[@"key"];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:^UIViewController *{
        SWAlbumPreviewController *pv = [SWAlbumPreviewController new];
        pv.assets = peek;
        pv.name = e[@"name"];
        return pv;
    } actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        UIAction *pick = [UIAction actionWithTitle:[NSString stringWithFormat:@"Choose “%@”", e[@"name"]]
                                             image:[UIImage systemImageNamed:@"checkmark.circle"] identifier:nil handler:^(UIAction *x) {
            [w finish:key];
        }];
        UIAction *browse = [UIAction actionWithTitle:@"Browse all photos" image:[UIImage systemImageNamed:@"square.grid.3x3"]
                                          identifier:nil handler:^(UIAction *x) {
            SWAlbumBrowserViewController *b = [SWAlbumBrowserViewController new];
            b.album = key;
            b.onChoose = ^{ [w finish:key]; };
            [w.navigationController pushViewController:b animated:YES];
        }];
        return [UIMenu menuWithTitle:@"" children:@[pick, browse]];
    }];
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    [self finish:self.shown[ip.item][@"key"]];
}

- (void)finish:(NSString *)key {
    if (self.finished) return;
    self.finished = YES;
    void (^done)(NSString *) = self.done;
    UIViewController *presenter = self.presenter;
    [self.navigationController.presentingViewController dismissViewControllerAnimated:YES completion:^{
        if ([key isEqualToString:SWNewAlbumKey]) {
            if (presenter) [SWSharedPoster newAlbumFrom:presenter done:done]; else done(nil);
        } else {
            done(key);
        }
    }];
}

- (void)cancel { [self finish:nil]; }

- (void)presentationControllerDidDismiss:(UIPresentationController *)pc {
    if (self.finished) return;
    self.finished = YES;
    if (self.done) self.done(nil);
}
@end

@implementation SWSharedPoster

static PHAssetResource *SWPrimaryResource(PHAsset *a) {
    NSArray<PHAssetResource *> *rs = [PHAssetResource assetResourcesForAsset:a];
    BOOL video = a.mediaType == PHAssetMediaTypeVideo;
    PHAssetResourceType edited = video ? PHAssetResourceTypeFullSizeVideo : PHAssetResourceTypeFullSizePhoto;
    PHAssetResourceType original = video ? PHAssetResourceTypeVideo : PHAssetResourceTypePhoto;
    for (PHAssetResource *r in rs) if (r.type == edited) return r;
    for (PHAssetResource *r in rs) if (r.type == original) return r;
    return rs.firstObject;
}

// Deletes assets from the library (iOS shows its own confirmation). Calls back on the main
// queue with whether it happened and roughly how many bytes were freed.
static void SWDeleteFromLibrary(NSArray<PHAsset *> *assets, void (^done)(BOOL ok, long long bytes)) {
    if (!assets.count) { done(NO, 0); return; }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        long long bytes = 0;
        for (PHAsset *a in assets) {
            for (PHAssetResource *res in [PHAssetResource assetResourcesForAsset:a]) {
                @try {
                    id v = [res valueForKey:@"fileSize"];
                    if ([v respondsToSelector:@selector(longLongValue)]) bytes += [v longLongValue];
                } @catch (__unused NSException *e) {}
            }
        }
        [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
            [PHAssetChangeRequest deleteAssets:assets];
        } completionHandler:^(BOOL ok, NSError *err) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (ok) {
                    SWStore *s = SWStore.shared;
                    for (PHAsset *a in assets) {
                        [s.trash removeObject:a.localIdentifier];
                        [s.kept removeObject:a.localIdentifier];
                        [s unqueue:a.localIdentifier];
                        [s forgetPosted:a.localIdentifier];
                    }
                    s.freedBytes += bytes;
                    [s bump:@"deleted" by:assets.count];
                    if (assets.count) [s bump:@"deletedVideos" by:[[assets filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PHAsset *a, NSDictionary *b) { return a.mediaType == PHAssetMediaTypeVideo; }]] count]];
                    [s save];
                }
                done(ok, bytes);
            });
        }];
    });
}

// Everything Photos holds for the shared album with this name (empty if it doesn't exist yet).
static NSArray<PHAsset *> *SWSharedAlbumAssets(NSString *album) {
    NSArray<PHAssetCollection *> *cols = SWCollectionsNamed(album);
    NSMutableDictionary *box = SWAlbumBox();
    @synchronized (box) { NSArray *hit = box[@"assets"][album]; if (hit) return hit; }
    NSMutableArray<PHAsset *> *out = [NSMutableArray array];
    for (PHAssetCollection *c in cols)
        [[PHAsset fetchAssetsInAssetCollection:c options:nil] enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger j, BOOL *st) {
            [out addObject:a];
        }];
    @synchronized (box) { box[@"assets"][album] = out; }
    return out;
}

static NSSet<NSString *> *SWIDs(NSArray<PHAsset *> *assets) {
    NSMutableSet *s = [NSMutableSet set];
    for (PHAsset *a in assets) [s addObject:a.localIdentifier];
    return s;
}

// After a post, watch the shared album (up to ~2 minutes while the app is open) and remember
// which new items showed up, as proof the batch made it.
static void SWRecordBatchArrival(NSString *batch, NSString *album, NSSet<NSString *> *before, NSUInteger expected, NSInteger triesLeft) {
    NSSet<NSString *> *now = SWIDs(SWSharedAlbumAssets(album));
    NSMutableSet<NSString *> *added = [now mutableCopy];
    [added minusSet:before];
    if (added.count >= expected) {
        NSMutableDictionary *b = SWStore.shared.batches[batch];
        if (b) { b[@"albumAssets"] = added.allObjects; [SWStore.shared save]; }
        return;
    }
    if (triesLeft <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), dispatch_get_main_queue(), ^{
        SWRecordBatchArrival(batch, album, before, expected, triesLeft - 1);
    });
}

// Which of these posted photos can be found in the shared album they were posted to.
// Proof is either the album items recorded right after posting (still there), or a copy in
// the album with the same capture time and shape. Runs off the main thread.
static NSSet<NSString *> *SWVerifyPosted(NSArray<PHAsset *> *photos, NSDictionary<NSString *, NSString *> *postedTo,
                                         NSDictionary<NSString *, NSDictionary *> *batches) {
    NSMutableSet<NSString *> *ok = [NSMutableSet set];
    NSMutableDictionary<NSString *, NSArray<PHAsset *> *> *albumCache = [NSMutableDictionary dictionary];
    for (PHAsset *p in photos) {
        NSDictionary *batch = batches[postedTo[p.localIdentifier]];
        NSString *album = batch[@"album"];
        if (!album) continue;
        if (!albumCache[album]) albumCache[album] = SWSharedAlbumAssets(album);
        NSArray<PHAsset *> *inAlbum = albumCache[album];

        NSArray *proof = batch[@"albumAssets"];
        if (proof.count && proof.count >= [batch[@"photos"] count]) {
            NSSet *have = SWIDs(inAlbum);
            BOOL allThere = YES;
            for (NSString *ident in proof) if (![have containsObject:ident]) { allThere = NO; break; }
            if (allThere) { [ok addObject:p.localIdentifier]; continue; }
        }
        double ratio = p.pixelHeight ? (double)p.pixelWidth / p.pixelHeight : 0;
        for (PHAsset *a in inAlbum) {
            if (a.mediaType != p.mediaType || !a.creationDate || !p.creationDate) continue;
            if (fabs([a.creationDate timeIntervalSinceDate:p.creationDate]) > 2) continue;
            double r2 = a.pixelHeight ? (double)a.pixelWidth / a.pixelHeight : 0;
            if (ratio > 0 && r2 > 0 && fabs(r2 - ratio) / ratio > 0.03) continue;
            [ok addObject:p.localIdentifier];
            break;
        }
    }
    return ok;
}

// A copy of this photo already in a shared album: same kind, taken within 2 seconds, same shape.
static PHAsset *SWCopyInAlbum(PHAsset *p, NSArray<PHAsset *> *inAlbum) {
    if (!p.creationDate) return nil;
    double ratio = p.pixelHeight ? (double)p.pixelWidth / p.pixelHeight : 0;
    for (PHAsset *a in inAlbum) {
        if ([a.localIdentifier isEqualToString:p.localIdentifier]) continue;
        if (a.mediaType != p.mediaType || !a.creationDate) continue;
        if (fabs([a.creationDate timeIntervalSinceDate:p.creationDate]) > 2) continue;
        double r2 = a.pixelHeight ? (double)a.pixelWidth / a.pixelHeight : 0;
        if (ratio > 0 && r2 > 0 && fabs(r2 - ratio) / ratio > 0.03) continue;
        return a;
    }
    return nil;
}

static void SWAnchor(UIAlertController *ac, UIViewController *vc, UIView *source) {
    ac.popoverPresentationController.sourceView = source ?: vc.view;
    ac.popoverPresentationController.sourceRect = source ? source.bounds : CGRectMake(CGRectGetMidX(vc.view.bounds), 80, 1, 1);
}

+ (void)newAlbumFrom:(UIViewController *)vc done:(void (^)(NSString *))done {
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Shared Album name"
        message:@"Use the same name as the album in Photos, so you know where to post them." preferredStyle:UIAlertControllerStyleAlert];
    [ac addTextFieldWithConfigurationHandler:^(UITextField *f) {
        f.placeholder = @"e.g. Family";
        f.autocapitalizationType = UITextAutocapitalizationTypeWords;
        f.returnKeyType = UIReturnKeyDone;
    }];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) { done(nil); }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Use" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        NSString *name = [ac.textFields.firstObject.text stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        done(name.length ? name : nil);
    }]];
    [vc presentViewController:ac animated:YES completion:nil];
}

+ (void)pickAlbumFrom:(UIViewController *)vc source:(UIView *)source title:(NSString *)title done:(void (^)(NSString *))done {
    [SWAlbumPickerViewController presentFrom:vc title:title done:done];
}

+ (void)hideQueuedFrom:(UIViewController *)vc done:(dispatch_block_t)done {
    NSArray<NSString *> *ids = SWStore.shared.albums[SWHiddenKey].array;
    if (!ids.count) return;
    PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
    NSMutableArray<PHAsset *> *assets = [NSMutableArray array];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { [assets addObject:a]; }];
    [PHPhotoLibrary.sharedPhotoLibrary performChanges:^{
        for (PHAsset *a in assets) [PHAssetChangeRequest changeRequestForAsset:a].hidden = YES;
    } completionHandler:^(BOOL ok, NSError *err) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (ok) {
                SWStore *s = SWStore.shared;
                for (NSString *ident in ids) { [s unqueue:ident]; [s.kept addObject:ident]; }
                [s bump:@"hidden" by:assets.count];
                [s save];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:[@"Hid " stringByAppendingString:SWPlural(assets.count, @"item")]
                    message:@"Find them in Photos → Albums → Hidden." preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [vc presentViewController:ac animated:YES completion:nil];
            }
            if (done) done();
        });
    }];
}

+ (void)postFrom:(UIViewController *)vc source:(UIView *)source done:(dispatch_block_t)done {
    NSArray<NSString *> *albums = SWStore.shared.queuedAlbums;
    if (albums.count == 0) return;
    if (albums.count == 1) { [self postAlbum:albums[0] from:vc source:source done:done]; return; }
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Post to which album?"
        message:@"Each album gets its own share sheet." preferredStyle:UIAlertControllerStyleActionSheet];
    for (NSString *name in albums) {
        NSString *t = [NSString stringWithFormat:@"%@  ·  %@", name, SWFormatCount(SWStore.shared.albums[name].count)];
        [ac addAction:[UIAlertAction actionWithTitle:t style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            [self postAlbum:name from:vc source:source done:done];
        }]];
    }
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    SWAnchor(ac, vc, source);
    [vc presentViewController:ac animated:YES completion:nil];
}

+ (void)postAlbum:(NSString *)album from:(UIViewController *)vc source:(UIView *)source done:(dispatch_block_t)done {
    NSArray<NSString *> *ids = SWStore.shared.albums[album].array;
    if (!ids.count) return;
    UIAlertController *wait = [UIAlertController alertControllerWithTitle:
        [NSString stringWithFormat:@"Getting %@ ready…", SWPlural(ids.count, @"item")]
        message:[NSString stringWithFormat:@"In the share sheet, tap Add to Shared Album and pick “%@”.", album]
        preferredStyle:UIAlertControllerStyleAlert];
    [vc presentViewController:wait animated:YES completion:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            NSFileManager *fm = NSFileManager.defaultManager;
            NSURL *dir = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:@"share"] isDirectory:YES];
            [fm removeItemAtURL:dir error:nil];
            [fm createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];

            PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
            NSMutableDictionary<NSString *, PHAsset *> *byID = [NSMutableDictionary dictionary];
            [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { byID[a.localIdentifier] = a; }];

            NSMutableArray<NSURL *> *urls = [NSMutableArray array];
            NSMutableArray<NSString *> *okIDs = [NSMutableArray array];
            NSMutableArray<NSString *> *goneIDs = [NSMutableArray array];
            dispatch_group_t g = dispatch_group_create();
            [ids enumerateObjectsUsingBlock:^(NSString *ident, NSUInteger i, BOOL *stop) {
                PHAsset *a = byID[ident];
                PHAssetResource *res = a ? SWPrimaryResource(a) : nil;
                if (!res) { [goneIDs addObject:ident]; return; }
                NSURL *u = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%05lu-%@", (unsigned long)i, res.originalFilename]];
                PHAssetResourceRequestOptions *ro = [PHAssetResourceRequestOptions new];
                ro.networkAccessAllowed = YES; // iCloud originals
                dispatch_group_enter(g);
                [PHAssetResourceManager.defaultManager writeDataForAssetResource:res toFile:u options:ro completionHandler:^(NSError *err) {
                    @synchronized (urls) {
                        if (!err) { [urls addObject:u]; [okIDs addObject:ident]; }
                    }
                    dispatch_group_leave(g);
                }];
            }];
            dispatch_group_notify(g, dispatch_get_main_queue(), ^{
                SWStore *s = SWStore.shared;
                for (NSString *ident in goneIDs) [s unqueue:ident];
                [s save];
                [urls sortUsingComparator:^NSComparisonResult(NSURL *x, NSURL *y) { return [x.lastPathComponent compare:y.lastPathComponent]; }];
                [wait dismissViewControllerAnimated:YES completion:^{
                    if (!urls.count) {
                        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Couldn't get those photos"
                            message:@"Check your connection if they're stored in iCloud, then try again." preferredStyle:UIAlertControllerStyleAlert];
                        [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                        [vc presentViewController:ac animated:YES completion:nil];
                        if (done) done();
                        return;
                    }
                    NSSet<NSString *> *albumBefore = SWIDs(SWSharedAlbumAssets(album));
                    UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
                    av.popoverPresentationController.sourceView = source ?: vc.view;
                    av.popoverPresentationController.sourceRect = source ? source.bounds : CGRectMake(CGRectGetMidX(vc.view.bounds), 80, 1, 1);
                    av.completionWithItemsHandler = ^(UIActivityType type, BOOL completed, NSArray *items, NSError *e) {
                        [fm removeItemAtURL:dir error:nil];
                        if (!completed) { if (done) done(); return; }
                        // Posted: they leave the album's queue and wait in Review with the left
                        // swipes. Review only deletes them once they're found in the album.
                        void (^markPosted)(void) = ^{
                            SWStore *st = SWStore.shared;
                            NSString *batch = NSUUID.UUID.UUIDString;
                            st.batches[batch] = [@{@"album": album, @"photos": okIDs, @"albumAssets": @[], @"at": [NSDate date]} mutableCopy];
                            for (NSString *ident in okIDs) {
                                [st unqueue:ident];
                                [st.kept removeObject:ident];
                                [st.trash addObject:ident];
                                st.postedTo[ident] = batch;
                            }
                            [st bump:@"posted" by:okIDs.count];
                            [st bumpAlbum:album by:okIDs.count];
                            [st save];
                            SWRecordBatchArrival(batch, album, albumBefore, okIDs.count, 60);
                            if (done) done();
                        };
                        NSString *t = type ?: @"";
                        BOOL sharedAlbum = [t rangeOfString:@"StreamShare"].location != NSNotFound
                                        || [t rangeOfString:@"SharedAlbum"].location != NSNotFound;
                        if (sharedAlbum) { markPosted(); return; }
                        // Finished with some other option (Save to Files, AirDrop, …): ask.
                        UIAlertController *ask = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Posted to “%@”?", album]
                            message:@"That didn't look like Add to Shared Album."
                            preferredStyle:UIAlertControllerStyleAlert];
                        [ask addAction:[UIAlertAction actionWithTitle:@"No, keep them queued" style:UIAlertActionStyleCancel handler:^(UIAlertAction *x) {
                            if (done) done();
                        }]];
                        [ask addAction:[UIAlertAction actionWithTitle:@"Yes, they're posted" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                            markPosted();
                        }]];
                        [vc presentViewController:ask animated:YES completion:nil];
                    };
                    [vc presentViewController:av animated:YES completion:nil];
                }];
            });
        });
    }];
}
@end

#pragma mark - Duplicate finder

static uint64_t SWDHash(UIImage *img, BOOL *ok) {
    *ok = NO;
    CGImageRef cg = img.CGImage;
    if (!cg) return 0;
    uint8_t px[9 * 8];
    CGColorSpaceRef gray = CGColorSpaceCreateDeviceGray();
    CGContextRef ctx = CGBitmapContextCreate(px, 9, 8, 8, 9, gray, (CGBitmapInfo)kCGImageAlphaNone);
    CGColorSpaceRelease(gray);
    if (!ctx) return 0;
    CGContextSetInterpolationQuality(ctx, kCGInterpolationMedium);
    CGContextDrawImage(ctx, CGRectMake(0, 0, 9, 8), cg);
    CGContextRelease(ctx);
    uint64_t h = 0;
    for (int y = 0; y < 8; y++)
        for (int x = 0; x < 8; x++) { h <<= 1; if (px[y * 9 + x] > px[y * 9 + x + 1]) h |= 1; }
    *ok = YES;
    return h;
}

static NSURL *SWHashCacheURL(void) {
    NSURL *dir = [NSFileManager.defaultManager URLsForDirectory:NSApplicationSupportDirectory inDomains:NSUserDomainMask].firstObject;
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return [dir URLByAppendingPathComponent:@"hashes.plist"];
}

// Groups of near-identical photos (bursts, re-saves, screenshots of the same thing) taken
// within a minute of each other. Returns @{queue, captions}.
static NSDictionary *SWFindDuplicates(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
    NSMutableDictionary<NSString *, NSNumber *> *cache =
        [[NSDictionary dictionaryWithContentsOfURL:SWHashCacheURL()] mutableCopy] ?: [NSMutableDictionary dictionary];
    PHFetchResult<PHAsset *> *r = SWFetch(YES, [NSPredicate predicateWithFormat:@"mediaType == %d", PHAssetMediaTypeImage]);
    NSMutableArray<PHAsset *> *imgs = [NSMutableArray arrayWithCapacity:r.count];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        if (a.creationDate && ![trash containsObject:a.localIdentifier]) [imgs addObject:a];
    }];
    NSUInteger n = imgs.count;
    NSMutableArray<NSNumber *> *parent = [NSMutableArray arrayWithCapacity:n];
    for (NSUInteger i = 0; i < n; i++) [parent addObject:@(i)];
    NSUInteger (^find)(NSUInteger) = ^NSUInteger(NSUInteger x) {
        while (parent[x].unsignedIntegerValue != x) {
            parent[x] = parent[parent[x].unsignedIntegerValue];
            x = parent[x].unsignedIntegerValue;
        }
        return x;
    };

    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.synchronous = YES;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeFastFormat;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    o.networkAccessAllowed = NO;
    __block NSUInteger computed = 0;
    NSNumber *(^hashOf)(PHAsset *) = ^NSNumber *(PHAsset *a) {
        NSNumber *h = cache[a.localIdentifier];
        if (h) return h.longLongValue == -1 ? nil : h;
        __block UIImage *img = nil;
        [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(64, 64)
            contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *res, NSDictionary *info) { img = res; }];
        BOOL ok = NO;
        uint64_t v = SWDHash(img, &ok);
        // Store as a signed 63-bit-safe number; -1 marks "couldn't hash" (only a real hash can be >= 0 here).
        NSNumber *val = ok ? @((long long)(v >> 1)) : @(-1);
        cache[a.localIdentifier] = val;
        computed++;
        return ok ? val : nil;
    };

    for (NSUInteger i = 0; i < n; i++) {
        if (i % 200 == 0) progress([NSString stringWithFormat:@"Looking for duplicates… %d%%", (int)(100.0 * i / MAX(n, 1))]);
        @autoreleasepool {
            PHAsset *a = imgs[i];
            BOOL aWide = a.pixelWidth >= a.pixelHeight;
            for (NSUInteger j = i + 1; j < n && j <= i + 10; j++) {
                PHAsset *b = imgs[j];
                if ([b.creationDate timeIntervalSinceDate:a.creationDate] > 60) break;
                if ((b.pixelWidth >= b.pixelHeight) != aWide) continue;
                NSNumber *ha = hashOf(a), *hb = hashOf(b);
                if (!ha || !hb) continue;
                int dist = __builtin_popcountll((uint64_t)(ha.longLongValue ^ hb.longLongValue));
                if (dist <= 6) { // 63-bit hash; ~10% difference or less
                    NSUInteger ra = find(i), rb = find(j);
                    if (ra != rb) parent[rb] = @(ra);
                }
            }
        }
    }
    if (computed) [cache writeToURL:SWHashCacheURL() atomically:YES];

    NSMutableDictionary<NSNumber *, NSMutableArray<PHAsset *> *> *groups = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < n; i++) {
        NSNumber *root = @(find(i));
        if (!groups[root]) groups[root] = [NSMutableArray array];
        [groups[root] addObject:imgs[i]];
    }
    NSMutableArray<NSArray<PHAsset *> *> *list = [NSMutableArray array];
    for (NSMutableArray<PHAsset *> *g in groups.allValues) {
        if (g.count < 2) continue;
        BOOL allKept = YES;
        for (PHAsset *a in g) if (![kept containsObject:a.localIdentifier]) { allKept = NO; break; }
        if (!allKept) [list addObject:g];
    }
    [list sortUsingComparator:^NSComparisonResult(NSArray<PHAsset *> *x, NSArray<PHAsset *> *y) {
        return [y.lastObject.creationDate compare:x.lastObject.creationDate]; // newest group first
    }];
    NSMutableArray<PHAsset *> *queue = [NSMutableArray array];
    NSMutableDictionary<NSString *, NSString *> *captions = [NSMutableDictionary dictionary];
    for (NSArray<PHAsset *> *g in list) {
        [g enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
            [queue addObject:a];
            captions[a.localIdentifier] = [NSString stringWithFormat:@"Similar %lu of %lu", (unsigned long)i + 1, (unsigned long)g.count];
        }];
    }
    return @{@"queue": queue, @"captions": captions, @"groups": @(list.count), @"groupList": list};
}


#pragma mark - Is it already in a shared album? (by date, or by how it looks)

// Shared album copies are smaller re-saved files, so they're matched by a tiny fingerprint of
// how the picture looks (the same one the duplicate finder uses), not by the file.
static dispatch_queue_t SWHashQueue(void) {
    static dispatch_queue_t q;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ q = dispatch_queue_create("sweep.albumhash", DISPATCH_QUEUE_SERIAL); });
    return q;
}
static NSURL *SWAlbumHashURL(void) {
    return [[SWHashCacheURL() URLByDeletingLastPathComponent] URLByAppendingPathComponent:@"albumhashes.plist"];
}
static NSMutableDictionary<NSString *, NSNumber *> *SWAlbumHashCache(void) { // only touch on SWHashQueue
    static NSMutableDictionary *c;
    if (!c) c = [[NSDictionary dictionaryWithContentsOfURL:SWAlbumHashURL()] mutableCopy] ?: [NSMutableDictionary dictionary];
    return c;
}
static NSMutableDictionary<NSString *, NSArray *> *SWAlbumIndexes(void) { // album -> [{id, h, t, r}], SWHashQueue only
    static NSMutableDictionary *d;
    if (!d) d = [NSMutableDictionary dictionary];
    return d;
}

static NSNumber *SWHashAsset(PHAsset *a) {
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.synchronous = YES;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeFastFormat;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    o.networkAccessAllowed = YES;
    __block UIImage *img = nil;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(64, 64)
        contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *res, NSDictionary *info) { img = res; }];
    BOOL ok = NO;
    uint64_t v = SWDHash(img, &ok);
    return ok ? @((long long)(v >> 1)) : @(-1);
}

static NSMutableDictionary<NSString *, NSNumber *> *SWReadyCounts(void) { // album -> asset count when indexed; @synchronized
    static NSMutableDictionary *d;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ d = [NSMutableDictionary dictionary]; });
    return d;
}
static BOOL SWAlbumIndexReady(NSString *album, NSUInteger count) {
    NSMutableDictionary *d = SWReadyCounts();
    @synchronized (d) { return d[album] && [d[album] unsignedIntegerValue] == count; }
}
static volatile BOOL SWUserCheckWaiting = NO; // background warming steps aside when you're waiting

// Fingerprints for everything in a shared album; cached on disk, so slow only the first time.
static NSArray<NSDictionary *> *SWAlbumHashesW(NSString *album, BOOL warming) { // SWHashQueue only
    NSArray<PHAsset *> *assets = SWSharedAlbumAssets(album);
    if (SWAlbumIndexReady(album, assets.count)) return SWAlbumIndexes()[album];
    NSMutableDictionary *cache = SWAlbumHashCache();
    NSMutableArray *idx = [NSMutableArray arrayWithCapacity:assets.count];
    BOOL dirty = NO;
    for (PHAsset *a in assets) {
        if (warming && SWUserCheckWaiting) { if (dirty) [cache writeToURL:SWAlbumHashURL() atomically:YES]; return nil; }
        @autoreleasepool {
            NSNumber *h = cache[a.localIdentifier];
            if (!h || h.longLongValue < 0) { // a failed one gets another try (it may have downloaded since)
                h = SWHashAsset(a);
                if (h.longLongValue >= 0) { cache[a.localIdentifier] = h; dirty = YES; }
            }
            if (h.longLongValue < 0) continue;
            double r = a.pixelHeight ? (double)a.pixelWidth / a.pixelHeight : 0;
            [idx addObject:@{@"id": a.localIdentifier, @"h": h, @"t": @(a.mediaType), @"r": @(r)}];
        }
    }
    if (dirty) [cache writeToURL:SWAlbumHashURL() atomically:YES];
    SWAlbumIndexes()[album] = idx;
    NSMutableDictionary *ready = SWReadyCounts();
    @synchronized (ready) { ready[album] = @(assets.count); }
    return idx;
}
static NSArray<NSDictionary *> *SWAlbumHashes(NSString *album) { return SWAlbumHashesW(album, NO); }

// The closest-looking item in the album, if it's the same picture or a similar version of it
// (another shot from the same moment, an edit, a crop). Deliberately loose: you decide on the compare sheet.
static PHAsset *SWLooksLikeIn(PHAsset *p, NSString *album) { // SWHashQueue only
    NSNumber *ph = SWHashAsset(p);
    if (ph.longLongValue < 0) return nil;
    double ratio = p.pixelHeight ? (double)p.pixelWidth / p.pixelHeight : 0;
    NSString *best = nil;
    int bestDist = 64;
    for (NSDictionary *e in SWAlbumHashes(album)) {
        if ([e[@"t"] integerValue] != p.mediaType) continue;
        double r = [e[@"r"] doubleValue];
        if (ratio > 0 && r > 0 && fabs(r - ratio) / ratio > 0.12) continue; // allow light crops
        int d = __builtin_popcountll((uint64_t)(ph.longLongValue ^ [e[@"h"] longLongValue]));
        if (d < bestDist) { bestDist = d; best = e[@"id"]; }
    }
    if (!best || bestDist > 12) return nil;
    return [PHAsset fetchAssetsWithLocalIdentifiers:@[best] options:nil].firstObject;
}

// Looks for this photo in a shared album: first the same capture moment, then the same look.
// Calls back on the main queue. exact = same moment; otherwise it just looks the same.
static void SWFindCopy(PHAsset *p, NSString *album, void (^done)(PHAsset *copy, BOOL exact)) {
    if (!p || [album isEqualToString:SWHiddenKey]) { done(nil, NO); return; }
    SWUserCheckWaiting = YES;
    dispatch_async(SWHashQueue(), ^{
        SWUserCheckWaiting = NO;
        PHAsset *exact = SWCopyInAlbum(p, SWSharedAlbumAssets(album));
        PHAsset *look = exact ? nil : SWLooksLikeIn(p, album);
        dispatch_async(dispatch_get_main_queue(), ^{ done(exact ?: look, exact != nil); });
    });
}

// Is checking this album going to be quick (fingerprints already made)?
static BOOL SWAlbumCheckIsQuick(NSString *album) {
    return SWAlbumIndexReady(album, SWSharedAlbumAssets(album).count);
}

// Fingerprints the albums you use most in the background, so checks are instant later.
static void SWWarmAlbums(NSArray<NSString *> *albums) {
    for (NSString *album in albums) {
        if ([album isEqualToString:SWHiddenKey]) continue;
        dispatch_async(SWHashQueue(), ^{ @autoreleasepool { SWAlbumHashesW(album, YES); } });
    }
}

#pragma mark - "Already in this album?" sheet

@interface SWCopyCompareViewController : UIViewController
@property (nonatomic, strong) PHAsset *mine, *theirs;
@property (nonatomic, copy) NSString *album;
@property (nonatomic) BOOL exact;
@property (nonatomic, copy) void (^choice)(NSInteger which); // 0 cancel, 1 add anyway, 2 delete instead
@property (nonatomic) BOOL answered;
@end

@implementation SWCopyCompareViewController
- (UIView *)side:(PHAsset *)a title:(NSString *)title {
    UIImageView *iv = [UIImageView new];
    iv.contentMode = UIViewContentModeScaleAspectFit;
    iv.backgroundColor = UIColor.blackColor;
    iv.layer.cornerRadius = 12;
    iv.clipsToBounds = YES;
    CGFloat px = 400 * UIScreen.mainScreen.scale;
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(px, px) contentMode:PHImageContentModeAspectFit options:o
        resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if (img) iv.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateStyle = NSDateFormatterMediumStyle; df.timeStyle = NSDateFormatterShortStyle; }
    UILabel *t = [UILabel new];
    t.text = title;
    t.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
    t.textAlignment = NSTextAlignmentCenter;
    UILabel *d = [UILabel new];
    d.text = a.creationDate ? [df stringFromDate:a.creationDate] : @"No date";
    d.font = [UIFont systemFontOfSize:12];
    d.textColor = UIColor.secondaryLabelColor;
    d.textAlignment = NSTextAlignmentCenter;
    d.adjustsFontSizeToFitWidth = YES;
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[iv, t, d]];
    st.axis = UILayoutConstraintAxisVertical;
    st.spacing = 6;
    [iv.heightAnchor constraintEqualToConstant:230].active = YES;
    return st;
}

- (UIButton *)button:(NSString *)title color:(UIColor *)color filled:(BOOL)filled tag:(NSInteger)tag {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setTitle:title forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightSemibold];
    b.tag = tag;
    if (filled) { b.backgroundColor = color; b.tintColor = UIColor.whiteColor; }
    else { b.backgroundColor = UIColor.secondarySystemBackgroundColor; b.tintColor = color; }
    b.layer.cornerRadius = 14;
    [b.heightAnchor constraintEqualToConstant:50].active = YES;
    [b addTarget:self action:@selector(tapped:) forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    UILabel *title = [UILabel new];
    title.text = [NSString stringWithFormat:@"Already in “%@”?", SWAlbumName(self.album)];
    title.font = [UIFont systemFontOfSize:22 weight:UIFontWeightBold];
    title.textAlignment = NSTextAlignmentCenter;
    title.numberOfLines = 0;
    UILabel *sub = [UILabel new];
    sub.text = self.exact ? @"It has a copy of this photo, taken at the same moment."
                          : @"It has a photo that looks the same. Compare them:";
    sub.font = [UIFont systemFontOfSize:15];
    sub.textColor = UIColor.secondaryLabelColor;
    sub.textAlignment = NSTextAlignmentCenter;
    sub.numberOfLines = 0;
    UIStackView *pair = [[UIStackView alloc] initWithArrangedSubviews:@[[self side:self.mine title:@"This photo"], [self side:self.theirs title:@"In the album"]]];
    pair.distribution = UIStackViewDistributionFillEqually;
    pair.spacing = 12;
    UIStackView *all = [[UIStackView alloc] initWithArrangedSubviews:@[title, sub, pair,
        [self button:@"Delete this one instead" color:UIColor.systemRedColor filled:YES tag:2],
        [self button:@"Add anyway" color:UIColor.systemBlueColor filled:NO tag:1],
        [self button:@"Cancel" color:UIColor.labelColor filled:NO tag:0]]];
    all.axis = UILayoutConstraintAxisVertical;
    all.spacing = 12;
    [all setCustomSpacing:20 afterView:pair];
    all.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:all];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [all.topAnchor constraintEqualToAnchor:g.topAnchor constant:24],
        [all.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [all.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
    ]];
}

- (void)tapped:(UIButton *)b {
    if (self.answered) return;
    self.answered = YES;
    NSInteger which = b.tag;
    void (^choice)(NSInteger) = self.choice;
    [self dismissViewControllerAnimated:YES completion:^{ if (choice) choice(which); }];
}

- (void)viewDidDisappear:(BOOL)animated {
    [super viewDidDisappear:animated];
    if (!self.answered) { self.answered = YES; if (self.choice) self.choice(0); } // swiped away = cancel
}
@end

#pragma mark - Category

typedef NSDictionary *_Nonnull (^SWBuilder)(NSSet *kept, NSSet *trash, void (^progress)(NSString *));

@interface SWCategory : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *emptyText;
@property (nonatomic, copy) SWBuilder build;
@end
@implementation SWCategory
@end

#pragma mark - Media type labels

// What kind of item this is, as an SF Symbol and a short name.
static void SWTypeInfo(PHAsset *a, NSString **symbol, NSString **name) {
    PHAssetMediaSubtype st = a.mediaSubtypes;
    if (a.mediaType == PHAssetMediaTypeVideo) {
        if (st & PHAssetMediaSubtypeVideoHighFrameRate) { *symbol = @"slowmo"; *name = @"Slo-mo"; }
        else if (st & PHAssetMediaSubtypeVideoTimelapse) { *symbol = @"timelapse"; *name = @"Time-lapse"; }
        else { *symbol = @"video.fill"; *name = @"Video"; }
        *name = [NSString stringWithFormat:@"%@ · %@", *name, SWDuration(a.duration)];
        return;
    }
    if (a.playbackStyle == PHAssetPlaybackStyleImageAnimated) { *symbol = @"photo.on.rectangle"; *name = @"GIF"; }
    else if (st & PHAssetMediaSubtypePhotoLive) { *symbol = @"livephoto"; *name = @"Live"; }
    else if (st & PHAssetMediaSubtypePhotoScreenshot) { *symbol = @"camera.viewfinder"; *name = @"Screenshot"; }
    else if (st & PHAssetMediaSubtypePhotoDepthEffect) { *symbol = @"cube"; *name = @"Portrait"; }
    else if (st & PHAssetMediaSubtypePhotoPanorama) { *symbol = @"pano"; *name = @"Panorama"; }
    else { *symbol = @"photo"; *name = @"Photo"; }
}

static NSAttributedString *SWSymbolText(NSString *symbol, NSString *text, UIFont *font, UIColor *color) {
    NSMutableAttributedString *out = [NSMutableAttributedString new];
    UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithFont:font]];
    if (img) {
        NSTextAttachment *att = [NSTextAttachment new];
        att.image = [img imageWithTintColor:color renderingMode:UIImageRenderingModeAlwaysOriginal];
        [out appendAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
        if (text.length) [out appendAttributedString:[[NSAttributedString alloc] initWithString:@" "]];
    }
    if (text.length)
        [out appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:@{NSFontAttributeName: font, NSForegroundColorAttributeName: color}]];
    return out;
}

// Small corner badge for grid thumbnails: videos and Live Photos only.
static NSAttributedString *SWThumbBadge(PHAsset *a) {
    UIFont *f = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    if (a.mediaType == PHAssetMediaTypeVideo) return SWSymbolText(@"video.fill", SWDuration(a.duration), f, UIColor.whiteColor);
    if (a.mediaSubtypes & PHAssetMediaSubtypePhotoLive) return SWSymbolText(@"livephoto", @"", f, UIColor.whiteColor);
    return nil;
}

#pragma mark - Card

static BOOL SWMuted = YES; // videos start muted; tapping a video flips this for the session

// A short place name ("Brooklyn, NY" / "Paris, France") for a photo's location. Calls back on main.
static void SWPlaceFor(PHAsset *a, void (^done)(NSString *place)) {
    static NSCache<NSString *, NSString *> *cache;
    if (!cache) cache = [NSCache new];
    NSString *key = a.localIdentifier;
    NSString *hit = [cache objectForKey:key];
    if (hit) { done(hit); return; }
    CLLocation *loc = a.location;
    if (!loc) { done(nil); return; }
    CLGeocoder *geo = [CLGeocoder new];
    [geo reverseGeocodeLocation:loc completionHandler:^(NSArray<CLPlacemark *> *marks, NSError *err) {
        (void)geo; // keep it alive until it answers
        CLPlacemark *m = marks.firstObject;
        if (!m) { done(nil); return; }
        NSString *here = NSLocale.currentLocale.countryCode;
        NSString *town = m.locality ?: m.subAdministrativeArea ?: m.name;
        NSString *wider = [m.ISOcountryCode isEqualToString:here] ? m.administrativeArea : m.country;
        NSMutableArray *bits = [NSMutableArray array];
        if (town.length) [bits addObject:town];
        if (wider.length && ![wider isEqualToString:town]) [bits addObject:wider];
        NSString *place = [bits componentsJoinedByString:@", "];
        if (place.length) [cache setObject:place forKey:key];
        done(place);
    }];
}

@interface SWCardView : UIView <UIScrollViewDelegate>
@property (nonatomic, strong, nullable) PHAsset *asset;
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *infoLabel, *typeLabel;
@property (nonatomic, strong) UILabel *deleteStamp, *keepStamp, *shareStamp, *laterStamp;
@property (nonatomic, strong) UIButton *sendButton; // share sheet, top right
@property (nonatomic, strong) UIImageView *muteIcon;
@property (nonatomic, strong) UIView *mediaClip; // rounded container for the video / Live Photo
@property (nonatomic, strong) AVPlayerLayer *playerLayer;
@property (nonatomic, strong) AVQueuePlayer *player;
@property (nonatomic, strong) AVPlayerLooper *looper;
@property (nonatomic, strong) PHLivePhotoView *liveView;
@property (nonatomic) PHImageRequestID requestID, mediaRequestID;
@property (nonatomic) BOOL active, hinted, scrubbing, zoomed;
@property (nonatomic, strong) UIView *seekBar;
@property (nonatomic, strong) UISlider *seekSlider;
@property (nonatomic, strong) UILabel *seekTime;
@property (nonatomic, strong) id timeObserver;
@property (nonatomic) CGPoint zoomStart;
@property (nonatomic, strong) UIScrollView *zoomScroll;
@property (nonatomic, copy) void (^zoomBegan)(void);
@property (nonatomic, copy) void (^zoomEnded)(void);
@property (nonatomic, copy) void (^zoomSettled)(void);
- (void)resetZoom:(BOOL)animated;
- (void)showAsset:(nullable PHAsset *)asset caption:(nullable NSString *)caption;
- (void)setDrag:(CGPoint)d;
- (BOOL)handleTap; // video: mute/unmute; Live Photo: play it. NO when the tap wasn't used.
- (void)pinch:(UIPinchGestureRecognizer *)g;
@end

@implementation SWCardView

- (UILabel *)stampWithText:(NSString *)text color:(UIColor *)color angle:(CGFloat)angle {
    UILabel *l = [UILabel new];
    l.text = text;
    l.font = [UIFont systemFontOfSize:32 weight:UIFontWeightHeavy];
    l.textColor = color;
    l.textAlignment = NSTextAlignmentCenter;
    l.layer.borderColor = color.CGColor;
    l.layer.borderWidth = 4;
    l.layer.cornerRadius = 10;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.3];
    l.clipsToBounds = YES;
    l.alpha = 0;
    l.transform = CGAffineTransformMakeRotation(angle);
    [self addSubview:l];
    return l;
}

- (UILabel *)pillLabel:(CGFloat)size {
    UILabel *l = [UILabel new];
    l.font = [UIFont systemFontOfSize:size weight:UIFontWeightSemibold];
    l.textColor = UIColor.whiteColor;
    l.textAlignment = NSTextAlignmentCenter;
    l.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
    l.clipsToBounds = YES;
    [self addSubview:l];
    return l;
}

- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.layer.cornerRadius = 22;
        self.layer.shadowColor = UIColor.blackColor.CGColor;
        self.layer.shadowOpacity = 0.22;
        self.layer.shadowRadius = 14;
        self.layer.shadowOffset = CGSizeMake(0, 6);

        _imageView = [UIImageView new];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        _imageView.backgroundColor = UIColor.blackColor;
        _imageView.clipsToBounds = YES;
        _imageView.layer.cornerRadius = 22;
        _zoomScroll = [UIScrollView new];
        _zoomScroll.delegate = self;
        _zoomScroll.minimumZoomScale = 1;
        _zoomScroll.maximumZoomScale = 6;
        _zoomScroll.bouncesZoom = YES;
        _zoomScroll.clipsToBounds = YES;
        _zoomScroll.layer.cornerRadius = 22;
        _zoomScroll.showsHorizontalScrollIndicator = _zoomScroll.showsVerticalScrollIndicator = NO;
        _zoomScroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
        _zoomScroll.panGestureRecognizer.enabled = NO; // one finger swipes the card until you zoom in
        [_zoomScroll addSubview:_imageView];
        [self addSubview:_zoomScroll];

        _mediaClip = [UIView new];
        _mediaClip.clipsToBounds = YES;
        _mediaClip.layer.cornerRadius = 22;
        _mediaClip.userInteractionEnabled = NO; // touches go through to the zooming photo underneath
        [self addSubview:_mediaClip];

        _playerLayer = [AVPlayerLayer new];
        _playerLayer.videoGravity = AVLayerVideoGravityResizeAspect;
        [_mediaClip.layer addSublayer:_playerLayer];

        _liveView = [PHLivePhotoView new];
        _liveView.contentMode = UIViewContentModeScaleAspectFit;
        _liveView.hidden = YES;
        [_mediaClip addSubview:_liveView];

        _infoLabel = [self pillLabel:15];
        _typeLabel = [self pillLabel:13];
        _sendButton = [UIButton buttonWithType:UIButtonTypeSystem];
        [_sendButton setImage:[UIImage systemImageNamed:@"square.and.arrow.up" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:16 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
        _sendButton.tintColor = UIColor.whiteColor;
        _sendButton.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        _sendButton.layer.cornerRadius = 18;
        _sendButton.accessibilityLabel = @"Share";
        [self addSubview:_sendButton];

        _muteIcon = [UIImageView new];
        _muteIcon.contentMode = UIViewContentModeCenter;
        _muteIcon.tintColor = UIColor.whiteColor;
        _muteIcon.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        _muteIcon.clipsToBounds = YES;
        _muteIcon.layer.cornerRadius = 17;
        _muteIcon.hidden = YES;
        [self addSubview:_muteIcon];

        // Seek bar for videos: drag to scrub.
        _seekBar = [UIView new];
        _seekBar.backgroundColor = [UIColor colorWithWhite:0 alpha:0.55];
        _seekBar.layer.cornerRadius = 17;
        _seekBar.hidden = YES;
        [self addSubview:_seekBar];
        _seekSlider = [UISlider new];
        _seekSlider.minimumTrackTintColor = UIColor.whiteColor;
        _seekSlider.maximumTrackTintColor = [UIColor colorWithWhite:1 alpha:0.3];
        [_seekSlider setThumbImage:[[UIImage systemImageNamed:@"circle.fill" withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:14]] imageWithTintColor:UIColor.whiteColor renderingMode:UIImageRenderingModeAlwaysOriginal] forState:UIControlStateNormal];
        [_seekSlider addTarget:self action:@selector(seekBegan) forControlEvents:UIControlEventTouchDown];
        [_seekSlider addTarget:self action:@selector(seekMoved) forControlEvents:UIControlEventValueChanged];
        [_seekSlider addTarget:self action:@selector(seekEnded) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
        [_seekBar addSubview:_seekSlider];
        _seekTime = [UILabel new];
        _seekTime.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightSemibold];
        _seekTime.textColor = UIColor.whiteColor;
        _seekTime.textAlignment = NSTextAlignmentRight;
        [_seekBar addSubview:_seekTime];

        _keepStamp = [self stampWithText:@"KEEP" color:UIColor.systemGreenColor angle:-0.25];
        _deleteStamp = [self stampWithText:@"DELETE" color:UIColor.systemRedColor angle:0.25];
        _shareStamp = [self stampWithText:@"ALBUM" color:UIColor.systemBlueColor angle:0];
        _laterStamp = [self stampWithText:@"LATER" color:SWHex(0xFFB340) angle:0];
    }
    return self;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize B = self.bounds.size;
    if (self.zoomScroll.zoomScale <= 1.001) {
        self.zoomScroll.frame = self.bounds;
        self.imageView.frame = self.zoomScroll.bounds;
        self.zoomScroll.contentSize = self.bounds.size;
    }
    self.mediaClip.frame = self.bounds;
    self.liveView.frame = self.mediaClip.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.playerLayer.frame = self.mediaClip.bounds;
    [CATransaction commit];
    self.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:22].CGPath;

    // Where the photo actually shows inside the card (it's letterboxed to fit).
    CGRect R = self.bounds;
    if (self.asset.pixelWidth > 0 && self.asset.pixelHeight > 0) {
        CGRect fit = AVMakeRectWithAspectRatioInsideRect(CGSizeMake(self.asset.pixelWidth, self.asset.pixelHeight), self.bounds);
        if (fit.size.height >= 180 && fit.size.width >= 180) R = CGRectIntegral(fit);
    }
    CGFloat L = CGRectGetMinX(R), T = CGRectGetMinY(R), RW = R.size.width, Bot = CGRectGetMaxY(R);

    self.infoLabel.numberOfLines = 2;
    CGSize s = [self.infoLabel sizeThatFits:CGSizeMake(RW - 44, 80)];
    CGFloat w = MIN(s.width + 28, RW - 24), h = s.height + 12;
    self.infoLabel.frame = CGRectMake(L + (RW - w) / 2, Bot - h - 12, w, h);
    self.infoLabel.layer.cornerRadius = MIN(h / 2, 16);

    CGSize ts = [self.typeLabel sizeThatFits:CGSizeMake(RW - 80, 30)];
    CGFloat th = ts.height + 10;
    self.typeLabel.frame = CGRectMake(L + 12, T + 12, ts.width + 20, th);
    self.sendButton.frame = CGRectMake(L + RW - 12 - 36, T + 10, 36, 36);
    [self bringSubviewToFront:self.sendButton];
    self.typeLabel.layer.cornerRadius = th / 2;

    CGFloat seekY = Bot - h - 12 - 10 - 34;
    self.muteIcon.frame = CGRectMake(L + RW - 34 - 12, seekY, 34, 34);
    self.seekBar.frame = CGRectMake(L + 12, seekY, RW - 24 - 34 - 8, 34);
    CGFloat tw = 84;
    self.seekSlider.frame = CGRectMake(12, 0, self.seekBar.bounds.size.width - 12 - tw - 4, 34);
    self.seekTime.frame = CGRectMake(self.seekBar.bounds.size.width - tw - 12, 0, tw, 34);

    for (UILabel *l in @[self.keepStamp, self.deleteStamp, self.shareStamp, self.laterStamp]) {
        CGSize ls = [l sizeThatFits:CGSizeMake(400, 80)];
        l.bounds = CGRectMake(0, 0, ls.width + 28, ls.height + 12);
    }
    self.keepStamp.center = CGPointMake(28 + self.keepStamp.bounds.size.width / 2, 76);
    self.deleteStamp.center = CGPointMake(B.width - 28 - self.deleteStamp.bounds.size.width / 2, 76);
    self.laterStamp.center = CGPointMake(B.width / 2, seekY - 20 - self.laterStamp.bounds.size.height / 2);
    self.shareStamp.center = CGPointMake(B.width / 2, 76);
}

- (void)setDrag:(CGPoint)d {
    BOOL up = d.y < 0 && fabs(d.y) > fabs(d.x);
    BOOL down = d.y > 0 && fabs(d.y) > fabs(d.x);
    self.laterStamp.alpha = up ? MAX(0, MIN(1, -d.y / 90.0)) : 0;
    self.shareStamp.alpha = down ? MAX(0, MIN(1, d.y / 90.0)) : 0;
    self.keepStamp.alpha = up || down ? 0 : MAX(0, MIN(1, d.x / 90.0));
    self.deleteStamp.alpha = up || down ? 0 : MAX(0, MIN(1, -d.x / 90.0));
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)sv { return self.imageView; }

- (NSArray<UIView *> *)zoomChrome { return @[self.infoLabel, self.typeLabel, self.muteIcon, self.seekBar, self.sendButton, self.mediaClip]; }

- (void)scrollViewWillBeginZooming:(UIScrollView *)sv withView:(UIView *)v {
    if (self.zoomed) return;
    self.zoomed = YES;
    sv.clipsToBounds = NO; // let it spill over the whole screen
    self.imageView.layer.cornerRadius = 0;
    self.imageView.backgroundColor = UIColor.clearColor;
    if (self.zoomBegan) self.zoomBegan();
    [UIView animateWithDuration:0.15 animations:^{ for (UIView *c in [self zoomChrome]) c.alpha = 0; }];
}

- (void)scrollViewDidEndZooming:(UIScrollView *)sv withView:(UIView *)v atScale:(CGFloat)scale {
    [self resetZoom:YES]; // let go and it springs back into the card
}

- (void)resetZoom:(BOOL)animated {
    if (!self.zoomed && self.zoomScroll.zoomScale <= 1.001) return;
    self.zoomed = NO;
    if (self.zoomEnded) self.zoomEnded();
    void (^tidy)(BOOL) = ^(BOOL f) {
        if (self.zoomed) return;
        self.zoomScroll.clipsToBounds = YES;
        self.imageView.layer.cornerRadius = 22;
        self.imageView.backgroundColor = UIColor.blackColor;
        [self setNeedsLayout];
    };
    // Where the zoomed photo sits on screen right now, in the card's coordinates.
    CGRect now = [self.zoomScroll convertRect:self.imageView.frame toView:self];
    [self.zoomScroll setZoomScale:1 animated:NO];
    self.zoomScroll.contentOffset = CGPointZero;
    self.zoomScroll.frame = self.bounds;
    self.imageView.frame = self.zoomScroll.bounds;
    if (!animated || now.size.width < 1) {
        for (UIView *c in [self zoomChrome]) c.alpha = 1;
        tidy(YES);
        if (self.zoomSettled) self.zoomSettled();
        return;
    }
    // Start the photo where it was, then let it settle into the card in one smooth motion.
    CGRect home = self.imageView.frame;
    CGFloat sc = now.size.width / home.size.width;
    self.imageView.transform = CGAffineTransformMake(sc, 0, 0, sc, CGRectGetMidX(now) - CGRectGetMidX(home), CGRectGetMidY(now) - CGRectGetMidY(home));
    [UIView animateWithDuration:0.42 delay:0 usingSpringWithDamping:0.9 initialSpringVelocity:0
                        options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState animations:^{
        self.imageView.transform = CGAffineTransformIdentity;
    } completion:^(BOOL f) {
        tidy(f);
        if (self.zoomSettled) self.zoomSettled();
        [UIView animateWithDuration:0.18 animations:^{ for (UIView *c in [self zoomChrome]) c.alpha = 1; }];
    }];
}

- (void)updateMuteIcon {
    self.muteIcon.image = [UIImage systemImageNamed:SWMuted ? @"speaker.slash.fill" : @"speaker.wave.2.fill" withConfiguration:
                           [UIImageSymbolConfiguration configurationWithPointSize:15 weight:UIImageSymbolWeightSemibold]];
}

static NSString *SWClock(double t) {
    if (!isfinite(t) || t < 0) t = 0;
    int s = (int)floor(t + 0.001);
    return s >= 3600 ? [NSString stringWithFormat:@"%d:%02d:%02d", s / 3600, (s / 60) % 60, s % 60]
                     : [NSString stringWithFormat:@"%d:%02d", s / 60, s % 60];
}

- (void)updateSeek:(double)t {
    double d = self.asset.duration;
    if (!self.scrubbing && d > 0) self.seekSlider.value = (float)(t / d);
    self.seekTime.text = [NSString stringWithFormat:@"%@ / %@", SWClock(t), SWClock(d)];
}

- (void)seekBegan { self.scrubbing = YES; [self.player pause]; }
- (void)seekMoved {
    double t = self.seekSlider.value * self.asset.duration;
    [self.player seekToTime:CMTimeMakeWithSeconds(t, 600) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero];
    self.seekTime.text = [NSString stringWithFormat:@"%@ / %@", SWClock(t), SWClock(self.asset.duration)];
}
- (void)seekEnded {
    self.scrubbing = NO;
    if (self.active) [self.player play];
}

// Pinch to look closer; goes back to normal when the fingers lift.
- (void)pinch:(UIPinchGestureRecognizer *)g {
    NSArray<UIView *> *content = @[self.imageView, self.mediaClip];
    NSArray<UIView *> *chrome = @[self.infoLabel, self.typeLabel, self.muteIcon, self.seekBar];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.zoomed = YES;
        self.zoomStart = [g locationInView:self];
        [UIView animateWithDuration:0.15 animations:^{ for (UIView *v in chrome) v.alpha = 0; }];
    }
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        CGFloat sc = MAX(1, MIN(g.scale, 5));
        CGPoint now = g.numberOfTouches >= 2 ? [g locationInView:self] : self.zoomStart;
        CGPoint mid = CGPointMake(CGRectGetMidX(self.bounds), CGRectGetMidY(self.bounds));
        CGFloat tx = now.x - mid.x - sc * (self.zoomStart.x - mid.x);
        CGFloat ty = now.y - mid.y - sc * (self.zoomStart.y - mid.y);
        for (UIView *v in content) v.transform = CGAffineTransformMake(sc, 0, 0, sc, tx, ty);
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded || g.state == UIGestureRecognizerStateCancelled || g.state == UIGestureRecognizerStateFailed) {
        [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:0 animations:^{
            for (UIView *v in content) v.transform = CGAffineTransformIdentity;
            for (UIView *v in chrome) v.alpha = 1;
        } completion:^(BOOL f) { self.zoomed = NO; }];
    }
}

- (void)stopMedia {
    if (self.timeObserver) { [self.player removeTimeObserver:self.timeObserver]; self.timeObserver = nil; }
    self.seekBar.hidden = YES;
    self.scrubbing = NO;
    if (self.mediaRequestID != PHInvalidImageRequestID) {
        [PHImageManager.defaultManager cancelImageRequest:self.mediaRequestID];
        self.mediaRequestID = PHInvalidImageRequestID;
    }
    [self.player pause];
    [self.looper disableLooping];
    self.looper = nil;
    self.player = nil;
    self.playerLayer.player = nil;
    [self.liveView stopPlayback];
    self.liveView.livePhoto = nil;
    self.liveView.hidden = YES;
    self.muteIcon.hidden = YES;
    self.hinted = NO;
}

- (void)setActive:(BOOL)active {
    _active = active;
    if (active) {
        self.player.muted = SWMuted;
        [self.player play];
        [self updateMuteIcon];
        if (self.liveView.livePhoto && !self.hinted) {
            self.hinted = YES;
            [self.liveView startPlaybackWithStyle:PHLivePhotoViewPlaybackStyleHint];
        }
    } else {
        [self.player pause];
        [self.liveView stopPlayback];
    }
}

- (BOOL)handleTap {
    if (self.asset.mediaType == PHAssetMediaTypeVideo && !self.player) return YES; // still loading
    if (self.player) {
        SWMuted = !SWMuted;
        self.player.muted = SWMuted;
        if (!SWMuted) {
            // Play sound even with the ring/silent switch on silent, like the Photos app.
            [AVAudioSession.sharedInstance setCategory:AVAudioSessionCategoryPlayback error:nil];
            [AVAudioSession.sharedInstance setActive:YES error:nil];
        }
        [self updateMuteIcon];
        [UIView animateWithDuration:0.1 animations:^{ self.muteIcon.transform = CGAffineTransformMakeScale(1.25, 1.25); }
                         completion:^(BOOL f) { [UIView animateWithDuration:0.15 animations:^{ self.muteIcon.transform = CGAffineTransformIdentity; }]; }];
        return YES;
    }
    if (self.liveView.livePhoto) {
        [self.liveView startPlaybackWithStyle:PHLivePhotoViewPlaybackStyleFull];
        return YES;
    }
    return NO;
}

- (void)showAsset:(PHAsset *)asset caption:(NSString *)caption {
    if (self.requestID != PHInvalidImageRequestID) {
        [PHImageManager.defaultManager cancelImageRequest:self.requestID];
        self.requestID = PHInvalidImageRequestID;
    }
    [self stopMedia];
    self.asset = asset;
    self.imageView.image = nil;
    [self setDrag:CGPointZero];
    if (self.zoomed || self.zoomScroll.zoomScale > 1.001) [self resetZoom:NO];
    [self setNeedsLayout];
    self.hidden = (asset == nil);
    if (!asset) return;

    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateStyle = NSDateFormatterMediumStyle; df.timeStyle = NSDateFormatterNoStyle; }
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (asset.creationDate) [parts addObject:[df stringFromDate:asset.creationDate]];
    if (caption.length) [parts addObject:caption];
    self.infoLabel.text = [parts componentsJoinedByString:@"  ·  "];
    self.infoLabel.hidden = parts.count == 0;
    // Where it was taken, looked up once per photo and added to the date line.
    if (asset.location) {
        __weak typeof(self) w = self;
        NSString *base = self.infoLabel.text;
        SWPlaceFor(asset, ^(NSString *place) {
            if (!place.length || w.asset != asset) return;
            w.infoLabel.text = base.length ? [NSString stringWithFormat:@"%@  ·  %@", base, place] : place;
            w.infoLabel.hidden = NO;
            [w setNeedsLayout];
        });
    }

    NSString *symbol = nil, *name = nil;
    SWTypeInfo(asset, &symbol, &name);
    self.typeLabel.attributedText = SWSymbolText(symbol, name, [UIFont systemFontOfSize:13 weight:UIFontWeightBold], UIColor.whiteColor);
    [self setNeedsLayout];

    CGFloat scale = UIScreen.mainScreen.scale;
    CGSize target = CGSizeMake(MAX(self.bounds.size.width, 320) * scale, MAX(self.bounds.size.height, 480) * scale);
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    o.networkAccessAllowed = YES; // iCloud photos
    __weak typeof(self) weakSelf = self;
    self.requestID = [PHImageManager.defaultManager requestImageForAsset:asset targetSize:target
        contentMode:PHImageContentModeAspectFit options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{
                if (weakSelf.asset == asset && img) weakSelf.imageView.image = img;
            };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];

    if (asset.mediaType == PHAssetMediaTypeVideo) {
        // Plays muted and looping over the still frame once it's ready.
        self.muteIcon.hidden = NO;
        self.seekBar.hidden = NO;
        self.seekSlider.value = 0;
        [self updateSeek:0];
        [self updateMuteIcon];
        PHVideoRequestOptions *vo = [PHVideoRequestOptions new];
        vo.networkAccessAllowed = YES;
        vo.deliveryMode = PHVideoRequestOptionsDeliveryModeAutomatic;
        self.mediaRequestID = [PHImageManager.defaultManager requestPlayerItemForVideo:asset options:vo resultHandler:^(AVPlayerItem *item, NSDictionary *info) {
            dispatch_async(dispatch_get_main_queue(), ^{
                SWCardView *me = weakSelf;
                if (!me || me.asset != asset || !item) return;
                AVQueuePlayer *p = [AVQueuePlayer new];
                p.muted = SWMuted;
                me.looper = [AVPlayerLooper playerLooperWithPlayer:p templateItem:item];
                me.player = p;
                me.playerLayer.player = p;
                __weak SWCardView *w2 = me;
                me.timeObserver = [p addPeriodicTimeObserverForInterval:CMTimeMakeWithSeconds(0.1, 600) queue:dispatch_get_main_queue()
                    usingBlock:^(CMTime time) { [w2 updateSeek:CMTimeGetSeconds(time)]; }];
                if (me.active) [p play];
            });
        }];
    } else if (asset.mediaSubtypes & PHAssetMediaSubtypePhotoLive) {
        PHLivePhotoRequestOptions *lo = [PHLivePhotoRequestOptions new];
        lo.networkAccessAllowed = YES;
        lo.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
        self.mediaRequestID = [PHImageManager.defaultManager requestLivePhotoForAsset:asset targetSize:target
            contentMode:PHImageContentModeAspectFit options:lo resultHandler:^(PHLivePhoto *lp, NSDictionary *info) {
                dispatch_block_t apply = ^{
                    SWCardView *me = weakSelf;
                    if (!me || me.asset != asset || !lp) return;
                    me.liveView.livePhoto = lp;
                    me.liveView.hidden = NO;
                    if (me.active && !me.hinted) {
                        me.hinted = YES;
                        [me.liveView startPlaybackWithStyle:PHLivePhotoViewPlaybackStyleHint];
                    }
                };
                if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
            }];
    }
}
@end

#pragma mark - Review screen

@interface SWThumbCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *badge;
@property (nonatomic, strong) UILabel *albumTag; // "→ Family" for photos posted to a shared album
@property (nonatomic, strong) UIImageView *check; // shown when selected in Select mode
@property (nonatomic) BOOL selectable;
@property (nonatomic, copy) NSString *assetID;
@end

@implementation SWThumbCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _imageView = [[UIImageView alloc] initWithFrame:self.contentView.bounds];
        _imageView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        _imageView.contentMode = UIViewContentModeScaleAspectFill;
        _imageView.clipsToBounds = YES;
        _imageView.backgroundColor = UIColor.secondarySystemBackgroundColor;
        [self.contentView addSubview:_imageView];

        _badge = [UILabel new];
        _badge.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        _badge.textColor = UIColor.whiteColor;
        _badge.shadowColor = [UIColor colorWithWhite:0 alpha:0.7];
        _badge.shadowOffset = CGSizeMake(0, 1);
        [self.contentView addSubview:_badge];

        _albumTag = [UILabel new];
        _albumTag.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
        _albumTag.textColor = UIColor.whiteColor;
        _albumTag.backgroundColor = [UIColor.systemBlueColor colorWithAlphaComponent:0.9];
        _albumTag.textAlignment = NSTextAlignmentCenter;
        _albumTag.clipsToBounds = YES;
        _albumTag.layer.cornerRadius = 8;
        [self.contentView addSubview:_albumTag];

        _check = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:@"checkmark.circle.fill" withConfiguration:
                  [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold]]];
        _check.tintColor = UIColor.systemBlueColor;
        _check.backgroundColor = UIColor.whiteColor;
        _check.layer.cornerRadius = 11;
        _check.layer.shadowOpacity = 0.3;
        _check.clipsToBounds = YES;
        _check.hidden = YES;
        [self.contentView addSubview:_check];
    }
    return self;
}
- (void)setSelected:(BOOL)selected { [super setSelected:selected]; [self updateCheck]; }
- (void)setSelectable:(BOOL)selectable { _selectable = selectable; [self updateCheck]; }
- (void)updateCheck {
    BOOL on = self.selected && self.selectable;
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:22 weight:UIImageSymbolWeightSemibold];
    self.check.hidden = !self.selectable;
    self.check.image = [UIImage systemImageNamed:on ? @"checkmark.circle.fill" : @"circle" withConfiguration:cfg];
    self.check.tintColor = on ? UIColor.systemBlueColor : UIColor.whiteColor;
    self.check.backgroundColor = on ? UIColor.whiteColor : [UIColor colorWithWhite:0 alpha:0.25];
    self.imageView.alpha = on ? 0.55 : 1;
    self.contentView.layer.borderWidth = on ? 3 : 0;
    self.contentView.layer.borderColor = UIColor.systemBlueColor.CGColor;
}
- (void)prepareForReuse {
    [super prepareForReuse];
    [self updateCheck];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self.badge sizeToFit];
    CGRect b = self.badge.frame;
    b.origin = CGPointMake(self.contentView.bounds.size.width - b.size.width - 5, self.contentView.bounds.size.height - b.size.height - 4);
    self.badge.frame = b;
    CGSize ts = [self.albumTag sizeThatFits:CGSizeMake(self.contentView.bounds.size.width - 8, 16)];
    self.albumTag.frame = CGRectMake(4, 4, MIN(ts.width + 10, self.contentView.bounds.size.width - 8), 16);
    self.albumTag.hidden = self.albumTag.text.length == 0;
    CGSize cs = self.check.bounds.size;
    self.check.frame = CGRectMake(self.contentView.bounds.size.width - cs.width - 5, 5, cs.width, cs.height);
}
@end

@interface SWDragSelect : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, weak) UICollectionView *cv;
@property (nonatomic, copy) BOOL (^active)(void);
@property (nonatomic, copy) void (^changed)(void);
@property (nonatomic, strong) NSIndexPath *start;
@property (nonatomic) BOOL selecting;
@property (nonatomic, strong) NSSet<NSIndexPath *> *before;
@end

@implementation SWDragSelect
+ (instancetype)attachTo:(UICollectionView *)cv active:(BOOL (^)(void))active changed:(void (^)(void))changed {
    SWDragSelect *d = [SWDragSelect new];
    d.cv = cv; d.active = active; d.changed = changed;
    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:d action:@selector(pan:)];
    pan.delegate = d;
    pan.maximumNumberOfTouches = 1;
    [cv addGestureRecognizer:pan];
    [cv.panGestureRecognizer requireGestureRecognizerToFail:pan];
    return d;
}
- (BOOL)gestureRecognizerShouldBegin:(UIPanGestureRecognizer *)g {
    if (!self.active || !self.active()) return NO;
    CGPoint v = [g velocityInView:self.cv];
    return fabs(v.x) > fabs(v.y) && [self.cv indexPathForItemAtPoint:[g locationInView:self.cv]] != nil;
}
- (NSInteger)flat:(NSIndexPath *)ip {
    NSInteger n = 0;
    for (NSInteger sct = 0; sct < ip.section; sct++) n += [self.cv numberOfItemsInSection:sct];
    return n + ip.item;
}
- (void)pan:(UIPanGestureRecognizer *)g {
    CGPoint pt = [g locationInView:self.cv];
    if (g.state == UIGestureRecognizerStateBegan) {
        self.start = [self.cv indexPathForItemAtPoint:pt];
        self.before = [NSSet setWithArray:self.cv.indexPathsForSelectedItems ?: @[]];
        self.selecting = ![self.before containsObject:self.start]; // start on a picked photo to un-pick
        [[UISelectionFeedbackGenerator new] selectionChanged];
    }
    if (!self.start || (g.state != UIGestureRecognizerStateBegan && g.state != UIGestureRecognizerStateChanged)) return;
    // Scroll on its own near the top or bottom edge.
    CGFloat yIn = pt.y - self.cv.contentOffset.y, h = self.cv.bounds.size.height;
    CGPoint off = self.cv.contentOffset;
    CGFloat maxY = MAX(-self.cv.adjustedContentInset.top, self.cv.contentSize.height - h + self.cv.adjustedContentInset.bottom);
    if (yIn < 70) off.y = MAX(-self.cv.adjustedContentInset.top, off.y - 14);
    else if (yIn > h - 70) off.y = MIN(maxY, off.y + 14);
    if (off.y != self.cv.contentOffset.y) { self.cv.contentOffset = off; pt = [g locationInView:self.cv]; }
    NSIndexPath *cur = [self.cv indexPathForItemAtPoint:pt];
    if (!cur) return;
    NSInteger a = [self flat:self.start], b = [self flat:cur], lo = MIN(a, b), hi = MAX(a, b), i = 0;
    for (NSInteger sct = 0; sct < self.cv.numberOfSections; sct++) {
        NSInteger n = [self.cv numberOfItemsInSection:sct];
        for (NSInteger it = 0; it < n; it++, i++) {
            NSIndexPath *ip = [NSIndexPath indexPathForItem:it inSection:sct];
            BOOL want = (i >= lo && i <= hi) ? self.selecting : [self.before containsObject:ip];
            BOOL has = [self.cv.indexPathsForSelectedItems containsObject:ip];
            if (want && !has) [self.cv selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
            else if (!want && has) [self.cv deselectItemAtIndexPath:ip animated:NO];
        }
    }
    if (self.changed) self.changed();
}
@end

@interface SWPhotoViewer : UIViewController
@property (nonatomic, strong) PHAsset *asset;
@end

@interface SWReviewViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong) NSMutableArray<PHAsset *> *assets;
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) UIButton *deleteButton;
@property (nonatomic, strong) UILabel *hintLabel;
@property (nonatomic) BOOL selecting;
@property (nonatomic, strong) UIBarButtonItem *keepItem;
@property (nonatomic, strong) UIBarButtonItem *allItem;
@property (nonatomic, strong) UIBarButtonItem *delItem;
@property (nonatomic, strong) SWDragSelect *drag;
@end

@implementation SWReviewViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Review";
    self.view.backgroundColor = UIColor.systemBackgroundColor;

    SWStore *s = SWStore.shared;
    PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:s.trash.array options:nil];
    NSMutableDictionary<NSString *, PHAsset *> *byID = [NSMutableDictionary dictionary];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { byID[a.localIdentifier] = a; }];
    self.assets = [NSMutableArray array];
    for (NSString *ident in s.trash) if (byID[ident]) [self.assets addObject:byID[ident]];
    // Forget anything that was already deleted some other way.
    [s.trash intersectSet:[NSSet setWithArray:byID.allKeys]];
    [s save];

    self.hintLabel = [UILabel new];
    self.hintLabel.text = @"Changed your mind? Tap ✓ to pick some to keep. Ones marked → were posted to a shared album and are only deleted once Sweep finds them there.";
    self.hintLabel.numberOfLines = 0;
    self.hintLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleFootnote];
    self.hintLabel.textColor = UIColor.secondaryLabelColor;
    self.hintLabel.textAlignment = NSTextAlignmentCenter;
    self.hintLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.hintLabel];

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 2;
    self.layout.minimumLineSpacing = 2;
    self.collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:self.layout];
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.collectionView registerClass:SWThumbCell.class forCellWithReuseIdentifier:@"t"];
    [self.view addSubview:self.collectionView];

    self.deleteButton = [UIButton buttonWithType:UIButtonTypeSystem];
    self.deleteButton.backgroundColor = UIColor.systemRedColor;
    self.deleteButton.layer.cornerRadius = 14;
    self.deleteButton.titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightBold];
    [self.deleteButton setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    self.deleteButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.deleteButton addTarget:self action:@selector(deleteTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.deleteButton];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.hintLabel.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [self.hintLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [self.hintLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
        [self.collectionView.topAnchor constraintEqualToAnchor:self.hintLabel.bottomAnchor constant:8],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:g.leadingAnchor],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:g.trailingAnchor],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:self.deleteButton.topAnchor constant:-12],
        [self.deleteButton.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:20],
        [self.deleteButton.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-20],
        [self.deleteButton.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
        [self.deleteButton.heightAnchor constraintEqualToConstant:54],
    ]];
    [self refresh];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width;
    if (w <= 0) return;
    NSInteger cols = w > 600 ? 6 : 3;
    CGFloat side = floor((w - 2 * (cols - 1)) / cols);
    if (!CGSizeEqualToSize(self.layout.itemSize, CGSizeMake(side, side))) self.layout.itemSize = CGSizeMake(side, side);
}

- (void)refresh {
    NSUInteger n = self.assets.count;
    NSString *t = n == 0 ? @"Nothing to delete" : [@"Delete " stringByAppendingString:SWPlural(n, @"item")];
    [self.deleteButton setTitle:t forState:UIControlStateNormal];
    self.deleteButton.enabled = n > 0;
    self.deleteButton.alpha = n > 0 ? 1 : 0.4;
    [self updateSelectUI];
}

- (void)updateSelectUI {
    SWNavItem(self).rightBarButtonItem = self.assets.count == 0 ? nil
        : SWSelectItem(self, @selector(toggleSelect), self.selecting);
    NSUInteger n = self.collectionView.indexPathsForSelectedItems.count;
    if (!self.keepItem) {
        self.keepItem = [[UIBarButtonItem alloc] initWithTitle:@"Keep" style:UIBarButtonItemStyleDone target:self action:@selector(keepSelected)];
        self.allItem = [[UIBarButtonItem alloc] initWithTitle:@"Select All" style:UIBarButtonItemStylePlain target:self action:@selector(selectAll)];
        self.delItem = [[UIBarButtonItem alloc] initWithTitle:@"Delete" style:UIBarButtonItemStyleDone target:self action:@selector(deleteTapped)];
        self.delItem.tintColor = UIColor.systemRedColor;
    }
    BOOL all = n > 0 && n == self.assets.count;
    self.allItem.title = all ? @"Deselect All" : @"Select All";
    self.keepItem.title = n ? [NSString stringWithFormat:@"Keep %@", SWFormatCount(n)] : @"Keep";
    self.delItem.title = n ? [NSString stringWithFormat:@"Delete %@", SWFormatCount(n)] : @"Delete";
    self.keepItem.enabled = self.delItem.enabled = n > 0;
    SWNavItem(self).prompt = self.selecting ? (n ? [NSString stringWithFormat:@"%@ selected", SWFormatCount(n)] : @"Tap or drag across photos") : nil;
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[self.allItem, flex, self.keepItem, flex, self.delItem];
    if (self.parentViewController && self.parentViewController != self.navigationController)
        self.parentViewController.toolbarItems = self.toolbarItems;
    [self.navigationController setToolbarHidden:!self.selecting animated:YES];
    self.deleteButton.hidden = self.selecting;
}

- (void)setSelectMode:(BOOL)on {
    self.selecting = on;
    if (!on) for (NSIndexPath *ip in self.collectionView.indexPathsForSelectedItems) [self.collectionView deselectItemAtIndexPath:ip animated:NO];
    self.collectionView.allowsMultipleSelection = on;
    for (UICollectionViewCell *c in self.collectionView.visibleCells) if ([c isKindOfClass:SWThumbCell.class]) ((SWThumbCell *)c).selectable = on;
    if (!self.drag) {
        __weak typeof(self) w = self;
        self.drag = [SWDragSelect attachTo:self.collectionView active:^BOOL{ return w.selecting; } changed:^{ [w updateSelectUI]; }];
    }
    [self updateSelectUI];
}

- (void)toggleSelect { [self setSelectMode:!self.selecting]; }

- (void)selectAll {
    BOOL all = self.collectionView.indexPathsForSelectedItems.count == self.assets.count;
    for (NSUInteger i = 0; i < self.assets.count; i++) {
        NSIndexPath *ip = [NSIndexPath indexPathForItem:(NSInteger)i inSection:0];
        if (all) [self.collectionView deselectItemAtIndexPath:ip animated:NO];
        else [self.collectionView selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
    }
    [self updateSelectUI];
}

- (void)keepSelected {
    NSArray<NSIndexPath *> *ips = [self.collectionView.indexPathsForSelectedItems sortedArrayUsingSelector:@selector(compare:)];
    if (!ips.count) return;
    SWStore *s = SWStore.shared;
    NSMutableIndexSet *gone = [NSMutableIndexSet indexSet];
    for (NSIndexPath *ip in ips) {
        NSString *ident = self.assets[ip.item].localIdentifier;
        [s.trash removeObject:ident];
        [s.kept addObject:ident];
        [s forgetPosted:ident];
        [gone addIndex:ip.item];
    }
    [s save];
    [self.assets removeObjectsAtIndexes:gone];
    [self.collectionView deleteItemsAtIndexPaths:ips];
    [self setSelectMode:NO];
    [self refresh];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setToolbarHidden:YES animated:animated];
}

- (void)collectionView:(UICollectionView *)cv didDeselectItemAtIndexPath:(NSIndexPath *)ip {
    if (self.selecting) [self updateSelectUI];
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return (NSInteger)[self.assets count]; }

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWThumbCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"t" forIndexPath:ip];
    PHAsset *a = self.assets[ip.item];
    cell.assetID = a.localIdentifier;
    cell.imageView.image = nil;
    cell.selectable = self.selecting;
    cell.badge.attributedText = SWThumbBadge(a);
    SWStore *st = SWStore.shared;
    NSString *album = st.batches[st.postedTo[a.localIdentifier]][@"album"];
    cell.albumTag.text = album ? [@"→ " stringByAppendingString:album] : nil;
    [cell setNeedsLayout];
    CGFloat px = self.layout.itemSize.width * UIScreen.mainScreen.scale;
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    NSString *ident = a.localIdentifier;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(px, px)
        contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if ([cell.assetID isEqualToString:ident] && img) cell.imageView.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    if (self.selecting) { [self updateSelectUI]; return; }
    [cv deselectItemAtIndexPath:ip animated:NO];
    SWPhotoViewer *v = [SWPhotoViewer new];
    v.asset = self.assets[ip.item];
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:v animated:YES completion:nil];
}

- (void)deleteTapped {
    NSMutableArray<PHAsset *> *picked = [NSMutableArray array];
    if (self.selecting)
        for (NSIndexPath *ip in [self.collectionView.indexPathsForSelectedItems sortedArrayUsingSelector:@selector(compare:)]) [picked addObject:self.assets[ip.item]];
    NSArray<PHAsset *> *all = picked.count ? [picked copy] : [self.assets copy];
    if (!all.count) return;
    if (self.selecting) [self setSelectMode:NO];
    self.deleteButton.enabled = NO;
    [self.deleteButton setTitle:@"Checking shared albums…" forState:UIControlStateNormal];

    // Photos that were posted to a shared album are only deleted if their copy is found there.
    SWStore *s = SWStore.shared;
    NSDictionary *postedTo = [s.postedTo copy];
    NSMutableDictionary *batches = [NSMutableDictionary dictionary];
    for (NSString *k in s.batches) batches[k] = [s.batches[k] copy];
    NSMutableArray<PHAsset *> *posted = [NSMutableArray array];
    for (PHAsset *a in all) if (postedTo[a.localIdentifier]) [posted addObject:a];

    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSSet<NSString *> *verified = posted.count ? SWVerifyPosted(posted, postedTo, batches) : [NSSet set];
        dispatch_async(dispatch_get_main_queue(), ^{
            NSMutableArray<PHAsset *> *go = [NSMutableArray array];
            NSMutableDictionary<NSString *, NSNumber *> *missing = [NSMutableDictionary dictionary]; // album -> count held back
            for (PHAsset *a in all) {
                NSString *batch = postedTo[a.localIdentifier];
                if (!batch || [verified containsObject:a.localIdentifier]) { [go addObject:a]; continue; }
                NSString *album = batches[batch][@"album"] ?: @"its shared album";
                missing[album] = @(missing[album].integerValue + 1);
            }
            NSMutableArray<NSString *> *lines = [NSMutableArray array];
            for (NSString *album in missing)
                [lines addObject:[NSString stringWithFormat:@"%@ not found in “%@” yet", SWPlural(missing[album].unsignedIntegerValue, @"item"), album]];
            NSString *heldBack = lines.count
                ? [NSString stringWithFormat:@"%@, so %@ kept in Review. Try again once they show up in the album.",
                   [lines componentsJoinedByString:@"; "], missing.count == 1 && missing.allValues.firstObject.integerValue == 1 ? @"it was" : @"they were"]
                : nil;

            if (!go.count) {
                [self refresh];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Nothing deleted" message:heldBack preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [self presentViewController:ac animated:YES completion:nil];
                return;
            }
            SWDeleteFromLibrary(go, ^(BOOL ok, long long bytes) {
                if (!ok) { [self refresh]; return; } // user tapped Don't Allow, or it failed
                NSSet *gone = SWIDs(go);
                [self.assets filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(PHAsset *a, NSDictionary *b) {
                    return ![gone containsObject:a.localIdentifier];
                }]];
                [self.collectionView reloadData];
                [self refresh];
                NSString *size = [NSByteCountFormatter stringFromByteCount:bytes countStyle:NSByteCountFormatterCountStyleFile];
                NSMutableString *msg = [NSMutableString stringWithFormat:@"Freed about %@. They're in Recently Deleted for 30 days if you change your mind.", size];
                if (heldBack) [msg appendFormat:@"\n\n%@", heldBack];
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:[@"Deleted " stringByAppendingString:SWPlural(go.count, @"item")]
                    message:msg preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"Done" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                    if (!self.assets.count) [self.navigationController popViewControllerAnimated:YES];
                }]];
                [self presentViewController:ac animated:YES completion:nil];
            });
        });
    });
}
@end

#pragma mark - Share as you go

// Sends photos to anyone via the normal share sheet (Messages, AirDrop, ...). Doesn't change Sweep.
static void SWShareAssets(NSArray<PHAsset *> *assets, UIViewController *vc, UIView *source) {
    UIAlertController *wait = [UIAlertController alertControllerWithTitle:@"Getting it ready…" message:nil preferredStyle:UIAlertControllerStyleAlert];
    [vc presentViewController:wait animated:YES completion:nil];
    NSURL *dir = [NSFileManager.defaultManager.temporaryDirectory URLByAppendingPathComponent:@"send" isDirectory:YES];
    [NSFileManager.defaultManager removeItemAtURL:dir error:nil];
    [NSFileManager.defaultManager createDirectoryAtURL:dir withIntermediateDirectories:YES attributes:nil error:nil];
    NSMutableArray<NSURL *> *urls = [NSMutableArray array];
    dispatch_group_t g = dispatch_group_create();
    [assets enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        PHAssetResource *res = SWPrimaryResource(a);
        if (!res) return;
        NSURL *u = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%lu-%@", (unsigned long)i, res.originalFilename]];
        PHAssetResourceRequestOptions *ro = [PHAssetResourceRequestOptions new];
        ro.networkAccessAllowed = YES;
        dispatch_group_enter(g);
        [PHAssetResourceManager.defaultManager writeDataForAssetResource:res toFile:u options:ro completionHandler:^(NSError *err) {
            @synchronized (urls) { if (!err) [urls addObject:u]; }
            dispatch_group_leave(g);
        }];
    }];
    dispatch_group_notify(g, dispatch_get_main_queue(), ^{
        [wait dismissViewControllerAnimated:YES completion:^{
            if (!urls.count) {
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Couldn't get that photo"
                    message:@"If it's stored in iCloud, check your connection and try again." preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
                [vc presentViewController:ac animated:YES completion:nil];
                return;
            }
            UIActivityViewController *av = [[UIActivityViewController alloc] initWithActivityItems:urls applicationActivities:nil];
            av.popoverPresentationController.sourceView = source ?: vc.view;
            av.popoverPresentationController.sourceRect = source ? source.bounds : CGRectMake(CGRectGetMidX(vc.view.bounds), 80, 1, 1);
            [vc presentViewController:av animated:YES completion:nil];
        }];
    });
}

#pragma mark - Album browser

@interface SWPhotoViewer () <UIScrollViewDelegate, UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIImageView *iv;
@property (nonatomic, strong) UIButton *shareBtn;
@property (nonatomic, strong) NSArray<UIView *> *chrome;
@end

@implementation SWPhotoViewer
- (UIButton *)roundButton:(NSString *)symbol action:(SEL)sel {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    [b setImage:[UIImage systemImageNamed:symbol withConfiguration:[UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
    b.tintColor = UIColor.whiteColor;
    b.backgroundColor = [UIColor colorWithWhite:0.2 alpha:0.7];
    b.layer.cornerRadius = 20;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b addTarget:self action:sel forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:b];
    [NSLayoutConstraint activateConstraints:@[[b.widthAnchor constraintEqualToConstant:40], [b.heightAnchor constraintEqualToConstant:40]]];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.scroll.delegate = self;
    self.scroll.minimumZoomScale = 1;
    self.scroll.maximumZoomScale = 6;
    self.scroll.showsVerticalScrollIndicator = self.scroll.showsHorizontalScrollIndicator = NO;
    self.scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:self.scroll];
    self.iv = [[UIImageView alloc] initWithFrame:self.scroll.bounds];
    self.iv.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.iv.contentMode = UIViewContentModeScaleAspectFit;
    [self.scroll addSubview:self.iv];

    UILabel *date = [UILabel new];
    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateStyle = NSDateFormatterFullStyle; df.timeStyle = NSDateFormatterShortStyle; }
    date.text = self.asset.creationDate ? [df stringFromDate:self.asset.creationDate] : @"";
    date.textColor = UIColor.whiteColor;
    date.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    date.shadowColor = UIColor.blackColor;
    date.shadowOffset = CGSizeMake(0, 1);
    date.textAlignment = NSTextAlignmentCenter;
    date.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:date];
    UILabel *hint = [UILabel new];
    hint.text = @"Pinch or double-tap to zoom · swipe down to close";
    hint.alpha = 0;
    hint.textColor = [UIColor colorWithWhite:1 alpha:0.6];
    hint.font = [UIFont systemFontOfSize:12];
    hint.textAlignment = NSTextAlignmentCenter;
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:hint];
    UIButton *closeBtn = [self roundButton:@"xmark" action:@selector(close)];
    self.shareBtn = [self roundButton:@"square.and.arrow.up" action:@selector(share)];
    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [date.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-28],
        [date.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [hint.topAnchor constraintEqualToAnchor:date.bottomAnchor constant:4],
        [hint.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [closeBtn.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [closeBtn.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [self.shareBtn.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [self.shareBtn.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
    ]];
    UITapGestureRecognizer *dbl = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(doubleTap:)];
    dbl.numberOfTapsRequired = 2;
    [self.scroll addGestureRecognizer:dbl];
    // Just the photo at first; a tap brings up the date and buttons, another hides them.
    self.chrome = @[date, hint, closeBtn, self.shareBtn];
    for (UIView *v in self.chrome) v.alpha = 0;
    UITapGestureRecognizer *one = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(toggleChrome)];
    [one requireGestureRecognizerToFail:dbl];
    [self.scroll addGestureRecognizer:one];
    UIPanGestureRecognizer *down = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(dragDown:)];
    down.delegate = self;
    [self.view addGestureRecognizer:down];

    CGSize sz = UIScreen.mainScreen.bounds.size;
    CGFloat sc = UIScreen.mainScreen.scale * 2; // extra detail for zooming
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    __weak typeof(self) w = self;
    [PHImageManager.defaultManager requestImageForAsset:self.asset targetSize:CGSizeMake(sz.width * sc, sz.height * sc)
        contentMode:PHImageContentModeAspectFit options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if (img) w.iv.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
}
- (UIView *)viewForZoomingInScrollView:(UIScrollView *)sv { return self.iv; }

// Swipe down closes, like Photos (only when not zoomed in, where a drag moves the photo instead).
- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (![g isKindOfClass:UIPanGestureRecognizer.class] || g.view != self.view) return YES;
    if (self.scroll.zoomScale > 1.01) return NO;
    CGPoint v = [(UIPanGestureRecognizer *)g velocityInView:self.view];
    return v.y > 0 && v.y > fabs(v.x);
}
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return a.view == self.view && b.view == self.scroll && self.scroll.zoomScale <= 1.01;
}
- (void)dragDown:(UIPanGestureRecognizer *)g {
    CGPoint t = [g translationInView:self.view];
    CGFloat ty = MAX(0, t.y);
    if (g.state == UIGestureRecognizerStateBegan || g.state == UIGestureRecognizerStateChanged) {
        CGFloat k = 1 - MIN(0.25, ty / 1600);
        self.scroll.transform = CGAffineTransformScale(CGAffineTransformMakeTranslation(t.x * 0.5, ty), k, k);
        self.view.backgroundColor = [UIColor colorWithWhite:0 alpha:1 - MIN(0.85, ty / 350)];
        return;
    }
    if (g.state == UIGestureRecognizerStateEnded && (ty > 110 || [g velocityInView:self.view].y > 800)) {
        [UIView animateWithDuration:0.2 animations:^{
            self.scroll.transform = CGAffineTransformMakeTranslation(t.x * 0.5, self.view.bounds.size.height);
            self.view.backgroundColor = UIColor.clearColor;
        } completion:^(BOOL f) { [self dismissViewControllerAnimated:NO completion:nil]; }];
        return;
    }
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:0 animations:^{
        self.scroll.transform = CGAffineTransformIdentity;
        self.view.backgroundColor = UIColor.blackColor;
    } completion:nil];
}
- (void)doubleTap:(UITapGestureRecognizer *)g {
    if (self.scroll.zoomScale > 1.01) { [self.scroll setZoomScale:1 animated:YES]; return; }
    CGPoint p = [g locationInView:self.iv];
    CGFloat s = 3, w = self.scroll.bounds.size.width / s, h = self.scroll.bounds.size.height / s;
    [self.scroll zoomToRect:CGRectMake(p.x - w / 2, p.y - h / 2, w, h) animated:YES];
}
- (void)share { SWShareAssets(@[self.asset], self, self.shareBtn); }
- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)toggleChrome {
    CGFloat to = self.chrome.firstObject.alpha > 0.5 ? 0 : 1;
    [UIView animateWithDuration:0.2 animations:^{ for (UIView *v in self.chrome) v.alpha = to; }];
}
- (BOOL)prefersStatusBarHidden { return YES; }
@end

@interface SWAlbumBrowserViewController ()
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) id assets; // NSArray or PHFetchResult of PHAsset
@property (nonatomic, strong) NSSet<NSString *> *waiting;
@end

@implementation SWAlbumBrowserViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.collection ? self.collection.localizedTitle : self.cameraRoll ? @"Camera Roll" : SWAlbumName(self.album);
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    if (self.navigationController.viewControllers.firstObject == self)
        self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemClose target:self action:@selector(close)];
    if (!self.cameraRoll && !self.collection && ![self.album isEqualToString:SWHiddenKey])
        self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"person.2"]
            style:UIBarButtonItemStylePlain target:self action:@selector(people)];

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 2;
    self.layout.minimumLineSpacing = 2;
    self.collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:self.layout];
    self.collectionView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    [self.collectionView registerClass:SWThumbCell.class forCellWithReuseIdentifier:@"t"];
    [self.view addSubview:self.collectionView];

    if (self.onChoose) {
        UIButton *drop = SWMakePill(@"arrow.down.circle.fill", UIColor.systemBlueColor);
        [drop setTitle:@"Drop it here" forState:UIControlStateNormal];
        drop.translatesAutoresizingMaskIntoConstraints = NO;
        [drop addTarget:self action:@selector(choose) forControlEvents:UIControlEventTouchUpInside];
        [self.view addSubview:drop];
        [NSLayoutConstraint activateConstraints:@[
            [drop.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [drop.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
        ]];
        self.collectionView.contentInset = UIEdgeInsetsMake(0, 0, 72, 0);
    }

    if (self.cameraRoll || self.collection) {
        NSSet *trash = [NSSet setWithArray:SWStore.shared.trash.array];
        PHAssetCollection *coll = self.collection;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            PHFetchResult<PHAsset *> *all;
            if (coll) {
                PHFetchOptions *o = [PHFetchOptions new];
                o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
                all = [PHAsset fetchAssetsInAssetCollection:coll options:o];
            } else all = SWFetch(NO, nil); // newest first
            dispatch_async(dispatch_get_main_queue(), ^{
                self.assets = all;
                self.waiting = trash;
                self.navigationItem.prompt = SWPlural(all.count, @"item");
                [self.collectionView reloadData];
            });
        });
        return;
    }
    NSString *album = self.album;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSMutableArray<PHAsset *> *list = [NSMutableArray array];
        // Photos waiting to be posted here come first.
        NSArray *waitingIDs = SWStore.shared.albums[album].array.reverseObjectEnumerator.allObjects;
        if (waitingIDs.count) {
            PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:waitingIDs options:nil];
            NSMutableDictionary *byID = [NSMutableDictionary dictionary];
            [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { byID[a.localIdentifier] = a; }];
            for (NSString *ident in waitingIDs) if (byID[ident]) [list addObject:byID[ident]];
        }
        NSUInteger inAlbum = 0;
        NSMutableArray<PHAsset *> *posted = [NSMutableArray array];
        PHFetchOptions *newest = [PHFetchOptions new];
        newest.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
        for (PHAssetCollection *c in SWCollectionsNamed(album)) {
            PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsInAssetCollection:c options:newest];
            inAlbum += r.count;
            [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { [posted addObject:a]; }];
        }
        [posted sortUsingDescriptors:newest.sortDescriptors]; // newest at the top, across copies of the album
        [list addObjectsFromArray:posted];
        NSDictionary *dates = SWAlbumDates(album);
        NSString *range = SWDateRange(dates[@"first"], dates[@"last"]);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.assets = list;
            self.waiting = [NSSet setWithArray:waitingIDs];
            NSMutableArray *bits = [NSMutableArray arrayWithObject:SWPlural(inAlbum, @"item")];
            if (range.length) [bits addObject:range];
            if (waitingIDs.count) [bits addObject:[NSString stringWithFormat:@"%@ waiting", SWFormatCount(waitingIDs.count)]];
            self.navigationItem.prompt = [bits componentsJoinedByString:@"  ·  "];
            [self.collectionView reloadData];
        });
    });
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width;
    if (w <= 0) return;
    NSInteger cols = w > 600 ? 6 : 4;
    CGFloat side = floor((w - 2 * (cols - 1)) / cols);
    if (!CGSizeEqualToSize(self.layout.itemSize, CGSizeMake(side, side))) self.layout.itemSize = CGSizeMake(side, side);
}

- (void)close { [self dismissViewControllerAnimated:YES completion:nil]; }
- (void)people { SWShowPeople(self, self.album); }
- (void)choose { if (self.onChoose) self.onChoose(); }

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return (NSInteger)[self.assets count]; }

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWThumbCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"t" forIndexPath:ip];
    PHAsset *a = self.assets[ip.item];
    cell.assetID = a.localIdentifier;
    cell.imageView.image = nil;
    cell.badge.attributedText = SWThumbBadge(a);
    cell.albumTag.text = [self.waiting containsObject:a.localIdentifier] ? (self.cameraRoll || self.collection ? @"To delete" : @"Waiting") : nil;
    [cell setNeedsLayout];
    SWLoadThumb(a, cell.imageView, self.layout.itemSize.width);
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    SWPhotoViewer *v = [SWPhotoViewer new];
    v.asset = self.assets[ip.item];
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:v animated:YES completion:nil];
}
@end

#pragma mark - Library (like the Photos app's Albums tab)

@interface SWLibraryViewController : UITableViewController
@property (nonatomic, strong) NSArray<NSDictionary *> *sections; // {title, items: [PHAssetCollection or @"all"]}
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *counts;
@end

@implementation SWLibraryViewController
- (instancetype)init { return [super initWithStyle:UITableViewStyleInsetGrouped]; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Library";
    self.tableView.rowHeight = 64;
    self.counts = [NSMutableDictionary dictionary];
    NSMutableArray *lib = [NSMutableArray arrayWithObject:@"all"];
    NSArray *smart = @[@(PHAssetCollectionSubtypeSmartAlbumFavorites), @(PHAssetCollectionSubtypeSmartAlbumVideos),
                       @(PHAssetCollectionSubtypeSmartAlbumSelfPortraits), @(PHAssetCollectionSubtypeSmartAlbumLivePhotos),
                       @(PHAssetCollectionSubtypeSmartAlbumDepthEffect), @(PHAssetCollectionSubtypeSmartAlbumPanoramas),
                       @(PHAssetCollectionSubtypeSmartAlbumBursts), @(PHAssetCollectionSubtypeSmartAlbumScreenshots)];
    for (NSNumber *sub in smart) {
        PHAssetCollection *c = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeSmartAlbum
                                    subtype:(PHAssetCollectionSubtype)sub.integerValue options:nil].firstObject;
        if (c) [lib addObject:c];
    }
    NSMutableArray *mine = [NSMutableArray array], *shared = [NSMutableArray array];
    [[PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAlbumRegular options:nil]
        enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) { [mine addObject:c]; }];
    [[PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum subtype:PHAssetCollectionSubtypeAlbumCloudShared options:nil]
        enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) { [shared addObject:c]; }];
    NSComparator byName = ^NSComparisonResult(PHAssetCollection *x, PHAssetCollection *y) {
        return [x.localizedTitle localizedCaseInsensitiveCompare:y.localizedTitle];
    };
    [mine sortUsingComparator:byName];
    [shared sortUsingComparator:byName];
    NSMutableArray *sections = [NSMutableArray arrayWithObject:@{@"title": @"Library", @"items": lib}];
    if (mine.count) [sections addObject:@{@"title": @"My Albums", @"items": mine}];
    if (shared.count) [sections addObject:@{@"title": @"Shared Albums", @"items": shared}];
    self.sections = sections;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tv { return (NSInteger)self.sections.count; }
- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)sec { return [self.sections[sec][@"items"] count]; }
- (NSString *)tableView:(UITableView *)tv titleForHeaderInSection:(NSInteger)sec { return self.sections[sec][@"title"]; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    UITableViewCell *cell = [tv dequeueReusableCellWithIdentifier:@"a"] ?: [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleValue1 reuseIdentifier:@"a"];
    cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
    id item = self.sections[ip.section][@"items"][ip.row];
    PHAssetCollection *c = [item isKindOfClass:PHAssetCollection.class] ? item : nil;
    cell.textLabel.text = c ? c.localizedTitle : @"All Photos";
    NSString *key = c ? c.localIdentifier : @"all";
    NSNumber *n = self.counts[key];
    PHFetchOptions *o = [PHFetchOptions new];
    o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
    PHFetchResult<PHAsset *> *r = c ? [PHAsset fetchAssetsInAssetCollection:c options:o] : SWFetch(NO, nil);
    if (!n) { n = @(r.count); self.counts[key] = n; }
    cell.detailTextLabel.text = SWFormatCount(n.unsignedIntegerValue);
    // The newest photo as the album's picture.
    UIGraphicsImageRenderer *blank = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(48, 48)];
    cell.imageView.image = [blank imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [UIColor.tertiarySystemFillColor setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 48, 48) cornerRadius:8] fill];
    }];
    cell.tag = ip.section * 100000 + ip.row;
    PHAsset *first = r.firstObject;
    if (first) {
        PHImageRequestOptions *io = [PHImageRequestOptions new];
        io.networkAccessAllowed = YES;
        io.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
        NSInteger tag = cell.tag;
        __weak UITableViewCell *wc = cell;
        CGFloat px = 48 * UIScreen.mainScreen.scale;
        [PHImageManager.defaultManager requestImageForAsset:first targetSize:CGSizeMake(px, px) contentMode:PHImageContentModeAspectFill
            options:io resultHandler:^(UIImage *img, NSDictionary *info) {
                if (!img) return;
                UIImage *round = [blank imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
                    [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, 48, 48) cornerRadius:8] addClip];
                    CGFloat s = MAX(48 / img.size.width, 48 / img.size.height);
                    CGSize d = CGSizeMake(img.size.width * s, img.size.height * s);
                    [img drawInRect:CGRectMake((48 - d.width) / 2, (48 - d.height) / 2, d.width, d.height)];
                }];
                dispatch_async(dispatch_get_main_queue(), ^{ if (wc.tag == tag) { wc.imageView.image = round; [wc setNeedsLayout]; } });
            }];
    }
    return cell;
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    [tv deselectRowAtIndexPath:ip animated:YES];
    id item = self.sections[ip.section][@"items"][ip.row];
    SWAlbumBrowserViewController *b = [SWAlbumBrowserViewController new];
    if (![item isKindOfClass:PHAssetCollection.class]) b.cameraRoll = YES;
    else if (((PHAssetCollection *)item).assetCollectionSubtype == PHAssetCollectionSubtypeAlbumCloudShared)
        b.album = ((PHAssetCollection *)item).localizedTitle; // shared: members button and waiting photos too
    else b.collection = item;
    [self.navigationController pushViewController:b animated:YES];
}
@end

#pragma mark - Shared Albums screen (edit before posting)

@interface SWQueueHeader : UICollectionReusableView
@property (nonatomic, strong) UILabel *title;
@property (nonatomic, strong) UIButton *post, *people;
@property (nonatomic, copy) NSString *album;
@end

@implementation SWQueueHeader
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.backgroundColor = UIColor.systemBackgroundColor;
        _title = [UILabel new];
        _title.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
        _title.adjustsFontSizeToFitWidth = YES;
        _title.minimumScaleFactor = 0.7;
        [self addSubview:_title];
        _post = SWMakePill(@"paperplane.fill", UIColor.systemBlueColor);
        _post.layer.shadowOpacity = 0;
        _post.contentEdgeInsets = UIEdgeInsetsMake(7, 12, 7, 16);
        [_post setTitle:@"Post" forState:UIControlStateNormal];
        [self addSubview:_post];
        _people = [UIButton buttonWithType:UIButtonTypeSystem];
        _people.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        _people.contentHorizontalAlignment = UIControlContentHorizontalAlignmentLeft;
        [self addSubview:_people];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize ps = [self.post sizeThatFits:CGSizeMake(200, 40)];
    CGFloat right = self.bounds.size.width - 16 - self.safeAreaInsets.right;
    self.post.frame = CGRectMake(right - ps.width, (self.bounds.size.height - ps.height) / 2 + 4, ps.width, ps.height);
    self.post.layer.cornerRadius = ps.height / 2;
    CGFloat left = 16 + self.safeAreaInsets.left;
    CGFloat tw = CGRectGetMinX(self.post.frame) - 12 - left;
    if (self.people.hidden) self.title.frame = CGRectMake(left, 8, tw, self.bounds.size.height - 8);
    else {
        self.title.frame = CGRectMake(left, 12, tw, 26);
        self.people.frame = CGRectMake(left, 38, tw, 22);
    }
}
@end

@interface SWQueueViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) NSArray<NSString *> *albums;
@property (nonatomic, strong) NSDictionary<NSString *, NSArray<PHAsset *> *> *assets;
@property (nonatomic, strong) NSSet<NSString *> *dupes;                       // queued photos already in their album
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *peopleLines;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic) BOOL selecting;
@property (nonatomic, strong) UIBarButtonItem *moveItem, *keepItem, *deleteItem;
@end

@implementation SWQueueViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Shared Albums";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 2;
    self.layout.minimumLineSpacing = 2;
    self.layout.sectionInset = UIEdgeInsetsMake(0, 0, 16, 0);
    self.layout.sectionHeadersPinToVisibleBounds = YES;
    self.collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:self.layout];
    self.collectionView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    [self.collectionView registerClass:SWThumbCell.class forCellWithReuseIdentifier:@"t"];
    [self.collectionView registerClass:SWQueueHeader.class forSupplementaryViewOfKind:UICollectionElementKindSectionHeader withReuseIdentifier:@"h"];
    [self.view addSubview:self.collectionView];

    self.emptyLabel = [UILabel new];
    self.emptyLabel.text = @"Nothing waiting.\n\nSwipe a photo down to add it to a shared album.";
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
    self.emptyLabel.textColor = UIColor.secondaryLabelColor;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];
    [NSLayoutConstraint activateConstraints:@[
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.centerYAnchor],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.trailingAnchor constant:-32],
    ]];

    self.moveItem = [[UIBarButtonItem alloc] initWithTitle:@"Move…" style:UIBarButtonItemStylePlain target:self action:@selector(bulkMove:)];
    self.keepItem = [[UIBarButtonItem alloc] initWithTitle:@"Don't Share" style:UIBarButtonItemStylePlain target:self action:@selector(bulkKeep)];
    self.deleteItem = [[UIBarButtonItem alloc] initWithTitle:@"Delete" style:UIBarButtonItemStylePlain target:self action:@selector(bulkDelete)];
    self.deleteItem.tintColor = UIColor.systemRedColor;
    UIBarButtonItem *flex = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemFlexibleSpace target:nil action:nil];
    self.toolbarItems = @[self.moveItem, flex, self.keepItem, flex, self.deleteItem];
    [self reloadQueue];
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    [self.navigationController setToolbarHidden:YES animated:animated];
}

#pragma mark Select mode

- (void)updateSelectUI {
    SWNavItem(self).rightBarButtonItem = self.albums.count == 0 ? nil
        : SWSelectItem(self, @selector(toggleSelect), self.selecting);
    NSUInteger n = self.collectionView.indexPathsForSelectedItems.count;
    self.title = self.selecting ? (n ? [NSString stringWithFormat:@"%@ Selected", SWFormatCount(n)] : @"Select Photos") : @"Shared Albums";
    self.moveItem.enabled = self.keepItem.enabled = self.deleteItem.enabled = n > 0;
    if (self.parentViewController && self.parentViewController != self.navigationController)
        self.parentViewController.toolbarItems = self.toolbarItems;
    [self.navigationController setToolbarHidden:!self.selecting animated:YES];
    for (UICollectionReusableView *v in [self.collectionView visibleSupplementaryViewsOfKind:UICollectionElementKindSectionHeader]) {
        if ([v isKindOfClass:SWQueueHeader.class]) [self configureHeaderButton:(SWQueueHeader *)v];
    }
}

- (void)toggleSelect {
    self.selecting = !self.selecting;
    if (!objc_getAssociatedObject(self, "drag")) {
        __weak typeof(self) w = self;
        objc_setAssociatedObject(self, "drag", [SWDragSelect attachTo:self.collectionView active:^BOOL{ return w.selecting; }
            changed:^{ [w updateSelectUI]; }], OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    for (NSIndexPath *ip in self.collectionView.indexPathsForSelectedItems) [self.collectionView deselectItemAtIndexPath:ip animated:NO];
    self.collectionView.allowsMultipleSelection = self.selecting;
    for (UICollectionViewCell *c in self.collectionView.visibleCells) if ([c isKindOfClass:SWThumbCell.class]) ((SWThumbCell *)c).selectable = self.selecting;
    [self updateSelectUI];
}

- (BOOL)sectionFullySelected:(NSInteger)section {
    NSInteger n = [self.collectionView numberOfItemsInSection:section];
    NSInteger sel = 0;
    for (NSIndexPath *ip in self.collectionView.indexPathsForSelectedItems) if (ip.section == section) sel++;
    return n > 0 && sel == n;
}

- (void)configureHeaderButton:(SWQueueHeader *)h {
    NSInteger section = [self.albums indexOfObject:h.album];
    if (section == NSNotFound) return;
    [h.post removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
    if (self.selecting) {
        [h.post setImage:nil forState:UIControlStateNormal];
        [h.post setTitle:[self sectionFullySelected:section] ? @"Deselect All" : @"Select All" forState:UIControlStateNormal];
        h.post.backgroundColor = UIColor.secondarySystemFillColor;
        [h.post setTitleColor:UIColor.systemBlueColor forState:UIControlStateNormal];
        [h.post addTarget:self action:@selector(selectAllTapped:) forControlEvents:UIControlEventTouchUpInside];
    } else {
        BOOL hidden = [h.album isEqualToString:SWHiddenKey];
        [h.post setImage:[UIImage systemImageNamed:hidden ? @"eye.slash.fill" : @"paperplane.fill"] forState:UIControlStateNormal];
        [h.post setTitle:hidden ? @"Hide" : @"Post" forState:UIControlStateNormal];
        h.post.backgroundColor = hidden ? UIColor.systemGrayColor : UIColor.systemBlueColor;
        [h.post setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
        [h.post addTarget:self action:@selector(postTapped:) forControlEvents:UIControlEventTouchUpInside];
    }
    [h setNeedsLayout];
}

- (void)selectAllTapped:(UIButton *)b {
    SWQueueHeader *h = (SWQueueHeader *)b.superview;
    NSInteger section = [self.albums indexOfObject:h.album];
    if (section == NSNotFound) return;
    BOOL all = [self sectionFullySelected:section];
    NSInteger n = [self.collectionView numberOfItemsInSection:section];
    for (NSInteger i = 0; i < n; i++) {
        NSIndexPath *ip = [NSIndexPath indexPathForItem:i inSection:section];
        if (all) [self.collectionView deselectItemAtIndexPath:ip animated:NO];
        else [self.collectionView selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
    }
    [self updateSelectUI];
}

- (NSArray<NSString *> *)selectedIDs {
    NSMutableArray *ids = [NSMutableArray array];
    for (NSIndexPath *ip in self.collectionView.indexPathsForSelectedItems)
        [ids addObject:self.assets[self.albums[ip.section]][ip.item].localIdentifier];
    return ids;
}

- (void)finishBulk {
    [SWStore.shared save];
    self.selecting = NO;
    self.collectionView.allowsMultipleSelection = NO;
    [self reloadQueue];
}

- (void)bulkMove:(UIBarButtonItem *)item {
    NSArray<NSString *> *ids = [self selectedIDs];
    if (!ids.count) return;
    __weak typeof(self) w = self;
    [SWSharedPoster pickAlbumFrom:self source:nil title:[NSString stringWithFormat:@"Move %@ to…", SWPlural(ids.count, @"photo")] done:^(NSString *to) {
        if (!to) return;
        for (NSString *ident in ids) [SWStore.shared queue:ident album:to];
        [w finishBulk];
    }];
}

- (void)bulkKeep {
    SWStore *s = SWStore.shared;
    for (NSString *ident in [self selectedIDs]) { [s unqueue:ident]; [s.kept addObject:ident]; }
    [self finishBulk];
}

- (void)bulkDelete {
    SWStore *s = SWStore.shared;
    for (NSString *ident in [self selectedIDs]) { [s unqueue:ident]; [s.kept removeObject:ident]; [s.trash addObject:ident]; }
    [self finishBulk];
}

- (void)collectionView:(UICollectionView *)cv didDeselectItemAtIndexPath:(NSIndexPath *)ip {
    if (self.selecting) [self updateSelectUI];
}

- (void)reloadQueue {
    SWStore *s = SWStore.shared;
    NSMutableArray<NSString *> *all = [NSMutableArray array];
    for (NSString *name in s.queuedAlbums) [all addObjectsFromArray:s.albums[name].array];
    PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:all options:nil];
    NSMutableDictionary<NSString *, PHAsset *> *byID = [NSMutableDictionary dictionary];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { byID[a.localIdentifier] = a; }];
    // Drop anything that's no longer in the library.
    for (NSString *ident in all) if (!byID[ident]) [s unqueue:ident];
    [s save];

    NSMutableDictionary *assets = [NSMutableDictionary dictionary];
    for (NSString *name in s.queuedAlbums) {
        NSMutableArray *list = [NSMutableArray array];
        for (NSString *ident in s.albums[name]) if (byID[ident]) [list addObject:byID[ident]];
        assets[name] = list;
    }
    self.albums = s.queuedAlbums;
    self.assets = assets;
    if (!self.dupes) self.dupes = [NSSet set];
    if (!self.peopleLines) self.peopleLines = @{};
    // The screen shows right away; copies already in each album and who's in it fill in after.
    NSDictionary *queuedAssets = self.assets; // the same object, so a reload can tell these results are stale
    NSArray *albumNames = [self.albums copy];
    __weak typeof(self) w = self;
    dispatch_async(SWHashQueue(), ^{
        NSMutableSet *known = [NSMutableSet set];
        NSMutableDictionary *people = [NSMutableDictionary dictionary];
        for (NSString *name in albumNames) {
            if ([name isEqualToString:SWHiddenKey]) continue;
            @autoreleasepool {
                NSArray<PHAsset *> *inAlbum = SWSharedAlbumAssets(name);
                for (PHAsset *a in queuedAssets[name]) if (SWCopyInAlbum(a, inAlbum)) [known addObject:a.localIdentifier];
                people[name] = SWPeopleLine(SWAlbumPeople(name));
            }
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!w || w.assets != queuedAssets) return;
            w.dupes = [known copy];
            w.peopleLines = people;
            [w.collectionView reloadData];
        });
        // Then photos that look like something already in the album.
        NSMutableSet *more = [NSMutableSet set];
        for (NSString *name in queuedAssets) {
            if ([name isEqualToString:SWHiddenKey]) continue;
            for (PHAsset *a in queuedAssets[name]) {
                if ([known containsObject:a.localIdentifier]) continue;
                @autoreleasepool { if (SWLooksLikeIn(a, name)) [more addObject:a.localIdentifier]; }
            }
        }
        if (!more.count) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!w || w.assets != queuedAssets) return;
            w.dupes = [w.dupes setByAddingObjectsFromSet:more];
            [w.collectionView reloadData];
        });
    });
    self.emptyLabel.hidden = self.albums.count > 0;
    if (!self.albums.count) { self.selecting = NO; self.collectionView.allowsMultipleSelection = NO; }
    [self.collectionView reloadData];
    [self.collectionView layoutIfNeeded];
    [self updateSelectUI];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width - self.view.safeAreaInsets.left - self.view.safeAreaInsets.right;
    if (w <= 0) return;
    NSInteger cols = w > 600 ? 6 : 4;
    CGFloat side = floor((w - 2 * (cols - 1)) / cols);
    if (!CGSizeEqualToSize(self.layout.itemSize, CGSizeMake(side, side))) self.layout.itemSize = CGSizeMake(side, side);
    self.layout.headerReferenceSize = CGSizeMake(self.collectionView.bounds.size.width, 68);
}

- (NSInteger)numberOfSectionsInCollectionView:(UICollectionView *)cv { return self.albums.count; }
- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section {
    return self.assets[self.albums[section]].count;
}

- (void)peopleTapped:(UIButton *)b {
    for (UIView *v = b.superview; v; v = v.superview)
        if ([v isKindOfClass:SWQueueHeader.class]) { SWShowPeople(self, ((SWQueueHeader *)v).album); return; }
}

- (UICollectionReusableView *)collectionView:(UICollectionView *)cv viewForSupplementaryElementOfKind:(NSString *)kind atIndexPath:(NSIndexPath *)ip {
    SWQueueHeader *h = [cv dequeueReusableSupplementaryViewOfKind:kind withReuseIdentifier:@"h" forIndexPath:ip];
    NSString *album = self.albums[ip.section];
    h.album = album;
    h.title.text = [NSString stringWithFormat:@"%@  ·  %@", SWAlbumName(album), SWFormatCount(self.assets[album].count)];
    BOOL hidden = [album isEqualToString:SWHiddenKey];
    h.people.hidden = hidden;
    if (!hidden) {
        NSUInteger dupes = 0;
        for (PHAsset *a in self.assets[album]) if ([self.dupes containsObject:a.localIdentifier]) dupes++;
        NSString *line = self.peopleLines[album] ?: @"";
        if (dupes) line = [NSString stringWithFormat:@"⚠︎ %@ already there  ·  %@", SWFormatCount(dupes), line];
        NSMutableAttributedString *t = [[NSMutableAttributedString alloc] initWithAttributedString:
            SWSymbolText(@"person.2.fill", line, [UIFont systemFontOfSize:13 weight:UIFontWeightMedium], UIColor.secondaryLabelColor)];
        [t appendAttributedString:[[NSAttributedString alloc] initWithString:@" "]];
        [t appendAttributedString:SWSymbolText(@"chevron.right", @"", [UIFont systemFontOfSize:10 weight:UIFontWeightBold], UIColor.tertiaryLabelColor)];
        [h.people setAttributedTitle:t forState:UIControlStateNormal];
        [h.people removeTarget:nil action:NULL forControlEvents:UIControlEventAllEvents];
        [h.people addTarget:self action:@selector(peopleTapped:) forControlEvents:UIControlEventTouchUpInside];
    }
    [h setNeedsLayout];
    [self configureHeaderButton:h];
    return h;
}

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWThumbCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"t" forIndexPath:ip];
    PHAsset *a = self.assets[self.albums[ip.section]][ip.item];
    cell.assetID = a.localIdentifier;
    cell.imageView.image = nil;
    cell.badge.attributedText = SWThumbBadge(a);
    BOOL dupe = [self.dupes containsObject:a.localIdentifier];
    cell.albumTag.text = dupe ? @" Already there " : nil;
    cell.albumTag.backgroundColor = [UIColor.systemOrangeColor colorWithAlphaComponent:0.95];
    cell.selectable = self.selecting;
    cell.selected = [cv.indexPathsForSelectedItems containsObject:ip];
    [cell setNeedsLayout];
    CGFloat px = self.layout.itemSize.width * UIScreen.mainScreen.scale;
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.resizeMode = PHImageRequestOptionsResizeModeFast;
    NSString *ident = a.localIdentifier;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(px, px)
        contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if ([cell.assetID isEqualToString:ident] && img) cell.imageView.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    if (self.selecting) { [self updateSelectUI]; return; }
    [cv deselectItemAtIndexPath:ip animated:NO];
    NSString *album = self.albums[ip.section];
    PHAsset *a = self.assets[album][ip.item];
    NSString *ident = a.localIdentifier;
    SWStore *s = SWStore.shared;
    UIView *cell = [cv cellForItemAtIndexPath:ip] ?: self.view;
    __weak typeof(self) w = self;

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:nil
        message:[NSString stringWithFormat:@"Waiting to go into “%@”", SWAlbumName(album)] preferredStyle:UIAlertControllerStyleActionSheet];
    [ac addAction:[UIAlertAction actionWithTitle:@"Move to another album…" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [SWSharedPoster pickAlbumFrom:w source:cell title:@"Move it to…" done:^(NSString *to) {
            if (!to || [to isEqualToString:album]) return;
            [s queue:ident album:to];
            [s save];
            [w reloadQueue];
        }];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Don't share it (keep it)" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        [s unqueue:ident];
        [s.kept addObject:ident];
        [s save];
        [w reloadQueue];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Delete it instead" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        [s unqueue:ident];
        [s.kept removeObject:ident];
        [s.trash addObject:ident];
        [s save];
        [w reloadQueue];
    }]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    ac.popoverPresentationController.sourceView = cell;
    ac.popoverPresentationController.sourceRect = cell.bounds;
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)postTapped:(UIButton *)b {
    SWQueueHeader *h = (SWQueueHeader *)b.superview;
    if (![h isKindOfClass:SWQueueHeader.class] || !h.album) return;
    __weak typeof(self) w = self;
    if ([h.album isEqualToString:SWHiddenKey]) { [SWSharedPoster hideQueuedFrom:self done:^{ [w reloadQueue]; }]; return; }
    [SWSharedPoster postAlbum:h.album from:self source:b done:^{ [w reloadQueue]; }];
}
@end

#pragma mark - Swipe screen

// One "bucket" in the swipe-up tray: a shared album (with its latest photo), or New / More.
typedef NS_ENUM(NSInteger, SWBucketKind) { SWBucketAlbum, SWBucketNew, SWBucketMore };

#pragma mark - To Delete + Shared Albums, one screen

@interface SWInboxViewController : UIViewController
@property (nonatomic) NSInteger tab;
@property (nonatomic, strong) UISegmentedControl *seg;
@property (nonatomic, strong) UIViewController *child;
+ (instancetype)withTab:(NSInteger)tab;
@end

@implementation SWInboxViewController
+ (instancetype)withTab:(NSInteger)tab { SWInboxViewController *v = [self new]; v.tab = tab; return v; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.seg = [[UISegmentedControl alloc] initWithItems:@[@"Delete", @"Shared"]];
    self.seg.selectedSegmentIndex = self.tab;
    UIFont *f = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    [self.seg setTitleTextAttributes:@{NSFontAttributeName: f, NSForegroundColorAttributeName: UIColor.secondaryLabelColor} forState:UIControlStateNormal];
    [self.seg setTitleTextAttributes:@{NSFontAttributeName: f, NSForegroundColorAttributeName: UIColor.whiteColor} forState:UIControlStateSelected];
    self.seg.frame = CGRectMake(0, 0, 270, 34);
    [self.seg addTarget:self action:@selector(switched) forControlEvents:UIControlEventValueChanged];
    self.navigationItem.titleView = self.seg;
    [self show:self.tab];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateCounts];
}

- (void)updateCounts {
    // Red when you're on To Delete, blue on Shared Albums.
    self.seg.selectedSegmentTintColor = self.tab == 0 ? UIColor.systemRedColor : UIColor.systemBlueColor;
}

- (void)switched { [self show:self.seg.selectedSegmentIndex]; }

- (void)show:(NSInteger)tab {
    self.tab = tab;
    if (self.child) {
        [self.child willMoveToParentViewController:nil];
        [self.child.view removeFromSuperview];
        [self.child removeFromParentViewController];
    }
    self.navigationItem.rightBarButtonItem = nil;
    self.toolbarItems = nil;
    [self.navigationController setToolbarHidden:YES animated:NO];
    UIViewController *c = tab == 0 ? [SWReviewViewController new] : [SWQueueViewController new];
    [self addChildViewController:c];
    c.view.frame = self.view.bounds;
    c.view.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.view addSubview:c.view];
    [c didMoveToParentViewController:self];
    self.child = c;
    [UIView animateWithDuration:0.2 animations:^{ [self updateCounts]; }];
}
@end

@interface SWBucket : UIControl
@property (nonatomic) SWBucketKind kind;
@property (nonatomic, copy) NSString *album;
@property (nonatomic, strong) UIImageView *thumb;
@property (nonatomic, strong) UILabel *nameLabel, *countLabel, *dateLabel;
@property (nonatomic) BOOL filled; // thumbnail, dates and copy check loaded
@end

@implementation SWBucket
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _thumb = [[UIImageView alloc] initWithFrame:CGRectMake(0, 0, 76, 76)];
        _thumb.contentMode = UIViewContentModeScaleAspectFill;
        _thumb.clipsToBounds = YES;
        _thumb.layer.cornerRadius = 16;
        _thumb.backgroundColor = UIColor.tertiarySystemFillColor;
        _thumb.tintColor = UIColor.systemBlueColor;
        _thumb.userInteractionEnabled = NO;
        [self addSubview:_thumb];

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(-4, 80, 84, 18)];
        _nameLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.textColor = UIColor.labelColor;
        [self addSubview:_nameLabel];

        _dateLabel = [[UILabel alloc] initWithFrame:CGRectMake(-6, 97, 88, 15)];
        _dateLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightMedium];
        _dateLabel.textAlignment = NSTextAlignmentCenter;
        _dateLabel.textColor = UIColor.secondaryLabelColor;
        [self addSubview:_dateLabel];

        _countLabel = [UILabel new];
        _countLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightBold];
        _countLabel.textColor = UIColor.whiteColor;
        _countLabel.backgroundColor = UIColor.systemBlueColor;
        _countLabel.textAlignment = NSTextAlignmentCenter;
        _countLabel.clipsToBounds = YES;
        _countLabel.layer.cornerRadius = 10;
        _countLabel.hidden = YES;
        [self addSubview:_countLabel];
    }
    return self;
}
- (void)setCount:(NSUInteger)n {
    self.countLabel.hidden = n == 0;
    self.countLabel.text = SWFormatCount(n);
    CGSize s = [self.countLabel sizeThatFits:CGSizeMake(60, 20)];
    CGFloat w = MAX(20, s.width + 10);
    self.countLabel.frame = CGRectMake(76 - w + 6, -6, w, 20);
}
- (void)setHighlighted:(BOOL)h {
    [super setHighlighted:h];
    [UIView animateWithDuration:0.12 animations:^{ self.transform = h ? CGAffineTransformMakeScale(0.92, 0.92) : CGAffineTransformIdentity; }];
}
@end

// The photo to show on an album's bucket: the last one sent there from Sweep, else the newest in the album.
static PHAsset *SWBucketThumbAsset(NSString *album) {
    NSString *last = SWStore.shared.lastPhoto[album];
    if (last) {
        PHAsset *a = [PHAsset fetchAssetsWithLocalIdentifiers:@[last] options:nil].firstObject;
        if (a) return a;
    }
    __block PHAsset *best = nil;
    [SWCollectionsNamed(album) enumerateObjectsUsingBlock:^(PHAssetCollection *c, NSUInteger i, BOOL *stop) {
        PHFetchOptions *o = [PHFetchOptions new];
        o.sortDescriptors = @[[NSSortDescriptor sortDescriptorWithKey:@"creationDate" ascending:NO]];
        o.fetchLimit = 1;
        PHAsset *a = [PHAsset fetchAssetsInAssetCollection:c options:o].firstObject;
        if (a && (!best || [a.creationDate compare:best.creationDate] == NSOrderedDescending)) best = a;
    }];
    return best;
}

@interface SWSwipeViewController : UIViewController <UIGestureRecognizerDelegate>
@property (nonatomic, strong) SWCategory *category;
@property (nonatomic, strong) NSArray<PHAsset *> *queue;
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *captions;
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *history;
@property (nonatomic) NSUInteger carriedKept, carriedLater;
@property (nonatomic, strong) SWCardView *topCard;
@property (nonatomic, strong) SWCardView *backCard;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UIButton *postButton;
@property (nonatomic, strong) UIStackView *topBar;
// Swipe-up tray
@property (nonatomic, strong) UIControl *dim;
@property (nonatomic, strong) UIVisualEffectView *tray;
@property (nonatomic, strong) UILabel *trayTitle;
@property (nonatomic, strong) UIView *glow;
@property (nonatomic, strong) CAGradientLayer *glowLayer;
@property (nonatomic) BOOL pastLine;
@property (nonatomic, strong) UIButton *toast;
@property (nonatomic, strong) UIStackView *statusStack;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSDictionary *> *statusItems;
@property (nonatomic, copy) NSString *pendingPulse;
@property (nonatomic, strong) UIView *zoomDim;
@property (nonatomic) NSUInteger zoomIndex;
@property (nonatomic, strong) UIScrollView *trayScroll;
@property (nonatomic) BOOL picking;
@property (nonatomic, strong) UILabel *hoverDate;
@property (nonatomic, strong) UIStackView *buttons;
@property (nonatomic, strong) UIButton *deleteButton, *undoButton, *shareButton, *keepButton;
@property (nonatomic, strong) UIStackView *quickBar;
@property (nonatomic, strong) NSArray<UIButton *> *quickButtons;
@property (nonatomic, strong) UIPanGestureRecognizer *panGR;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSArray<PHAsset *> *> *albumCache;
@property (nonatomic) CGRect cardRect;
@property (nonatomic) BOOL animating, dragging, loading, reloadOnAppear, loadedOnce;
@end

@implementation SWSwipeViewController

- (UIButton *)buttonWithSymbol:(NSString *)name color:(UIColor *)color size:(CGFloat)size action:(SEL)action {
    UIButton *b = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:size weight:UIImageSymbolWeightRegular];
    [b setImage:[UIImage systemImageNamed:name withConfiguration:cfg] forState:UIControlStateNormal];
    b.tintColor = color;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return b;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = self.category.title;
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.history = [NSMutableArray array];
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.statusLabel = [UILabel new];
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleSubheadline];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusLabel.userInteractionEnabled = YES;
    [self.statusLabel addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(statusTapped)]];
    [self.view addSubview:self.statusLabel];

    // Counts as icons: photos to go, kept and later (this session), to delete, waiting for albums.
    self.statusItems = [NSMutableDictionary dictionary];
    self.statusStack = [UIStackView new];
    self.statusStack.axis = UILayoutConstraintAxisHorizontal;
    self.statusStack.spacing = 14;
    self.statusStack.alignment = UIStackViewAlignmentCenter;
    self.statusStack.translatesAutoresizingMaskIntoConstraints = NO;
    self.statusStack.hidden = YES;
    NSArray *defs = @[@[@"left", @"photo.on.rectangle.angled", UIColor.secondaryLabelColor],
                      @[@"kept", @"checkmark.circle.fill", UIColor.systemGreenColor],
                      @[@"later", @"clock.fill", SWHex(0xFFB340)],
                      @[@"trash", @"trash.fill", UIColor.systemRedColor],
                      @[@"plane", @"paperplane.fill", UIColor.systemBlueColor]];
    for (NSArray *d in defs) {
        UIImageView *iv = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:d[1] withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightSemibold]]];
        iv.tintColor = d[2];
        iv.contentMode = UIViewContentModeCenter;
        UILabel *l = [UILabel new];
        l.font = [UIFont monospacedDigitSystemFontOfSize:16 weight:UIFontWeightSemibold];
        l.textColor = d[2];
        UIStackView *item = [[UIStackView alloc] initWithArrangedSubviews:@[iv, l]];
        item.spacing = 6;
        item.alignment = UIStackViewAlignmentCenter;
        item.layoutMargins = UIEdgeInsetsMake(6, 6, 6, 6); // a bigger target to tap
        item.layoutMarginsRelativeArrangement = YES;
        [self.statusStack addArrangedSubview:item];
        item.accessibilityIdentifier = d[0];
        [item addGestureRecognizer:[[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(statusItemTapped:)]];
        self.statusItems[d[0]] = @{@"v": item, @"i": iv, @"l": l, @"c": d[2]};
    }
    [self.view addSubview:self.statusStack];
    [NSLayoutConstraint activateConstraints:@[
        [self.statusStack.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.statusStack.centerYAnchor constraintEqualToAnchor:self.statusLabel.centerYAnchor],
    ]];

    self.emptyLabel = [UILabel new];
    self.emptyLabel.numberOfLines = 0;
    self.emptyLabel.textAlignment = NSTextAlignmentCenter;
    self.emptyLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
    self.emptyLabel.textColor = UIColor.secondaryLabelColor;
    self.emptyLabel.hidden = YES;
    self.emptyLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.emptyLabel];

    self.deleteButton = [self buttonWithSymbol:@"xmark.circle.fill" color:UIColor.systemRedColor size:56 action:@selector(deleteTapped)];
    self.undoButton = [self buttonWithSymbol:@"arrow.uturn.backward.circle.fill" color:UIColor.systemGrayColor size:38 action:@selector(undo)];
    self.shareButton = [self buttonWithSymbol:@"person.2.circle.fill" color:UIColor.systemBlueColor size:38 action:@selector(shareTapped)];
    self.keepButton = [self buttonWithSymbol:@"checkmark.circle.fill" color:UIColor.systemGreenColor size:56 action:@selector(keepTapped)];
    self.buttons = [[UIStackView alloc] initWithArrangedSubviews:@[self.deleteButton, self.undoButton, self.shareButton, self.keepButton]];
    self.buttons.axis = UILayoutConstraintAxisHorizontal;
    self.buttons.alignment = UIStackViewAlignmentCenter;
    self.buttons.spacing = 30;
    self.buttons.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.buttons];

    // One-tap drops into the last two albums used with swipe down.
    NSMutableArray<UIButton *> *quick = [NSMutableArray array];
    for (NSInteger i = 0; i < 2; i++) {
        UIButton *b = SWMakePill(@"person.2.fill", UIColor.secondarySystemBackgroundColor);
        b.layer.shadowOpacity = 0;
        b.tintColor = UIColor.systemBlueColor;
        [b setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        b.titleLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        b.contentEdgeInsets = UIEdgeInsetsMake(10, 12, 10, 18);
        b.tag = i;
        [b addTarget:self action:@selector(quickTapped:) forControlEvents:UIControlEventTouchUpInside];
        [quick addObject:b];
    }
    self.quickButtons = quick;
    self.quickBar = [[UIStackView alloc] initWithArrangedSubviews:quick];
    self.quickBar.axis = UILayoutConstraintAxisHorizontal;
    self.quickBar.distribution = UIStackViewDistributionFillEqually;
    self.quickBar.spacing = 10;
    self.quickBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.quickBar];

    self.postButton = SWMakePill(@"paperplane.fill", UIColor.systemBlueColor);
    [self.postButton addTarget:self action:@selector(postShared) forControlEvents:UIControlEventTouchUpInside];

    self.topBar = [[UIStackView alloc] initWithArrangedSubviews:@[self.postButton]];
    self.topBar.axis = UILayoutConstraintAxisHorizontal;
    self.topBar.spacing = 10;
    self.topBar.alignment = UIStackViewAlignmentCenter;
    self.topBar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.topBar];

    self.backCard = [SWCardView new];
    self.topCard = [SWCardView new];
    [self.view addSubview:self.backCard];
    [self.view addSubview:self.topCard];
    self.backCard.hidden = self.topCard.hidden = YES;
    self.glow = [[UIView alloc] initWithFrame:self.view.bounds];
    self.glow.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.glow.userInteractionEnabled = NO;
    self.glow.alpha = 0;
    self.glowLayer = [CAGradientLayer layer];
    self.glowLayer.type = kCAGradientLayerRadial;
    [self.glow.layer addSublayer:self.glowLayer];
    [self.view addSubview:self.glow];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.statusLabel.topAnchor constraintEqualToAnchor:g.topAnchor constant:6],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:60],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-60],
        [self.topBar.topAnchor constraintEqualToAnchor:self.statusLabel.bottomAnchor constant:8],
        [self.topBar.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [self.topBar.leadingAnchor constraintGreaterThanOrEqualToAnchor:g.leadingAnchor constant:12],
        [self.buttons.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [self.buttons.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-14],
        [self.quickBar.bottomAnchor constraintEqualToAnchor:self.buttons.topAnchor constant:-12],
        [self.quickBar.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [self.quickBar.widthAnchor constraintEqualToConstant:MIN(UIScreen.mainScreen.bounds.size.width - 32, 440)],
        [self.quickBar.heightAnchor constraintEqualToConstant:42],
        [self.emptyLabel.centerYAnchor constraintEqualToAnchor:g.centerYAnchor constant:-30],
        [self.emptyLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:32],
        [self.emptyLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-32],
    ]];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(pan:)];
    pan.delegate = self;
    pan.maximumNumberOfTouches = 1;
    self.panGR = pan;
    [self.view addGestureRecognizer:pan];

    // Share as you go (Messages, AirDrop...) from the button on the photo; the photo stays where it is.
    for (SWCardView *c in @[self.topCard, self.backCard])
        [c.sendButton addTarget:self action:@selector(sendTapped) forControlEvents:UIControlEventTouchUpInside];

    // Swipe-up tray: the photo hovers small at the top, album buckets rise from the bottom.
    self.dim = [UIControl new];
    self.dim.backgroundColor = [UIColor colorWithWhite:0 alpha:0.45];
    self.dim.hidden = YES;
    [self.dim addTarget:self action:@selector(cancelPick) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.dim];

    self.tray = [[UIVisualEffectView alloc] initWithEffect:[UIBlurEffect effectWithStyle:UIBlurEffectStyleSystemThickMaterial]];
    self.tray.clipsToBounds = YES;
    self.tray.layer.cornerRadius = 24;
    self.tray.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    self.tray.hidden = YES;
    [self.view addSubview:self.tray];

    self.trayTitle = [UILabel new];
    self.trayTitle.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    self.trayTitle.textColor = UIColor.labelColor;
    self.trayTitle.textAlignment = NSTextAlignmentLeft;
    self.trayTitle.adjustsFontSizeToFitWidth = YES;
    self.trayTitle.minimumScaleFactor = 0.75;
    [self.tray.contentView addSubview:self.trayTitle];

    self.hoverDate = [UILabel new];
    self.hoverDate.font = [UIFont systemFontOfSize:20 weight:UIFontWeightBold];
    self.hoverDate.textColor = UIColor.whiteColor;
    self.hoverDate.textAlignment = NSTextAlignmentCenter;
    self.hoverDate.shadowColor = [UIColor colorWithWhite:0 alpha:0.6];
    self.hoverDate.shadowOffset = CGSizeMake(0, 1);
    self.hoverDate.hidden = YES;
    [self.view addSubview:self.hoverDate];

    self.trayScroll = [UIScrollView new];
    self.trayScroll.delegate = (id<UIScrollViewDelegate>)self;
    self.trayScroll.showsHorizontalScrollIndicator = NO;
    self.trayScroll.clipsToBounds = YES; // albums slide under the edge, never under the pinned Hidden
    self.trayScroll.alwaysBounceHorizontal = YES;
    self.trayScroll.clipsToBounds = NO;
    [self.tray.contentView addSubview:self.trayScroll];

    for (SWCardView *c in @[self.topCard, self.backCard]) {
        UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(cardTapped:)];
        tap.delegate = self;
        [c addGestureRecognizer:tap];
    }
    __weak typeof(self) wz = self;
    for (SWCardView *c in @[self.topCard, self.backCard]) {
        __weak SWCardView *wc = c;
        c.zoomBegan = ^{
            if (wc != wz.topCard || wz.picking || wz.animating) { [wc resetZoom:NO]; return; }
            // A second finger turns a drag into a zoom: put the card back first.
            wz.panGR.enabled = NO; wz.panGR.enabled = YES;
            wz.dragging = NO;
            wz.pastLine = NO;
            [wc setDrag:CGPointZero];
            wz.zoomIndex = [wz.view.subviews indexOfObject:wc];
            [wz.view bringSubviewToFront:wc];
            wz.zoomDim.frame = wz.view.bounds;
            wz.backCard.hidden = YES; // nothing behind the zoomed photo
            [UIView animateWithDuration:0.2 animations:^{
                wz.glow.alpha = 0;
                wc.layer.shadowOpacity = 0;
                [wz placeCard:wc back:NO];
                wz.backCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
                wz.zoomDim.alpha = 1;
                wz.navigationController.navigationBar.alpha = 0; // nothing but the photo while zooming
            }];
            [wz.view insertSubview:wz.zoomDim belowSubview:wc];
        };
        c.zoomEnded = ^{
            [UIView animateWithDuration:0.42 animations:^{ wz.zoomDim.alpha = 0; wc.layer.shadowOpacity = 0.22; wz.navigationController.navigationBar.alpha = 1; }];
        };
        c.zoomSettled = ^{
            // Put the card back in its place in the stack, so the top bar and counts sit above it again.
            NSUInteger i = wz.zoomIndex;
            if (i != NSNotFound && i < wz.view.subviews.count) [wz.view insertSubview:wc atIndex:(NSInteger)i];
            wz.zoomIndex = NSNotFound;
            wz.backCard.hidden = wz.backCard.asset == nil;
        };
    }
    self.zoomDim = [[UIView alloc] initWithFrame:self.view.bounds];
    self.zoomDim.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.zoomDim.backgroundColor = UIColor.blackColor;
    self.zoomDim.userInteractionEnabled = NO;
    self.zoomDim.alpha = 0;
    [self.view addSubview:self.zoomDim];
    self.zoomIndex = NSNotFound;

    [self refreshUI];
    [self reload];
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)g {
    if (g == self.panGR) return !self.picking && !self.topCard.zoomed; // the tray scrolls; cards don't move while choosing
    if ([g isKindOfClass:UIPinchGestureRecognizer.class]) return !self.picking && !self.animating && self.topCard.asset;
    return YES;
}

// The video seek bar gets its own touches, so scrubbing doesn't drag or tap the card.
- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g shouldReceiveTouch:(UITouch *)touch {
    return ![touch.view isDescendantOfView:self.topCard.seekBar];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)a shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)b {
    return (a == self.panGR && [b isKindOfClass:UIPinchGestureRecognizer.class]) || (b == self.panGR && [a isKindOfClass:UIPinchGestureRecognizer.class]);
}

- (void)cardPinched:(UIPinchGestureRecognizer *)g {
    if (g.state == UIGestureRecognizerStateBegan) {
        [UIView animateWithDuration:0.15 animations:^{ self.glow.alpha = 0; }];
        // A second finger turns a drag into a zoom: put the card back first.
        self.panGR.enabled = NO; self.panGR.enabled = YES;
        self.dragging = NO;
        [self.topCard setDrag:CGPointZero];
        [UIView animateWithDuration:0.2 animations:^{
            [self placeCard:self.topCard back:NO];
            self.backCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
        }];
    }
    [self.topCard pinch:g];
}

- (void)sendTapped {
    if (!self.topCard.asset || self.animating || self.picking) return;
    SWShareAssets(@[self.topCard.asset], self, self.topCard.sendButton);
}

// Photos in a shared album, cached while the tray is up.
- (NSArray<PHAsset *> *)albumAssets:(NSString *)album {
    if (!self.albumCache) self.albumCache = [NSMutableDictionary dictionary];
    if (!self.albumCache[album]) self.albumCache[album] = SWSharedAlbumAssets(album);
    return self.albumCache[album];
}

- (PHAsset *)copyOfTopIn:(NSString *)album {
    if ([album isEqualToString:SWHiddenKey] || !self.topCard.asset) return nil;
    return SWCopyInAlbum(self.topCard.asset, [self albumAssets:album]);
}

// Asks first when the album already has this photo: the same capture moment, or a photo that
// looks the same whatever its date. Shows both side by side.
- (void)checkDuplicate:(NSString *)album go:(dispatch_block_t)go {
    PHAsset *mine = self.topCard.asset;
    if (!mine || [album isEqualToString:SWHiddenKey]) { go(); return; }
    __block BOOL finished = NO;
    UIAlertController *wait = nil;
    if (!SWAlbumCheckIsQuick(album)) {
        wait = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Checking “%@”…", SWAlbumName(album)]
            message:@"Looking for this photo in the album. This is only slow the first time." preferredStyle:UIAlertControllerStyleAlert];
        [wait addAction:[UIAlertAction actionWithTitle:@"Skip the check" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
            if (finished) return;
            finished = YES;
            go();
        }]];
        [self presentViewController:wait animated:YES completion:nil];
    }
    __weak typeof(self) w = self;
    SWFindCopy(mine, album, ^(PHAsset *copy, BOOL exact) {
        if (finished) return;
        finished = YES;
        dispatch_block_t next = ^{
            if (w.topCard.asset != mine) return;
            if (!copy) { go(); return; }
            [w compare:mine with:copy exact:exact album:album go:go];
        };
        if (wait.presentingViewController) [wait dismissViewControllerAnimated:YES completion:next]; else next();
    });
}

- (void)compare:(PHAsset *)mine with:(PHAsset *)copy exact:(BOOL)exact album:(NSString *)album go:(dispatch_block_t)go {
    [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeWarning];
    SWCopyCompareViewController *c = [SWCopyCompareViewController new];
    c.mine = mine; c.theirs = copy; c.exact = exact; c.album = album;
    __weak typeof(self) w = self;
    c.choice = ^(NSInteger which) {
        if (which == 1) { go(); return; }
        if (which != 2) return;
        if (w.picking) {
            [w cancelPick];
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.45 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ [w commit:SWActionDelete]; });
        } else [w commit:SWActionDelete];
    };
    [self presentViewController:c animated:YES completion:nil];
}

- (void)flagBucket:(SWBucket *)b exact:(BOOL)exact {
    b.dateLabel.text = exact ? @"⚠︎ Already in" : @"⚠︎ Similar in";
    b.dateLabel.textColor = UIColor.systemOrangeColor;
    b.dateLabel.font = [UIFont systemFontOfSize:11 weight:UIFontWeightBold];
    b.thumb.layer.borderColor = UIColor.systemOrangeColor.CGColor;
    b.thumb.layer.borderWidth = 3;
}

- (void)viewDidAppear:(BOOL)animated {
    [super viewDidAppear:animated];
    if (!self.loading) self.topCard.active = YES;
}

- (void)viewWillDisappear:(BOOL)animated {
    [super viewWillDisappear:animated];
    self.topCard.active = NO;
    self.backCard.active = NO;
    [self.topCard resetZoom:NO];
    self.navigationController.navigationBar.alpha = 1;
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self refreshUI]; // the Shared Albums screen may have changed things
    if (self.reloadOnAppear) {
        self.reloadOnAppear = NO;
        [self reload];
    }
}

#pragma mark Layout

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    UIEdgeInsets in = self.view.safeAreaInsets;
    CGFloat top = CGRectGetMaxY(self.topBar.frame) + 14;
    CGFloat bottom = (self.quickBar.hidden ? CGRectGetMinY(self.buttons.frame) : CGRectGetMinY(self.quickBar.frame)) - 16;
    CGFloat width = MIN(self.view.bounds.size.width - in.left - in.right - 32, 620);
    CGFloat x = in.left + (self.view.bounds.size.width - in.left - in.right - width) / 2;
    CGRect r = CGRectMake(x, top, width, MAX(100, bottom - top));
    if (!CGRectEqualToRect(r, self.cardRect)) {
        self.cardRect = r;
        if (!self.animating && !self.dragging) {
            [self placeCard:self.topCard back:NO];
            [self placeCard:self.backCard back:YES];
        }
    }
}

- (CGPoint)cardCenter { return CGPointMake(CGRectGetMidX(self.cardRect), CGRectGetMidY(self.cardRect)); }

- (void)placeCard:(SWCardView *)c back:(BOOL)back {
    c.transform = CGAffineTransformIdentity;
    c.bounds = CGRectMake(0, 0, self.cardRect.size.width, self.cardRect.size.height);
    c.center = [self cardCenter];
    [c setDrag:CGPointZero];
    if (back) c.transform = CGAffineTransformMakeScale(0.94, 0.94);
}

#pragma mark Data

- (void)reload {
    self.loading = YES;
    self.statusLabel.text = @"Loading…";
    self.emptyLabel.hidden = YES;
    self.topCard.hidden = self.backCard.hidden = YES;
    [self refreshUI];
    SWStore *s = SWStore.shared;
    NSSet *kept = [NSSet setWithArray:s.kept.array];
    NSSet *trash = [NSSet setWithArray:s.trash.array];
    SWBuilder build = self.category.build;
    __weak typeof(self) w = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = build(kept, trash, ^(NSString *msg) {
            dispatch_async(dispatch_get_main_queue(), ^{ w.statusLabel.text = msg; });
        });
        dispatch_async(dispatch_get_main_queue(), ^{
            if (!w) return;
            w.queue = res[@"queue"];
            w.captions = res[@"captions"];
            w.index = 0;
            for (NSDictionary *h in w.history) {
                SWAction act = [h[@"action"] integerValue];
                if (act == SWActionKeep) w.carriedKept++;
                if (act == SWActionSkip) w.carriedLater++;
            }
            [w.history removeAllObjects];
            w.loading = NO;
            w.loadedOnce = YES;
            [w placeCard:w.topCard back:NO];
            [w placeCard:w.backCard back:YES];
            [w.view insertSubview:w.topCard aboveSubview:w.backCard];
            [w.topCard showAsset:[w assetAt:0] caption:[w captionAt:0]];
            [w.backCard showAsset:[w assetAt:1] caption:[w captionAt:1]];
            w.backCard.active = NO;
            w.topCard.active = w.view.window != nil;
            [w refreshUI];
        });
    });
}

- (PHAsset *)assetAt:(NSInteger)i { return (i >= 0 && i < (NSInteger)self.queue.count) ? self.queue[i] : nil; }
- (NSString *)captionAt:(NSInteger)i { PHAsset *a = [self assetAt:i]; return a ? self.captions[a.localIdentifier] : nil; }

- (void)refreshUI {
    SWStore *s = SWStore.shared;
    NSUInteger left = self.queue.count > (NSUInteger)self.index ? self.queue.count - self.index : 0;
    NSUInteger marked = s.trash.count;
    if (!self.loading) {
        NSUInteger keptNow = self.carriedKept, laterNow = self.carriedLater;
        for (NSDictionary *h in self.history) {
            SWAction act = [h[@"action"] integerValue];
            if (act == SWActionKeep) keptNow++;
            if (act == SWActionSkip) laterNow++;
        }
        NSDictionary *vals = @{@"left": @(left), @"kept": @(keptNow), @"later": @(laterNow), @"trash": @(marked), @"plane": @(s.queuedCount)};
        for (NSString *k in vals) {
            NSDictionary *it = self.statusItems[k];
            NSUInteger n = [vals[k] unsignedIntegerValue];
            ((UILabel *)it[@"l"]).text = SWFormatCount(n);
            BOOL hide = n == 0 && ![k isEqualToString:@"left"] && ![k isEqualToString:@"trash"];
            if (((UIView *)it[@"v"]).hidden != hide) ((UIView *)it[@"v"]).hidden = hide;
            UIColor *c = n == 0 && [k isEqualToString:@"trash"] ? UIColor.tertiaryLabelColor : it[@"c"];
            ((UIImageView *)it[@"i"]).tintColor = c;
            ((UILabel *)it[@"l"]).textColor = c;
        }
        self.statusLabel.hidden = YES;
        self.statusStack.hidden = NO;
        if (self.pendingPulse) { [self pulse:self.pendingPulse]; self.pendingPulse = nil; }
        self.emptyLabel.hidden = left > 0;
        NSString *base = self.queue.count == 0 && self.category.emptyText ? self.category.emptyText : @"All caught up!";
        self.emptyLabel.text = marked > 0
            ? [NSString stringWithFormat:@"%@\n\nTap Review to delete the %@ you marked.", base, SWPlural(marked, @"item")]
            : base;
    }
    SWSetReviewCount(self.navigationItem.rightBarButtonItem, marked);
    self.deleteButton.enabled = self.keepButton.enabled = self.shareButton.enabled = left > 0 && !self.loading;
    self.undoButton.enabled = self.history.count > 0;

    NSArray<NSString *> *quick = s.quickAlbums;
    for (NSUInteger i = 0; i < self.quickButtons.count; i++) {
        UIButton *b = self.quickButtons[i];
        b.hidden = i >= quick.count;
        if (b.hidden) continue;
        BOOL hidden = [quick[i] isEqualToString:SWHiddenKey];
        [b setImage:[UIImage systemImageNamed:hidden ? @"eye.slash.fill" : @"person.2.fill"] forState:UIControlStateNormal];
        [b setTitle:SWAlbumName(quick[i]) forState:UIControlStateNormal];
        b.tintColor = hidden ? UIColor.systemGrayColor : UIColor.systemBlueColor;
        b.enabled = left > 0 && !self.loading;
        b.alpha = b.enabled ? 1 : 0.5;
    }
    BOOL hideQuick = quick.count == 0;
    if (self.quickBar.hidden != hideQuick) { self.quickBar.hidden = hideQuick; [self.view setNeedsLayout]; }

    NSUInteger q = s.queuedCount;
    if (q) {
        NSArray *albums = s.queuedAlbums;
        NSString *t = albums.count == 1 ? [NSString stringWithFormat:@"%@ waiting for %@", SWFormatCount(q), SWAlbumName(albums[0])]
                                        : [NSString stringWithFormat:@"%@ waiting for %lu albums", SWFormatCount(q), (unsigned long)albums.count];
        [self.postButton setTitle:t forState:UIControlStateNormal];
    }
    BOOL hide = YES || q == 0; // shown in the status line instead
    if (self.postButton.hidden != hide) {
        self.postButton.hidden = hide;
        [self.view setNeedsLayout];
    }
}

#pragma mark Actions

- (void)openReview {
    self.reloadOnAppear = YES;
    [self.navigationController pushViewController:[SWInboxViewController withTab:0] animated:YES];
}

- (void)postShared {
    // Opens the Shared Albums side: check and fix what's queued, then post each album.
    self.reloadOnAppear = YES;
    [self.navigationController pushViewController:[SWInboxViewController withTab:1] animated:YES];
}

- (void)statusItemTapped:(UITapGestureRecognizer *)g {
    if ([g.view.accessibilityIdentifier isEqualToString:@"plane"]) [self postShared];
    else [self openReview];
}

- (void)statusTapped {
    if (SWStore.shared.queuedCount) [self postShared];
    else if (SWStore.shared.trash.count) [self openReview];
}

- (void)deleteTapped { [self commit:SWActionDelete]; }
- (void)keepTapped { [self commit:SWActionKeep]; }
- (void)shareTapped { [self commit:SWActionShare]; }


- (void)pan:(UIPanGestureRecognizer *)g {
    if (self.animating || !self.topCard.asset) { self.dragging = NO; return; }
    CGPoint t = [g translationInView:self.view];
    CGPoint c0 = [self cardCenter];
    switch (g.state) {
        case UIGestureRecognizerStateBegan:
        case UIGestureRecognizerStateChanged: {
            self.dragging = YES;
            self.topCard.center = CGPointMake(c0.x + t.x, c0.y + t.y);
            self.topCard.transform = CGAffineTransformMakeRotation(t.x / 700.0);
            [self.topCard setDrag:t];
            [self showGlow:t];
            CGFloat p = MIN(1, MAX(fabs(t.x), fabs(t.y)) / 150.0);
            self.backCard.transform = CGAffineTransformMakeScale(0.94 + 0.06 * p, 0.94 + 0.06 * p);
            break;
        }
        case UIGestureRecognizerStateEnded:
        case UIGestureRecognizerStateCancelled: {
            self.dragging = NO;
            self.pastLine = NO;
            [UIView animateWithDuration:0.3 animations:^{ self.glow.alpha = 0; }];
            CGPoint v = [g velocityInView:self.view];
            BOOL ended = g.state == UIGestureRecognizerStateEnded;
            BOOL vertical = t.y < 0 && fabs(t.y) > fabs(t.x);
            BOOL downward = t.y > 0 && fabs(t.y) > fabs(t.x);
            if (ended && vertical && (t.y < -110 || v.y < -900)) { [self skip]; break; }
            if (ended && downward && (t.y > 110 || v.y > 900)) { [self commit:SWActionShare]; break; }
            if (ended && !vertical && !downward && (t.x > 120 || v.x > 900)) { [self commit:SWActionKeep]; break; }
            if (ended && !vertical && !downward && (t.x < -120 || v.x < -900)) { [self commit:SWActionDelete]; break; }
            [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.7 initialSpringVelocity:0 options:0 animations:^{
                [self placeCard:self.topCard back:NO];
                self.backCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
            } completion:nil];
            break;
        }
        default: break;
    }
}

// Green from the right (keep), red from the left (delete), amber from the top (later), blue from
// the bottom (shared album). Faint while dragging, full once you're past the line.
- (void)showGlow:(CGPoint)t {
    CGFloat ax = fabs(t.x), ay = fabs(t.y), p;
    UIColor *c;
    CGPoint st, en;
    if (ax >= ay) {
        p = ax / 120.0;
        if (t.x > 0) { c = SWHex(0x30D158); st = CGPointMake(1, 0.5); en = CGPointMake(0.25, 1.05); }
        else { c = SWHex(0xFF453A); st = CGPointMake(0, 0.5); en = CGPointMake(0.75, 1.05); }
    } else {
        p = ay / 110.0;
        if (t.y < 0) { c = SWHex(0xFFB340); st = CGPointMake(0.5, 0); en = CGPointMake(1.15, 0.38); }
        else { c = SWHex(0x0A84FF); st = CGPointMake(0.5, 1); en = CGPointMake(1.15, 0.62); }
    }
    [self.view bringSubviewToFront:self.glow];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.glowLayer.frame = self.glow.bounds;
    self.glowLayer.colors = @[(id)[c colorWithAlphaComponent:0.5].CGColor, (id)[c colorWithAlphaComponent:0].CGColor];
    self.glowLayer.startPoint = st;
    self.glowLayer.endPoint = en;
    [CATransaction commit];
    BOOL past = p >= 1;
    self.glow.alpha = past ? 1 : MIN(1, p) * 0.45;
    if (past && !self.pastLine) [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    self.pastLine = past;
}

// What just happened shows as the matching icon at the top growing for a moment.
- (void)note:(NSString *)text symbol:(NSString *)symbol color:(UIColor *)color {
    self.pendingPulse = [symbol hasPrefix:@"trash"] ? @"trash" : [symbol hasPrefix:@"checkmark"] ? @"kept"
                      : [symbol hasPrefix:@"clock"] ? @"later" : @"plane";
}

- (void)pulse:(NSString *)key {
    UIView *iv = self.statusItems[key][@"i"];
    if (!iv || ((UIView *)self.statusItems[key][@"v"]).hidden) return;
    [iv.layer removeAllAnimations];
    iv.transform = CGAffineTransformIdentity;
    [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionCurveEaseOut animations:^{
        iv.transform = CGAffineTransformMakeScale(2.0, 2.0);
    } completion:^(BOOL f) {
        [UIView animateWithDuration:1.0 delay:0.12 usingSpringWithDamping:0.38 initialSpringVelocity:0 options:0 animations:^{
            iv.transform = CGAffineTransformIdentity;
        } completion:nil];
    }];
}

- (void)noteDrop:(NSString *)album {
    if ([album isEqualToString:SWHiddenKey]) [self note:@"Hidden" symbol:@"eye.slash.fill" color:UIColor.systemGrayColor];
    else [self note:album symbol:@"person.2.fill" color:UIColor.systemBlueColor];
}

- (CGPoint)offscreenFor:(SWAction)action {
    CGPoint c = [self cardCenter];
    CGFloat w = self.view.bounds.size.width, h = self.view.bounds.size.height;
    switch (action) {
        case SWActionDelete: return CGPointMake(c.x - w * 1.3, c.y + 40);
        case SWActionKeep: return CGPointMake(c.x + w * 1.3, c.y + 40);
        case SWActionShare: return CGPointMake(c.x, c.y + h * 1.2);
        case SWActionSkip: return CGPointMake(c.x, c.y - h * 1.2);
    }
    return c;
}

- (CGFloat)offscreenAngleFor:(SWAction)action {
    return action == SWActionDelete ? -0.4 : action == SWActionKeep ? 0.4 : 0;
}

// Saves the decision for the top card and adds it to the undo history.
- (void)record:(SWAction)action album:(NSString *)album {
    SWStore *s = SWStore.shared;
    NSString *ident = self.topCard.asset.localIdentifier;
    [s unqueue:ident];
    if (action == SWActionDelete) [s.trash addObject:ident];
    else [s.kept addObject:ident];
    if (action == SWActionShare) [s queue:ident album:album];
    NSString *counter = action == SWActionDelete ? @"swipedDelete" : action == SWActionKeep ? @"swipedKeep"
                      : [album isEqualToString:SWHiddenKey] ? @"swipedHidden" : @"swipedShare";
    [s bump:counter by:1];
    [s bumpToday:1];
    [s save];
    [self.history addObject:@{@"id": ident, @"action": @(action), @"counter": counter}];
    UIImpactFeedbackStyle style = action == SWActionShare ? UIImpactFeedbackStyleMedium : UIImpactFeedbackStyleLight;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:style] impactOccurred];
}

// The card that just left becomes the new back card; the next photo moves up.
- (void)advanceAfter:(SWCardView *)gone {
    self.index += 1;
    self.topCard = self.backCard;
    self.backCard = gone;
    gone.alpha = 1;
    gone.active = NO;
    [self.view insertSubview:gone belowSubview:self.topCard];
    [self placeCard:self.topCard back:NO];
    [self placeCard:gone back:YES];
    [gone showAsset:[self assetAt:self.index + 1] caption:[self captionAt:self.index + 1]];
    self.topCard.active = YES;
    self.animating = NO;
    [self refreshUI];
}

// Swipe down: decide later. Nothing is saved; the photo goes to the back of this pile.
- (void)skip {
    PHAsset *a = self.topCard.asset;
    if (!a || self.animating || self.picking) return;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight] impactOccurred];
    [self note:@"Later · back of the pile" symbol:@"clock.arrow.circlepath" color:SWHex(0xFFB340)];
    self.animating = YES;
    SWCardView *gone = self.topCard;
    [gone setDrag:CGPointMake(0, -200)];
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        gone.center = [self offscreenFor:SWActionSkip];
        self.backCard.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        NSMutableArray *q = [self.queue mutableCopy];
        if (self.index < (NSInteger)q.count) {
            [q removeObjectAtIndex:self.index];
            [q addObject:a];
        }
        self.queue = q;
        [self.history addObject:@{@"id": a.localIdentifier, @"action": @(SWActionSkip)}];
        self.index -= 1; // advanceAfter steps forward onto the photo that moved up into this spot
        [self advanceAfter:gone];
    }];
}

- (void)commit:(SWAction)action {
    PHAsset *a = self.topCard.asset;
    if (!a || self.animating || self.picking) return;
    if (action == SWActionShare) { [self openTray]; return; }
    [self record:action album:nil];
    if (action == SWActionDelete) [self note:@"Marked to delete" symbol:@"trash.fill" color:UIColor.systemRedColor];
    else [self note:@"Kept" symbol:@"checkmark.circle.fill" color:UIColor.systemGreenColor];

    self.animating = YES;
    SWCardView *gone = self.topCard;
    [gone setDrag:CGPointMake(action == SWActionKeep ? 200 : -200, 0)];
    CGPoint to = [self offscreenFor:action];
    CGFloat angle = [self offscreenAngleFor:action];
    [UIView animateWithDuration:0.25 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        gone.center = to;
        gone.transform = CGAffineTransformMakeRotation(angle);
        self.backCard.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        [self advanceAfter:gone];
    }];
}


- (void)quickTapped:(UIButton *)b {
    NSArray<NSString *> *quick = SWStore.shared.quickAlbums;
    if (b.tag >= (NSInteger)quick.count || !self.topCard.asset || self.animating || self.picking) return;
    NSString *album = quick[b.tag];
    self.albumCache = nil;
    __weak typeof(self) w = self;
    [self checkDuplicate:album go:^{ [w quickDrop:b album:album]; }];
}

- (void)quickDrop:(UIButton *)b album:(NSString *)album {
    if (!self.topCard.asset || self.animating || self.picking) return;
    SWCardView *gone = self.topCard;
    [self record:SWActionShare album:album];
    [self noteDrop:album];
    self.animating = YES;
    CGPoint target = [b convertPoint:CGPointMake(CGRectGetMidX(b.bounds), CGRectGetMidY(b.bounds)) toView:self.view];
    [self.view bringSubviewToFront:gone];
    [UIView animateWithDuration:0.3 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        gone.center = target;
        gone.transform = CGAffineTransformMakeScale(0.05, 0.05);
        gone.alpha = 0.5;
        self.backCard.transform = CGAffineTransformIdentity;
    } completion:^(BOOL finished) {
        [UIView animateWithDuration:0.1 animations:^{ b.transform = CGAffineTransformMakeScale(1.08, 1.08); } completion:^(BOOL f2) {
            [UIView animateWithDuration:0.15 animations:^{ b.transform = CGAffineTransformIdentity; }];
        }];
        [self advanceAfter:gone];
    }];
}

#pragma mark Shared album tray

- (CGFloat)trayHeight { return 262 + self.view.safeAreaInsets.bottom; }

- (SWBucket *)addBucket:(SWBucketKind)kind album:(NSString *)album x:(CGFloat)x {
    SWBucket *b = [[SWBucket alloc] initWithFrame:CGRectMake(x, 14, 76, 114)];
    b.kind = kind;
    b.album = album;
    [b addTarget:self action:@selector(bucketTapped:) forControlEvents:UIControlEventTouchUpInside];
    if (kind == SWBucketAlbum && [album isEqualToString:SWHiddenKey]) {
        // Never shows a photo, so hidden things stay hidden.
        b.nameLabel.text = @"Hidden";
        [b setCount:SWStore.shared.albums[album].count];
        b.thumb.backgroundColor = UIColor.systemGray2Color;
        b.thumb.tintColor = UIColor.whiteColor;
        b.thumb.contentMode = UIViewContentModeCenter;
        b.thumb.image = [UIImage systemImageNamed:@"eye.slash.fill" withConfiguration:
                         [UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightSemibold]];
    } else if (kind == SWBucketAlbum) {
        b.nameLabel.text = album;
        [b setCount:SWStore.shared.albums[album].count];
        UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(bucketHeld:)];
        [b addGestureRecognizer:lp];
        b.thumb.contentMode = UIViewContentModeCenter;
        b.thumb.image = [UIImage systemImageNamed:@"person.2.fill" withConfiguration:
                         [UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightSemibold]];
    } else {
        b.nameLabel.text = kind == SWBucketNew ? @"New" : @"Search";
        b.thumb.contentMode = UIViewContentModeCenter;
        b.thumb.image = [UIImage systemImageNamed:kind == SWBucketNew ? @"plus" : @"magnifyingglass" withConfiguration:
                         [UIImageSymbolConfiguration configurationWithPointSize:26 weight:UIImageSymbolWeightSemibold]];
    }
    [self.trayScroll addSubview:b];
    return b;
}

// The slower parts of an album bucket, done only once it scrolls into view.
- (void)fillBucket:(SWBucket *)b {
    if (b.filled || b.kind != SWBucketAlbum || [b.album isEqualToString:SWHiddenKey]) return;
    b.filled = YES;
    NSString *album = b.album;
    {
        // Typical date of what's in the album; green when it's close to this photo's date.
        NSDate *median = SWAlbumDates(album)[@"median"];
        NSDate *photo = self.topCard.asset.creationDate;
        BOOL exactHere = [self copyOfTopIn:album] != nil;
        if (exactHere) [self flagBucket:b exact:YES];
        else if (SWAlbumCheckIsQuick(album)) {
            // Look for a photo that looks the same (any date) without holding up the tray.
            PHAsset *mine = self.topCard.asset;
            __weak SWBucket *wb = b;
            __weak typeof(self) w = self;
            SWFindCopy(mine, album, ^(PHAsset *copy, BOOL exact) {
                if (copy && wb && w.picking && w.topCard.asset == mine) [w flagBucket:wb exact:exact];
            });
        }
        if (exactHere) {
        } else if (median) {
            b.dateLabel.text = [@"~" stringByAppendingString:SWMonthYear(median)];
            BOOL close = photo && fabs([median timeIntervalSinceDate:photo]) < 45 * 86400;
            b.dateLabel.textColor = close ? UIColor.systemGreenColor : UIColor.secondaryLabelColor;
            b.dateLabel.font = [UIFont systemFontOfSize:11 weight:close ? UIFontWeightBold : UIFontWeightMedium];
        }
        PHAsset *thumb = SWBucketThumbAsset(album);
        if (thumb) {
            PHImageRequestOptions *o = [PHImageRequestOptions new];
            o.networkAccessAllowed = YES;
            o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
            CGFloat px = 76 * UIScreen.mainScreen.scale;
            __weak SWBucket *wb = b;
            [PHImageManager.defaultManager requestImageForAsset:thumb targetSize:CGSizeMake(px, px)
                contentMode:PHImageContentModeAspectFill options:o resultHandler:^(UIImage *img, NSDictionary *info) {
                    dispatch_block_t apply = ^{ if (img) { wb.thumb.contentMode = UIViewContentModeScaleAspectFill; wb.thumb.image = img; } };
                    if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
                }];
        }
    }
}

- (void)fillVisibleBuckets {
    CGRect seen = CGRectInset(self.trayScroll.bounds, -200, 0); // a little ahead of the scroll
    for (UIView *v in self.trayScroll.subviews)
        if ([v isKindOfClass:SWBucket.class] && CGRectIntersectsRect(v.frame, seen)) [self fillBucket:(SWBucket *)v];
}

- (void)scrollViewDidScroll:(UIScrollView *)sv {
    if (sv == self.trayScroll) [self fillVisibleBuckets];
}

- (void)buildBuckets {
    self.albumCache = nil;
    for (UIView *v in self.trayScroll.subviews.copy) if ([v isKindOfClass:SWBucket.class]) [v removeFromSuperview];
    for (UIView *v in self.tray.contentView.subviews.copy) if ([v isKindOfClass:SWBucket.class] || v.tag == 7301 || v.tag == 7302) [v removeFromSuperview];
    // Every shared album in one row, most recently used first; scroll for the rest.
    NSArray<NSString *> *albums = SWStore.shared.albumChoices;
    self.trayTitle.text = @"Shared Albums";
    CGFloat x = 18;
    for (NSString *name in albums) { [self addBucket:SWBucketAlbum album:name x:x]; x += 76 + 16; }
    x += 2;
    // Search, New and Hidden: a row of pills under the title, always in reach. Each has an invisible
    // bucket behind it so a photo dropped through it still flies to that spot.
    CGFloat bx = 20;
    NSArray *pills = @[@[@"magnifyingglass", @"Search", @(SWBucketMore), @"pinnedSearch", @7311],
                       @[@"plus", @"New album", @(SWBucketNew), @"pinnedNew", @7310],
                       @[@"eye.slash", @"Hidden", @(SWBucketAlbum), @"pinnedHidden", @7312]];
    UIColor *pillFill = [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
        return tc.userInterfaceStyle == UIUserInterfaceStyleDark ? [UIColor colorWithWhite:1 alpha:0.10] : [UIColor colorWithWhite:0 alpha:0.06];
    }];
    for (NSArray *pp in pills) {
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tintColor = UIColor.labelColor;
        [btn setImage:[UIImage systemImageNamed:pp[0] withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:13 weight:UIImageSymbolWeightSemibold]] forState:UIControlStateNormal];
        [btn setTitle:[@"  " stringByAppendingString:pp[1]] forState:UIControlStateNormal];
        [btn setTitleColor:UIColor.labelColor forState:UIControlStateNormal];
        btn.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
        [btn sizeToFit];
        CGFloat bw = btn.bounds.size.width + 32;
        btn.frame = CGRectMake(bx, 50, bw, 36);
        btn.backgroundColor = pillFill;
        btn.layer.cornerRadius = 18;
        btn.tag = 7302;
        [btn addTarget:self action:NSSelectorFromString(pp[3]) forControlEvents:UIControlEventTouchUpInside];
        [self.tray.contentView addSubview:btn];
        SWBucketKind kind = (SWBucketKind)[pp[2] integerValue];
        SWBucket *ghost = [self addBucket:kind album:kind == SWBucketAlbum ? SWHiddenKey : nil x:0];
        [ghost removeFromSuperview];
        ghost.frame = CGRectMake(CGRectGetMidX(btn.frame) - 38, CGRectGetMidY(btn.frame) - 38, 76, 114);
        ghost.alpha = 0.01;
        ghost.userInteractionEnabled = NO;
        ghost.tag = [pp[4] integerValue];
        [self.tray.contentView addSubview:ghost];
        bx += bw + 10;
    }
    [self.tray.contentView bringSubviewToFront:self.trayScroll];
    for (UIView *v in self.tray.contentView.subviews) if (v.tag == 7302) [self.tray.contentView bringSubviewToFront:v];
    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(20, CGRectGetMaxY(self.trayScroll.frame) - 2, self.view.bounds.size.width - 40, 18)];
    hint.text = @"Press and hold an album to look inside";
    hint.font = [UIFont systemFontOfSize:13];
    hint.textColor = UIColor.secondaryLabelColor;
    hint.textAlignment = NSTextAlignmentCenter;
    hint.tag = 7302;
    [self.tray.contentView addSubview:hint];
    self.trayScroll.contentSize = CGSizeMake(x, 134);
    // Center the row when it doesn't fill the width.
    CGFloat W = self.trayScroll.bounds.size.width;
    CGFloat inset = MAX(0, (W - x) / 2);
    self.trayScroll.contentInset = UIEdgeInsetsMake(0, inset, 0, 0);
    self.trayScroll.contentOffset = CGPointMake(-inset, 0);
    [self fillVisibleBuckets];
}

- (void)openTray {
    if (!self.topCard.asset || self.animating || self.picking) return;
    self.picking = YES;
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];

    CGFloat W = self.view.bounds.size.width, H = self.view.bounds.size.height;
    CGFloat trayH = [self trayHeight];
    self.dim.frame = self.view.bounds;
    self.tray.frame = CGRectMake(0, H, W, trayH);
    self.trayTitle.frame = CGRectMake(20, 16, W - 40, 22);
    self.trayScroll.frame = CGRectMake(0, 92, W, 136);
    [self buildBuckets];

    self.dim.hidden = NO;
    self.dim.alpha = 0;
    self.tray.hidden = NO;
    [self.view bringSubviewToFront:self.dim];
    [self.view bringSubviewToFront:self.topCard];
    [self.view bringSubviewToFront:self.tray];

    CGFloat top = self.view.safeAreaInsets.top + 16;
    CGFloat avail = (H - trayH - 30) - top;
    CGFloat scale = MIN(0.42, avail / self.cardRect.size.height);
    CGPoint hover = CGPointMake(W / 2, top + self.cardRect.size.height * scale / 2);
    SWCardView *card = self.topCard;
    [card setDrag:CGPointZero];

    // The photo's own date, big enough to read, under the hovering card.
    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"EEE, MMM d, yyyy"; }
    NSDate *d = card.asset.creationDate;
    self.hoverDate.text = d ? [df stringFromDate:d] : @"No date";
    CGFloat dateY = hover.y + self.cardRect.size.height * scale / 2 + 12;
    self.hoverDate.frame = CGRectMake(16, MIN(dateY, H - trayH - 30), W - 32, 26);
    self.hoverDate.alpha = 0;
    self.hoverDate.hidden = NO;
    [self.view bringSubviewToFront:self.hoverDate];

    [UIView animateWithDuration:0.45 delay:0 usingSpringWithDamping:0.78 initialSpringVelocity:0 options:0 animations:^{
        card.center = hover;
        card.transform = CGAffineTransformMakeScale(scale, scale);
        self.dim.alpha = 1;
        self.hoverDate.alpha = 1;
        self.tray.frame = CGRectMake(0, H - trayH, W, trayH);
        self.backCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        if (!self.picking || self.topCard != card) return;
        // Gentle hover while choosing.
        [UIView animateWithDuration:1.1 delay:0
            options:UIViewAnimationOptionRepeat | UIViewAnimationOptionAutoreverse | UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionCurveEaseInOut
            animations:^{ card.center = CGPointMake(hover.x, hover.y + 6); } completion:nil];
    }];
}

- (void)closeTray {
    CGFloat H = self.view.bounds.size.height;
    [UIView animateWithDuration:0.28 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        self.dim.alpha = 0;
        self.hoverDate.alpha = 0;
        CGRect f = self.tray.frame; f.origin.y = H; self.tray.frame = f;
    } completion:^(BOOL finished) {
        self.dim.hidden = YES;
        self.hoverDate.hidden = YES;
        self.tray.hidden = YES;
        self.picking = NO;
    }];
}

- (void)cancelPick {
    if (!self.picking || self.animating) return;
    SWCardView *card = self.topCard;
    [card.layer removeAllAnimations];
    [UIView animateWithDuration:0.35 delay:0 usingSpringWithDamping:0.8 initialSpringVelocity:0 options:0 animations:^{
        [self placeCard:card back:NO];
    } completion:nil];
    [self closeTray];
}

- (void)cardTapped:(UITapGestureRecognizer *)g {
    if (g.view != self.topCard) return;
    if (self.picking) { [self cancelPick]; return; }
    if (self.topCard.zoomed) { [self.topCard resetZoom:YES]; return; } // tap a zoomed photo to zoom back out
    if (self.animating || !self.topCard.asset || [self.topCard handleTap]) return;
    // A still photo: open it full screen to zoom around.
    SWPhotoViewer *v = [SWPhotoViewer new];
    v.asset = self.topCard.asset;
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:v animated:YES completion:nil];
}

- (void)bucketHeld:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan || !self.picking || self.animating) return;
    SWBucket *b = (SWBucket *)g.view;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    SWAlbumBrowserViewController *br = [SWAlbumBrowserViewController new];
    br.album = b.album;
    __weak typeof(self) w = self;
    __weak SWAlbumBrowserViewController *wbr = br;
    br.onChoose = ^{
        [wbr.navigationController dismissViewControllerAnimated:YES completion:^{ [w dropInto:b album:b.album]; }];
    };
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:br];
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)pinnedHidden { SWBucket *b = (SWBucket *)[self.tray.contentView viewWithTag:7312]; if (b) [self bucketTapped:b]; }
- (void)pinnedNew { SWBucket *b = (SWBucket *)[self.tray.contentView viewWithTag:7310]; if (b) [self bucketTapped:b]; }
- (void)pinnedSearch { SWBucket *b = (SWBucket *)[self.tray.contentView viewWithTag:7311]; if (b) [self bucketTapped:b]; }

- (void)bucketTapped:(SWBucket *)b {
    if (!self.picking || self.animating) return;
    __weak typeof(self) w = self;
    if (b.kind == SWBucketAlbum) { [self dropInto:b album:b.album]; return; }
    void (^chosen)(NSString *) = ^(NSString *album) { if (album) [w dropInto:b album:album]; };
    if (b.kind == SWBucketNew) [SWSharedPoster newAlbumFrom:self done:chosen];
    else [SWSharedPoster pickAlbumFrom:self source:b title:@"Drop it into…" done:chosen];
}

- (void)dropInto:(SWBucket *)b album:(NSString *)album {
    if (!self.picking || self.animating || !self.topCard.asset) return;
    __weak typeof(self) w = self;
    [self checkDuplicate:album go:^{ [w reallyDropInto:b album:album]; }];
}

- (void)reallyDropInto:(SWBucket *)b album:(NSString *)album {
    if (!self.picking || self.animating || !self.topCard.asset) return;
    SWCardView *gone = self.topCard;
    UIImage *img = gone.imageView.image;
    [gone.layer removeAllAnimations];
    [self record:SWActionShare album:album];
    [self noteDrop:album];
    self.animating = YES;
    CGPoint target = [b convertPoint:b.thumb.center toView:self.view];
    [UIView animateWithDuration:0.32 delay:0 options:UIViewAnimationOptionCurveEaseIn animations:^{
        gone.center = target;
        gone.transform = CGAffineTransformMakeScale(0.05, 0.05);
        gone.alpha = 0.5;
    } completion:^(BOOL finished) {
        // The bucket now shows the photo that just went in.
        if (img && b.kind == SWBucketAlbum && ![album isEqualToString:SWHiddenKey]) {
            b.thumb.contentMode = UIViewContentModeScaleAspectFill;
            b.thumb.image = img;
        }
        if (b.kind == SWBucketAlbum) [b setCount:SWStore.shared.albums[album].count];
        [UIView animateWithDuration:0.12 animations:^{ b.transform = CGAffineTransformMakeScale(1.12, 1.12); } completion:^(BOOL f2) {
            [UIView animateWithDuration:0.15 animations:^{ b.transform = CGAffineTransformIdentity; }];
        }];
        [self advanceAfter:gone];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.25 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            [self closeTray];
        });
    }];
}

- (void)undo {
    if (self.animating || self.history.count == 0) return;
    [self.toast removeFromSuperview];
    self.toast = nil;
    self.statusLabel.alpha = 1;
    NSDictionary *h = self.history.lastObject;
    [self.history removeLastObject];
    SWStore *s = SWStore.shared;
    NSString *ident = h[@"id"];
    if ([h[@"action"] integerValue] == SWActionSkip) {
        NSMutableArray *q = [self.queue mutableCopy];
        NSUInteger at = [q indexOfObjectWithOptions:NSEnumerationReverse passingTest:^BOOL(PHAsset *x, NSUInteger i, BOOL *stop) {
            return [x.localIdentifier isEqualToString:ident];
        }];
        if (at == NSNotFound) { [self refreshUI]; return; }
        PHAsset *back = q[at];
        [q removeObjectAtIndex:at];
        [q insertObject:back atIndex:MIN((NSUInteger)self.index, q.count)];
        self.queue = q;
        self.index += 1; // the shared step below goes back one, onto the returned photo
    }
    [s.trash removeObject:ident];
    [s.kept removeObject:ident];
    [s unqueue:ident];
    if (h[@"counter"]) { [s bump:h[@"counter"] by:-1]; [s bumpToday:-1]; }
    [s save];
    self.index -= 1;

    SWAction action = [h[@"action"] integerValue];
    SWCardView *ret = self.backCard;
    self.topCard.active = NO;
    [ret showAsset:[self assetAt:self.index] caption:[self captionAt:self.index]];
    ret.active = YES;
    [self.view insertSubview:ret aboveSubview:self.topCard];
    [self placeCard:ret back:NO];
    ret.center = [self offscreenFor:action];
    ret.transform = CGAffineTransformMakeRotation([self offscreenAngleFor:action]);

    self.animating = YES;
    [UIView animateWithDuration:0.3 delay:0 usingSpringWithDamping:0.85 initialSpringVelocity:0 options:0 animations:^{
        [self placeCard:ret back:NO];
        self.topCard.transform = CGAffineTransformMakeScale(0.94, 0.94);
    } completion:^(BOOL finished) {
        self.backCard = self.topCard;
        self.topCard = ret;
        self.animating = NO;
        [self refreshUI];
    }];
}
@end

#pragma mark - Home screen

#pragma mark - Duplicates, side by side

@interface SWDupCell : UICollectionViewCell
@property (nonatomic, strong) UIImageView *imageView;
@property (nonatomic, strong) UILabel *info, *status;
@property (nonatomic, copy) NSString *assetID;
- (void)setKeep:(BOOL)keep;
@end

@implementation SWDupCell
- (instancetype)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        self.contentView.layer.cornerRadius = 14;
        self.contentView.clipsToBounds = YES;
        self.contentView.backgroundColor = UIColor.blackColor;
        _imageView = [UIImageView new];
        _imageView.contentMode = UIViewContentModeScaleAspectFit;
        [self.contentView addSubview:_imageView];
        _info = [UILabel new];
        _info.font = [UIFont systemFontOfSize:11 weight:UIFontWeightSemibold];
        _info.textColor = UIColor.whiteColor;
        _info.backgroundColor = [UIColor colorWithWhite:0 alpha:0.6];
        _info.numberOfLines = 2;
        _info.textAlignment = NSTextAlignmentCenter;
        _info.clipsToBounds = YES;
        _info.layer.cornerRadius = 8;
        [self.contentView addSubview:_info];
        _status = [UILabel new];
        _status.font = [UIFont systemFontOfSize:14 weight:UIFontWeightBold];
        _status.textColor = UIColor.whiteColor;
        _status.textAlignment = NSTextAlignmentCenter;
        _status.clipsToBounds = YES;
        [self.contentView addSubview:_status];
    }
    return self;
}
- (void)layoutSubviews {
    [super layoutSubviews];
    CGSize B = self.contentView.bounds.size;
    self.imageView.frame = self.contentView.bounds;
    CGSize is = [self.info sizeThatFits:CGSizeMake(B.width - 16, 40)];
    self.info.frame = CGRectMake((B.width - is.width - 14) / 2, 8, MIN(B.width - 12, is.width + 14), is.height + 8);
    self.status.frame = CGRectMake(10, B.height - 40, B.width - 20, 30);
    self.status.layer.cornerRadius = 15;
}
- (void)setKeep:(BOOL)keep {
    self.contentView.layer.borderWidth = 4;
    self.contentView.layer.borderColor = (keep ? UIColor.systemGreenColor : UIColor.systemRedColor).CGColor;
    self.status.attributedText = SWSymbolText(keep ? @"checkmark.circle.fill" : @"trash.fill", keep ? @"Keep" : @"Delete",
                                              [UIFont systemFontOfSize:14 weight:UIFontWeightBold], UIColor.whiteColor);
    self.status.backgroundColor = keep ? [UIColor.systemGreenColor colorWithAlphaComponent:0.9] : [UIColor.systemRedColor colorWithAlphaComponent:0.9];
    self.imageView.alpha = keep ? 1 : 0.55;
}
@end

@interface SWDuplicatesViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong) NSArray<NSArray<PHAsset *> *> *groups;
@property (nonatomic) NSInteger index;
@property (nonatomic, strong) NSMutableSet<NSString *> *keep;              // in the group on screen
@property (nonatomic, strong) NSDictionary<NSString *, NSString *> *infoText;
@property (nonatomic, strong) NSString *bestID;
@property (nonatomic, strong) NSMutableArray<NSDictionary *> *history;     // for Undo
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) UILabel *header, *statusLabel;
@property (nonatomic, strong) UIButton *applyButton, *keepAllButton, *skipButton;
@end

@implementation SWDuplicatesViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Duplicates";
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"arrow.uturn.backward"]
        style:UIBarButtonItemStylePlain target:self action:@selector(undo)];
    self.navigationItem.rightBarButtonItem.enabled = NO;
    self.history = [NSMutableArray array];

    self.header = [UILabel new];
    self.header.numberOfLines = 2;
    self.header.textAlignment = NSTextAlignmentCenter;
    self.header.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    self.header.textColor = UIColor.secondaryLabelColor;
    self.header.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.header];

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 8;
    self.layout.minimumLineSpacing = 8;
    self.collectionView = [[UICollectionView alloc] initWithFrame:CGRectZero collectionViewLayout:self.layout];
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.translatesAutoresizingMaskIntoConstraints = NO;
    [self.collectionView registerClass:SWDupCell.class forCellWithReuseIdentifier:@"d"];
    [self.view addSubview:self.collectionView];
    UILongPressGestureRecognizer *hold = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(dupHeld:)];
    hold.minimumPressDuration = 0.35;
    [self.collectionView addGestureRecognizer:hold];

    self.statusLabel = [UILabel new];
    self.statusLabel.numberOfLines = 0;
    self.statusLabel.textAlignment = NSTextAlignmentCenter;
    self.statusLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
    self.statusLabel.textColor = UIColor.secondaryLabelColor;
    self.statusLabel.text = @"Looking for duplicates…";
    self.statusLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.statusLabel];

    self.applyButton = SWMakePill(@"trash.fill", UIColor.systemRedColor);
    [self.applyButton addTarget:self action:@selector(apply) forControlEvents:UIControlEventTouchUpInside];
    self.keepAllButton = SWMakePill(@"checkmark", UIColor.systemGreenColor);
    [self.keepAllButton setTitle:@"Keep all" forState:UIControlStateNormal];
    [self.keepAllButton addTarget:self action:@selector(keepAll) forControlEvents:UIControlEventTouchUpInside];
    self.skipButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [self.skipButton setTitle:@"Skip" forState:UIControlStateNormal];
    self.skipButton.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [self.skipButton addTarget:self action:@selector(skip) forControlEvents:UIControlEventTouchUpInside];
    UIStackView *bar = [[UIStackView alloc] initWithArrangedSubviews:@[self.skipButton, self.keepAllButton, self.applyButton]];
    bar.spacing = 12;
    bar.alignment = UIStackViewAlignmentCenter;
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:bar];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.header.topAnchor constraintEqualToAnchor:g.topAnchor constant:8],
        [self.header.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:16],
        [self.header.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-16],
        [self.collectionView.topAnchor constraintEqualToAnchor:self.header.bottomAnchor constant:10],
        [self.collectionView.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:12],
        [self.collectionView.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-12],
        [self.collectionView.bottomAnchor constraintEqualToAnchor:bar.topAnchor constant:-14],
        [bar.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [bar.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
        [self.statusLabel.centerYAnchor constraintEqualToAnchor:g.centerYAnchor],
        [self.statusLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:32],
        [self.statusLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-32],
    ]];
    [self showGroup];

    SWStore *s = SWStore.shared;
    NSSet *kept = [NSSet setWithArray:s.kept.array], *trash = [NSSet setWithArray:s.trash.array];
    __weak typeof(self) w = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSDictionary *res = SWFindDuplicates(kept, trash, ^(NSString *msg) {
            dispatch_async(dispatch_get_main_queue(), ^{ w.statusLabel.text = msg; });
        });
        NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"dupIDs"] ?: @[]];
        for (PHAsset *a in res[@"queue"]) [all addObject:a.localIdentifier];
        [NSUserDefaults.standardUserDefaults setObject:all.array forKey:@"dupIDs"];
        dispatch_async(dispatch_get_main_queue(), ^{
            w.groups = res[@"groupList"];
            w.index = 0;
            [w showGroup];
        });
    });
}

- (NSArray<PHAsset *> *)group { return self.index < (NSInteger)self.groups.count ? self.groups[self.index] : nil; }

- (void)showGroup {
    NSArray<PHAsset *> *g = [self group];
    BOOL have = g != nil;
    self.collectionView.hidden = !have;
    self.header.hidden = !have;
    for (UIButton *b in @[self.applyButton, self.keepAllButton, self.skipButton]) b.hidden = !have;
    self.navigationItem.rightBarButtonItem.enabled = self.history.count > 0;
    if (!have) {
        if (self.groups) {
            self.statusLabel.text = self.groups.count ? @"That's all the duplicates.\n\nPhotos you marked are waiting in Review." : @"No duplicates found.";
        }
        self.statusLabel.hidden = NO;
        return;
    }
    self.statusLabel.hidden = YES;

    // Suggest keeping the best one: a favorite, then the most pixels, then the biggest file.
    SWStore *s = SWStore.shared;
    NSMutableDictionary<NSString *, NSNumber *> *sizes = [NSMutableDictionary dictionary];
    for (PHAsset *a in g) {
        long long bytes = 0;
        for (PHAssetResource *r in [PHAssetResource assetResourcesForAsset:a]) {
            @try { id v = [r valueForKey:@"fileSize"]; if ([v respondsToSelector:@selector(longLongValue)]) bytes += [v longLongValue]; } @catch (id e) {}
        }
        sizes[a.localIdentifier] = @(bytes);
    }
    NSArray<PHAsset *> *ranked = [g sortedArrayUsingComparator:^NSComparisonResult(PHAsset *x, PHAsset *y) {
        if (x.favorite != y.favorite) return x.favorite ? NSOrderedAscending : NSOrderedDescending;
        unsigned long long px = (unsigned long long)x.pixelWidth * x.pixelHeight, py = (unsigned long long)y.pixelWidth * y.pixelHeight;
        if (px != py) return px > py ? NSOrderedAscending : NSOrderedDescending;
        return [sizes[y.localIdentifier] compare:sizes[x.localIdentifier]];
    }];
    self.bestID = ranked.firstObject.localIdentifier;
    self.keep = [NSMutableSet setWithObject:self.bestID];
    for (PHAsset *a in g) if ([s.kept containsObject:a.localIdentifier]) [self.keep addObject:a.localIdentifier]; // kept before

    NSMutableDictionary *info = [NSMutableDictionary dictionary];
    for (PHAsset *a in g) {
        double mp = a.pixelWidth * (double)a.pixelHeight / 1e6;
        NSString *size = [NSByteCountFormatter stringFromByteCount:sizes[a.localIdentifier].longLongValue countStyle:NSByteCountFormatterCountStyleFile];
        NSMutableString *t = [NSMutableString string];
        if ([a.localIdentifier isEqualToString:self.bestID]) [t appendString:@"★ Best  ·  "];
        if (a.favorite) [t appendString:@"♥︎  "];
        [t appendFormat:@"%.0f MP  ·  %@", mp, size];
        info[a.localIdentifier] = t;
    }
    self.infoText = info;

    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateStyle = NSDateFormatterMediumStyle; df.timeStyle = NSDateFormatterShortStyle; }
    self.header.text = [NSString stringWithFormat:@"Set %ld of %lu  ·  %lu similar  ·  %@\nTap a photo to keep or delete it. Hold to look closer.",
                        (long)self.index + 1, (unsigned long)self.groups.count, (unsigned long)g.count, [df stringFromDate:g.firstObject.creationDate]];
    [self.view setNeedsLayout];
    [self.view layoutIfNeeded];
    [self sizeItems];
    [self.collectionView reloadData];
    [self.collectionView setContentOffset:CGPointZero animated:NO];
    [self updateButtons];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    [self sizeItems];
}

// 2 photos: side by side, full height. 3-4: a 2x2 grid. More: 2 across, scrolling.
- (void)sizeItems {
    NSUInteger n = [self group].count;
    CGSize B = self.collectionView.bounds.size;
    if (!n || B.width <= 0) return;
    CGFloat gap = 8, w = floor((B.width - gap) / 2);
    CGFloat h = n <= 2 ? B.height : (n <= 4 ? floor((B.height - gap) / 2) : floor(w * 1.3));
    if (!CGSizeEqualToSize(self.layout.itemSize, CGSizeMake(w, h))) self.layout.itemSize = CGSizeMake(w, h);
}

- (void)updateButtons {
    NSUInteger n = [self group].count, del = n - self.keep.count;
    if (del == 0) {
        [self.applyButton setTitle:@"Keep these" forState:UIControlStateNormal];
        self.applyButton.backgroundColor = UIColor.systemGreenColor;
        [self.applyButton setImage:[UIImage systemImageNamed:@"checkmark"] forState:UIControlStateNormal];
    } else {
        [self.applyButton setTitle:[NSString stringWithFormat:@"Delete %lu", (unsigned long)del] forState:UIControlStateNormal];
        self.applyButton.backgroundColor = UIColor.systemRedColor;
        [self.applyButton setImage:[UIImage systemImageNamed:@"trash.fill"] forState:UIControlStateNormal];
    }
    self.keepAllButton.hidden = del == 0 || ![self group];
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return [self group].count; }

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWDupCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"d" forIndexPath:ip];
    PHAsset *a = [self group][ip.item];
    cell.assetID = a.localIdentifier;
    cell.imageView.image = nil;
    cell.info.text = self.infoText[a.localIdentifier];
    [cell setKeep:[self.keep containsObject:a.localIdentifier]];
    [cell setNeedsLayout];
    CGFloat sc = UIScreen.mainScreen.scale;
    PHImageRequestOptions *o = [PHImageRequestOptions new];
    o.networkAccessAllowed = YES;
    o.deliveryMode = PHImageRequestOptionsDeliveryModeOpportunistic;
    NSString *ident = a.localIdentifier;
    [PHImageManager.defaultManager requestImageForAsset:a targetSize:CGSizeMake(self.layout.itemSize.width * sc, self.layout.itemSize.height * sc)
        contentMode:PHImageContentModeAspectFit options:o resultHandler:^(UIImage *img, NSDictionary *info) {
            dispatch_block_t apply = ^{ if (img && [cell.assetID isEqualToString:ident]) cell.imageView.image = img; };
            if (NSThread.isMainThread) apply(); else dispatch_async(dispatch_get_main_queue(), apply);
        }];
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip {
    NSString *ident = [self group][ip.item].localIdentifier;
    if ([self.keep containsObject:ident]) [self.keep removeObject:ident]; else [self.keep addObject:ident];
    [[[UISelectionFeedbackGenerator alloc] init] selectionChanged];
    SWDupCell *cell = (SWDupCell *)[cv cellForItemAtIndexPath:ip];
    [UIView animateWithDuration:0.15 animations:^{ [cell setKeep:[self.keep containsObject:ident]]; }];
    [self updateButtons];
}

- (void)dupHeld:(UILongPressGestureRecognizer *)g {
    if (g.state != UIGestureRecognizerStateBegan) return;
    NSIndexPath *ip = [self.collectionView indexPathForItemAtPoint:[g locationInView:self.collectionView]];
    if (!ip) return;
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    SWPhotoViewer *v = [SWPhotoViewer new];
    v.asset = [self group][ip.item];
    v.modalPresentationStyle = UIModalPresentationOverFullScreen;
    v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    [self presentViewController:v animated:YES completion:nil];
}

// Records the choice for this set and moves on. Deletes go to Review like left swipes.
- (void)decideKeeping:(NSSet<NSString *> *)keep {
    SWStore *s = SWStore.shared;
    NSMutableDictionary *before = [NSMutableDictionary dictionary];
    for (PHAsset *a in [self group]) {
        NSString *ident = a.localIdentifier;
        before[ident] = [s.trash containsObject:ident] ? @"trash" : [s.kept containsObject:ident] ? @"kept" : @"";
        [s.trash removeObject:ident];
        [s.kept removeObject:ident];
        if ([keep containsObject:ident]) { [s.kept addObject:ident]; [s bump:@"swipedKeep" by:1]; }
        else { [s.trash addObject:ident]; [s bump:@"swipedDelete" by:1]; }
        [s bumpToday:1];
    }
    [s save];
    [self.history addObject:@{@"index": @(self.index), @"before": before, @"keep": keep}];
    [[[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium] impactOccurred];
    self.index += 1;
    [self showGroup];
}

- (void)apply { if ([self group]) [self decideKeeping:[self.keep copy]]; }
- (void)keepAll {
    NSMutableSet *all = [NSMutableSet set];
    for (PHAsset *a in [self group]) [all addObject:a.localIdentifier];
    [self decideKeeping:all];
}
- (void)skip {
    if (![self group]) return;
    [self.history addObject:@{@"index": @(self.index)}];
    self.index += 1;
    [self showGroup];
}

- (void)undo {
    NSDictionary *h = self.history.lastObject;
    if (!h) return;
    [self.history removeLastObject];
    SWStore *s = SWStore.shared;
    NSDictionary *before = h[@"before"];
    NSSet *keep = h[@"keep"];
    for (NSString *ident in before) {
        [s.trash removeObject:ident];
        [s.kept removeObject:ident];
        if ([before[ident] isEqualToString:@"trash"]) [s.trash addObject:ident];
        if ([before[ident] isEqualToString:@"kept"]) [s.kept addObject:ident];
        [s bump:[keep containsObject:ident] ? @"swipedKeep" : @"swipedDelete" by:-1];
        [s bumpToday:-1];
    }
    [s save];
    self.index = [h[@"index"] integerValue];
    [self showGroup];
}
@end

#pragma mark - Kept photos (send back for another look)

@interface SWKeptViewController : UIViewController <UICollectionViewDataSource, UICollectionViewDelegate>
@property (nonatomic, strong, nullable) NSDate *from, *to; // limit to one month
@property (nonatomic, strong, nullable) NSSet<NSString *> *onlyIDs; // limit to these (e.g. duplicates)
@property (nonatomic, strong) UICollectionView *collectionView;
@property (nonatomic, strong) UICollectionViewFlowLayout *layout;
@property (nonatomic, strong) NSArray<PHAsset *> *assets;
@property (nonatomic, strong) UIButton *againButton;
@end

@implementation SWKeptViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.title = @"Kept";
    self.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Select All" style:UIBarButtonItemStylePlain target:self action:@selector(toggleAll)];

    self.layout = [UICollectionViewFlowLayout new];
    self.layout.minimumInteritemSpacing = 2;
    self.layout.minimumLineSpacing = 2;
    self.collectionView = [[UICollectionView alloc] initWithFrame:self.view.bounds collectionViewLayout:self.layout];
    self.collectionView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.collectionView.backgroundColor = UIColor.systemBackgroundColor;
    self.collectionView.dataSource = self;
    self.collectionView.delegate = self;
    self.collectionView.allowsMultipleSelection = YES;
    self.collectionView.contentInset = UIEdgeInsetsMake(0, 0, 80, 0);
    [self.collectionView registerClass:SWThumbCell.class forCellWithReuseIdentifier:@"t"];
    [self.view addSubview:self.collectionView];

    self.againButton = SWMakePill(@"arrow.counterclockwise", UIColor.systemIndigoColor);
    self.againButton.translatesAutoresizingMaskIntoConstraints = NO;
    [self.againButton addTarget:self action:@selector(sortAgain) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.againButton];
    [NSLayoutConstraint activateConstraints:@[
        [self.againButton.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [self.againButton.bottomAnchor constraintEqualToAnchor:self.view.safeAreaLayoutGuide.bottomAnchor constant:-12],
    ]];
    [self reload];
}

- (void)reload {
    SWStore *s = SWStore.shared;
    NSMutableSet *queued = [NSMutableSet set];
    for (NSString *name in s.albums) [queued addObjectsFromArray:s.albums[name].array];
    NSArray *ids = s.kept.array.reverseObjectEnumerator.allObjects; // most recently kept first
    PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:ids options:nil];
    NSMutableDictionary *byID = [NSMutableDictionary dictionary];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { byID[a.localIdentifier] = a; }];
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *ident in ids) {
        PHAsset *a = byID[ident];
        if (!a || [queued containsObject:ident]) continue;
        if (self.onlyIDs && ![self.onlyIDs containsObject:ident]) continue;
        if (self.from && (!a.creationDate || [a.creationDate compare:self.from] == NSOrderedAscending || [a.creationDate compare:self.to] != NSOrderedAscending)) continue;
        [list addObject:a];
    }
    self.assets = list;
    if (self.from) {
        static NSDateFormatter *mf;
        if (!mf) { mf = [NSDateFormatter new]; mf.dateFormat = @"MMMM yyyy"; }
        self.title = [@"Kept · " stringByAppendingString:[mf stringFromDate:self.from]];
    }
    self.navigationItem.prompt = list.count ? @"Tap the ones to sort again, or Select All" : nil;
    [self.collectionView reloadData];
    [self updateButton];
}

- (void)updateButton {
    NSUInteger n = self.collectionView.indexPathsForSelectedItems.count;
    [self.againButton setTitle:n ? [NSString stringWithFormat:@"Sort %@ again", SWPlural(n, @"photo")] : @"Pick photos to sort again" forState:UIControlStateNormal];
    self.againButton.enabled = n > 0;
    self.againButton.alpha = n ? 1 : 0.5;
    self.againButton.hidden = self.assets.count == 0;
    self.navigationItem.rightBarButtonItem.title = n && n == self.assets.count ? @"Deselect All" : @"Select All";
    self.navigationItem.rightBarButtonItem.enabled = self.assets.count > 0;
}

- (void)toggleAll {
    BOOL all = self.collectionView.indexPathsForSelectedItems.count == self.assets.count;
    for (NSUInteger i = 0; i < self.assets.count; i++) {
        NSIndexPath *ip = [NSIndexPath indexPathForItem:i inSection:0];
        if (all) [self.collectionView deselectItemAtIndexPath:ip animated:NO];
        else [self.collectionView selectItemAtIndexPath:ip animated:NO scrollPosition:UICollectionViewScrollPositionNone];
    }
    [self updateButton];
}

- (void)sortAgain {
    NSArray<NSIndexPath *> *sel = self.collectionView.indexPathsForSelectedItems;
    if (!sel.count) return;
    SWStore *s = SWStore.shared;
    for (NSIndexPath *ip in sel) [s.kept removeObject:self.assets[ip.item].localIdentifier];
    [s save];
    [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];
    NSUInteger n = sel.count;
    [self reload];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"%@ back in the pile", SWPlural(n, @"photo")]
        message:@"They'll come up again in Camera Roll, Random and their month." preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat w = self.collectionView.bounds.size.width;
    if (w <= 0) return;
    NSInteger cols = w > 600 ? 6 : 4;
    CGFloat side = floor((w - 2 * (cols - 1)) / cols);
    if (!CGSizeEqualToSize(self.layout.itemSize, CGSizeMake(side, side))) self.layout.itemSize = CGSizeMake(side, side);
}

- (NSInteger)collectionView:(UICollectionView *)cv numberOfItemsInSection:(NSInteger)section { return (NSInteger)[self.assets count]; }

- (UICollectionViewCell *)collectionView:(UICollectionView *)cv cellForItemAtIndexPath:(NSIndexPath *)ip {
    SWThumbCell *cell = [cv dequeueReusableCellWithReuseIdentifier:@"t" forIndexPath:ip];
    PHAsset *a = self.assets[ip.item];
    cell.assetID = a.localIdentifier;
    cell.imageView.image = nil;
    cell.badge.attributedText = SWThumbBadge(a);
    cell.albumTag.text = nil;
    cell.selectable = YES;
    cell.selected = [cv.indexPathsForSelectedItems containsObject:ip];
    [cell setNeedsLayout];
    SWLoadThumb(a, cell.imageView, self.layout.itemSize.width);
    return cell;
}

- (void)collectionView:(UICollectionView *)cv didSelectItemAtIndexPath:(NSIndexPath *)ip { [self updateButton]; }
- (void)collectionView:(UICollectionView *)cv didDeselectItemAtIndexPath:(NSIndexPath *)ip { [self updateButton]; }

- (UIContextMenuConfiguration *)collectionView:(UICollectionView *)cv contextMenuConfigurationForItemAtIndexPath:(NSIndexPath *)ip point:(CGPoint)point {
    PHAsset *a = self.assets[ip.item];
    __weak typeof(self) w = self;
    return [UIContextMenuConfiguration configurationWithIdentifier:nil previewProvider:nil actionProvider:^UIMenu *(NSArray *suggested) {
        UIAction *look = [UIAction actionWithTitle:@"View full screen" image:[UIImage systemImageNamed:@"arrow.up.left.and.arrow.down.right"] identifier:nil handler:^(UIAction *x) {
            SWPhotoViewer *v = [SWPhotoViewer new];
            v.asset = a;
            v.modalPresentationStyle = UIModalPresentationOverFullScreen;
            v.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
            [w presentViewController:v animated:YES completion:nil];
        }];
        return [UIMenu menuWithTitle:@"" children:@[look]];
    }];
}
@end

#pragma mark - Stats

@interface SWStatsViewController : UIViewController
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@end

@implementation SWStatsViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Stats";
    self.view.backgroundColor = UIColor.systemGroupedBackgroundColor;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.scroll = [[UIScrollView alloc] initWithFrame:self.view.bounds];
    self.scroll.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.scroll.alwaysBounceVertical = YES;
    [self.view addSubview:self.scroll];
    self.stack = [UIStackView new];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = 14;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];
    UILayoutGuide *c = self.scroll.contentLayoutGuide, *f = self.scroll.frameLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.stack.topAnchor constraintEqualToAnchor:c.topAnchor constant:12],
        [self.stack.bottomAnchor constraintEqualToAnchor:c.bottomAnchor constant:-30],
        [self.stack.leadingAnchor constraintEqualToAnchor:f.leadingAnchor constant:16],
        [self.stack.trailingAnchor constraintEqualToAnchor:f.trailingAnchor constant:-16],
    ]];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self build:nil];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        SWStore *s = SWStore.shared;
        NSSet *kept = [NSSet setWithArray:s.kept.array], *trash = [NSSet setWithArray:s.trash.array];
        __block NSUInteger total = 0, sorted = 0, videos = 0;
        [SWFetch(NO, nil) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
            total++;
            if (a.mediaType == PHAssetMediaTypeVideo) videos++;
            if ([kept containsObject:a.localIdentifier] || [trash containsObject:a.localIdentifier]) sorted++;
        }];
        NSDictionary *lib = @{@"total": @(total), @"sorted": @(sorted), @"videos": @(videos)};
        dispatch_async(dispatch_get_main_queue(), ^{ [self build:lib]; });
    });
}

- (UIView *)card {
    UIView *v = [UIView new];
    v.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    v.layer.cornerRadius = 16;
    return v;
}

- (UILabel *)label:(NSString *)t size:(CGFloat)size weight:(UIFontWeight)w color:(UIColor *)c {
    UILabel *l = [UILabel new];
    l.text = t;
    l.font = [UIFont systemFontOfSize:size weight:w];
    l.textColor = c;
    l.numberOfLines = 0;
    return l;
}

- (UIView *)padded:(UIView *)inner in:(UIView *)card {
    inner.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:inner];
    [NSLayoutConstraint activateConstraints:@[
        [inner.topAnchor constraintEqualToAnchor:card.topAnchor constant:16],
        [inner.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-16],
        [inner.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:16],
        [inner.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-16],
    ]];
    return card;
}

- (UIView *)bar:(CGFloat)fraction color:(UIColor *)color height:(CGFloat)h {
    UIView *track = [UIView new];
    track.backgroundColor = UIColor.tertiarySystemFillColor;
    track.layer.cornerRadius = h / 2;
    track.clipsToBounds = YES;
    UIView *fill = [UIView new];
    fill.backgroundColor = color;
    fill.translatesAutoresizingMaskIntoConstraints = NO;
    [track addSubview:fill];
    [NSLayoutConstraint activateConstraints:@[
        [track.heightAnchor constraintEqualToConstant:h],
        [fill.leadingAnchor constraintEqualToAnchor:track.leadingAnchor],
        [fill.topAnchor constraintEqualToAnchor:track.topAnchor],
        [fill.bottomAnchor constraintEqualToAnchor:track.bottomAnchor],
        [fill.widthAnchor constraintEqualToAnchor:track.widthAnchor multiplier:MAX(0.001, MIN(1, fraction))],
    ]];
    return track;
}

// One number tile: icon, big number, label. Optional tap.
- (UIView *)tile:(NSString *)symbol color:(UIColor *)color value:(NSString *)value label:(NSString *)label action:(SEL)action {
    UIControl *t = [UIControl new];
    t.backgroundColor = UIColor.secondarySystemGroupedBackgroundColor;
    t.layer.cornerRadius = 16;
    if (action) [t addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    UIImageView *icon = [[UIImageView alloc] initWithImage:[UIImage systemImageNamed:symbol withConfiguration:
                          [UIImageSymbolConfiguration configurationWithPointSize:17 weight:UIImageSymbolWeightBold]]];
    icon.tintColor = color;
    UILabel *v = [self label:value size:28 weight:UIFontWeightBold color:UIColor.labelColor];
    v.adjustsFontSizeToFitWidth = YES;
    v.minimumScaleFactor = 0.6;
    v.numberOfLines = 1;
    UILabel *l = [self label:label size:13 weight:UIFontWeightMedium color:UIColor.secondaryLabelColor];
    if (action) l.text = [label stringByAppendingString:@"  ›"];
    UIStackView *st = [[UIStackView alloc] initWithArrangedSubviews:@[icon, v, l]];
    st.axis = UILayoutConstraintAxisVertical;
    st.alignment = UIStackViewAlignmentLeading;
    st.spacing = 4;
    st.userInteractionEnabled = NO;
    [self padded:st in:t];
    return t;
}

- (UIStackView *)row:(NSArray<UIView *> *)views {
    UIStackView *r = [[UIStackView alloc] initWithArrangedSubviews:views];
    r.axis = UILayoutConstraintAxisHorizontal;
    r.distribution = UIStackViewDistributionFillEqually;
    r.spacing = 12;
    return r;
}

- (void)openKept { [self.navigationController pushViewController:[SWKeptViewController new] animated:YES]; }
- (void)openReview { [self.navigationController pushViewController:[SWInboxViewController withTab:0] animated:YES]; }
- (void)openQueue { [self.navigationController pushViewController:[SWInboxViewController withTab:1] animated:YES]; }

- (void)build:(NSDictionary *)lib {
    for (UIView *v in self.stack.arrangedSubviews) [v removeFromSuperview];
    SWStore *s = SWStore.shared;
    NSDictionary *st = s.stats;
    NSInteger deleted = [st[@"deleted"] integerValue];

    // Space freed.
    UIView *hero = [self card];
    NSString *freed = [NSByteCountFormatter stringFromByteCount:s.freedBytes countStyle:NSByteCountFormatterCountStyleFile];
    UILabel *big = [self label:s.freedBytes > 0 ? freed : @"0 MB" size:44 weight:UIFontWeightHeavy color:UIColor.systemGreenColor];
    UILabel *sub = [self label:[NSString stringWithFormat:@"freed by deleting %@", SWPlural(deleted, @"photo and video")]
                          size:15 weight:UIFontWeightMedium color:UIColor.secondaryLabelColor];
    if (deleted == 0 && s.freedBytes > 0) sub.text = @"freed so far";
    UIStackView *hs = [[UIStackView alloc] initWithArrangedSubviews:@[[self label:@"SPACE FREED" size:12 weight:UIFontWeightBold color:UIColor.secondaryLabelColor], big, sub]];
    hs.axis = UILayoutConstraintAxisVertical;
    hs.spacing = 2;
    [self.stack addArrangedSubview:[self padded:hs in:hero]];

    // Library progress.
    UIView *prog = [self card];
    NSString *progText = @"Counting your library…";
    CGFloat frac = 0;
    if (lib) {
        NSUInteger total = [lib[@"total"] unsignedIntegerValue], sorted = [lib[@"sorted"] unsignedIntegerValue];
        frac = total ? (CGFloat)sorted / total : 0;
        progText = [NSString stringWithFormat:@"%@ of %@ sorted  ·  %d%%", SWFormatCount(sorted), SWFormatCount(total), (int)floor(frac * 100)];
    }
    UIStackView *ps = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"YOUR LIBRARY" size:12 weight:UIFontWeightBold color:UIColor.secondaryLabelColor],
        [self label:progText size:17 weight:UIFontWeightSemibold color:UIColor.labelColor],
        [self bar:frac color:UIColor.systemGreenColor height:10]]];
    ps.axis = UILayoutConstraintAxisVertical;
    ps.spacing = 8;
    [self.stack addArrangedSubview:[self padded:ps in:prog]];

    // Lifetime numbers.
    [self.stack addArrangedSubview:[self row:@[
        [self tile:@"trash.fill" color:UIColor.systemRedColor value:SWFormatCount(deleted) label:@"Deleted" action:nil],
        [self tile:@"checkmark.circle.fill" color:UIColor.systemGreenColor value:SWFormatCount(s.kept.count) label:@"Kept" action:@selector(openKept)]]]];
    [self.stack addArrangedSubview:[self row:@[
        [self tile:@"person.2.fill" color:UIColor.systemBlueColor value:SWFormatCount([st[@"posted"] integerValue]) label:@"Posted to albums" action:nil],
        [self tile:@"eye.slash.fill" color:UIColor.systemGrayColor value:SWFormatCount([st[@"hidden"] integerValue]) label:@"Hidden" action:nil]]]];
    [self.stack addArrangedSubview:[self row:@[
        [self tile:@"clock.fill" color:UIColor.systemOrangeColor value:SWFormatCount(s.trash.count) label:@"Waiting to delete" action:s.trash.count ? @selector(openReview) : nil],
        [self tile:@"paperplane.fill" color:UIColor.systemIndigoColor value:SWFormatCount(s.queuedCount) label:@"Waiting to post" action:s.queuedCount ? @selector(openQueue) : nil]]]];

    // Last 14 days.
    NSDictionary *days = st[@"days"];
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDate *today = [cal startOfDayForDate:[NSDate date]];
    NSInteger maxV = 1, week = 0, streak = 0;
    NSMutableArray<NSNumber *> *vals = [NSMutableArray array];
    for (NSInteger i = 13; i >= 0; i--) {
        NSInteger v = [days[SWDayKey([cal dateByAddingUnit:NSCalendarUnitDay value:-i toDate:today options:0])] integerValue];
        [vals addObject:@(v)];
        maxV = MAX(maxV, v);
        if (i < 7) week += v;
    }
    for (NSInteger i = 0; i < 3650; i++) { // today counts if you've swiped; otherwise start from yesterday
        NSInteger v = [days[SWDayKey([cal dateByAddingUnit:NSCalendarUnitDay value:-i toDate:today options:0])] integerValue];
        if (v > 0) streak++; else if (i > 0) break;
    }
    UIView *chartCard = [self card];
    UIStackView *bars = [UIStackView new];
    bars.axis = UILayoutConstraintAxisHorizontal;
    bars.distribution = UIStackViewDistributionFillEqually;
    bars.alignment = UIStackViewAlignmentBottom;
    bars.spacing = 5;
    [bars.heightAnchor constraintEqualToConstant:90].active = YES;
    for (NSUInteger i = 0; i < vals.count; i++) {
        UIView *b = [UIView new];
        b.backgroundColor = i == vals.count - 1 ? UIColor.systemIndigoColor : [UIColor.systemIndigoColor colorWithAlphaComponent:0.45];
        b.layer.cornerRadius = 3;
        [b.heightAnchor constraintEqualToConstant:MAX(3, 90.0 * vals[i].integerValue / maxV)].active = YES;
        [bars addArrangedSubview:b];
    }
    NSString *summary = [NSString stringWithFormat:@"%@ today  ·  %@ this week", SWFormatCount(vals.lastObject.integerValue), SWFormatCount(week)];
    if (streak > 1) summary = [summary stringByAppendingFormat:@"  ·  🔥 %ld-day streak", (long)streak];
    UIStackView *cs = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self label:@"PHOTOS SORTED · LAST 2 WEEKS" size:12 weight:UIFontWeightBold color:UIColor.secondaryLabelColor],
        [self label:summary size:15 weight:UIFontWeightSemibold color:UIColor.labelColor], bars]];
    cs.axis = UILayoutConstraintAxisVertical;
    cs.spacing = 10;
    [self.stack addArrangedSubview:[self padded:cs in:chartCard]];

    // How you swipe.
    NSInteger l = [st[@"swipedDelete"] integerValue], r = [st[@"swipedKeep"] integerValue];
    NSInteger u = [st[@"swipedShare"] integerValue], h = [st[@"swipedHidden"] integerValue];
    NSInteger all = MAX(1, l + r + u + h);
    UIView *swipeCard = [self card];
    NSMutableArray *rows = [NSMutableArray arrayWithObject:[self label:[NSString stringWithFormat:@"YOUR SWIPES · %@", SWFormatCount(l + r + u + h)]
                                                                  size:12 weight:UIFontWeightBold color:UIColor.secondaryLabelColor]];
    NSArray *kinds = @[@[@"Delete", @(l), UIColor.systemRedColor], @[@"Keep", @(r), UIColor.systemGreenColor],
                       @[@"Shared album", @(u), UIColor.systemBlueColor], @[@"Hidden", @(h), UIColor.systemGrayColor]];
    for (NSArray *k in kinds) {
        NSInteger n = [k[1] integerValue];
        UILabel *name = [self label:[NSString stringWithFormat:@"%@  ·  %@  (%d%%)", k[0], SWFormatCount(n), (int)round(100.0 * n / all)]
                               size:14 weight:UIFontWeightMedium color:UIColor.labelColor];
        UIStackView *one = [[UIStackView alloc] initWithArrangedSubviews:@[name, [self bar:(CGFloat)n / all color:k[2] height:8]]];
        one.axis = UILayoutConstraintAxisVertical;
        one.spacing = 4;
        [rows addObject:one];
    }
    UIStackView *ss = [[UIStackView alloc] initWithArrangedSubviews:rows];
    ss.axis = UILayoutConstraintAxisVertical;
    ss.spacing = 12;
    [self.stack addArrangedSubview:[self padded:ss in:swipeCard]];

    // Posted per album.
    NSDictionary *byAlbum = st[@"postedByAlbum"];
    if (byAlbum.count) {
        UIView *ac = [self card];
        NSMutableArray *lines = [NSMutableArray arrayWithObject:[self label:@"POSTED TO SHARED ALBUMS" size:12 weight:UIFontWeightBold color:UIColor.secondaryLabelColor]];
        NSArray *names = [byAlbum keysSortedByValueUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) { return [b compare:a]; }];
        for (NSString *name in names) {
            UILabel *n = [self label:name size:15 weight:UIFontWeightMedium color:UIColor.labelColor];
            UILabel *c = [self label:SWFormatCount([byAlbum[name] integerValue]) size:15 weight:UIFontWeightBold color:UIColor.secondaryLabelColor];
            [c setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
            UIStackView *line = [[UIStackView alloc] initWithArrangedSubviews:@[n, c]];
            line.spacing = 8;
            [lines addObject:line];
        }
        UIStackView *as = [[UIStackView alloc] initWithArrangedSubviews:lines];
        as.axis = UILayoutConstraintAxisVertical;
        as.spacing = 10;
        [self.stack addArrangedSubview:[self padded:as in:ac]];
    }

    static NSDateFormatter *df;
    if (!df) { df = [NSDateFormatter new]; df.dateStyle = NSDateFormatterMediumStyle; }
    UILabel *since = [self label:[NSString stringWithFormat:@"Space freed, kept, posted and hidden count from your first swipe. "
                                  "Deleted and the chart count from %@: earlier versions of Sweep didn't record them.", [df stringFromDate:st[@"since"]]]
                            size:12 weight:UIFontWeightRegular color:UIColor.tertiaryLabelColor];
    since.textAlignment = NSTextAlignmentCenter;
    [self.stack addArrangedSubview:since];
}
@end

typedef NS_ENUM(NSInteger, SWRowKind) { SWRowRecents, SWRowRandom, SWRowOnThisDay, SWRowDuplicates, SWRowMonth };

@interface SWRow : NSObject
@property (nonatomic) SWRowKind kind;
@property (nonatomic, copy) NSString *title;
@property (nonatomic, copy) NSString *symbol;
@property (nonatomic, strong) NSArray<UIColor *> *colors;
@property (nonatomic, strong) UIColor *textColor;
@property (nonatomic) BOOL lowercaseStyle;
@property (nonatomic) NSInteger badge;      // red bubble on the icon (0 = none)
@property (nonatomic, copy) NSString *detail; // right-side text for month rows
@property (nonatomic, strong) NSDate *monthStart, *monthEnd;
@property (nonatomic) CGFloat progress;  // share sorted, 0...1; < 0 hides the bar
@property (nonatomic) BOOL done, detailColorOverride;
@property (nonatomic) NSUInteger keptCount, total, leftCount;
@end
@implementation SWRow
@end

@interface SWRowCell : UITableViewCell
@property (nonatomic, strong) CAGradientLayer *gradient;
@property (nonatomic, strong) UILabel *titleLabel, *detailLabel2, *badgeLabel;
@property (nonatomic, strong) UIImageView *icon;
@property (nonatomic, strong) UIView *track, *fill;
@property (nonatomic) CGFloat progress;
- (void)configure:(SWRow *)row;
@end

@implementation SWRowCell
- (instancetype)initWithStyle:(UITableViewCellStyle)style reuseIdentifier:(NSString *)rid {
    if ((self = [super initWithStyle:style reuseIdentifier:rid])) {
        self.selectionStyle = UITableViewCellSelectionStyleNone;
        _gradient = [CAGradientLayer layer];
        _gradient.startPoint = CGPointMake(0, 0.5);
        _gradient.endPoint = CGPointMake(1, 0.5);
        [self.contentView.layer insertSublayer:_gradient atIndex:0];

        _titleLabel = [UILabel new];
        _titleLabel.adjustsFontSizeToFitWidth = YES;
        _titleLabel.minimumScaleFactor = 0.6;
        [self.contentView addSubview:_titleLabel];

        _detailLabel2 = [UILabel new];
        _detailLabel2.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
        _detailLabel2.textAlignment = NSTextAlignmentRight;
        [self.contentView addSubview:_detailLabel2];

        _icon = [UIImageView new];
        _icon.contentMode = UIViewContentModeScaleAspectFit;
        _icon.tintColor = UIColor.whiteColor;
        [self.contentView addSubview:_icon];

        _badgeLabel = [UILabel new];
        _badgeLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightBold];
        _badgeLabel.textColor = UIColor.whiteColor;
        _badgeLabel.backgroundColor = UIColor.systemRedColor;
        _badgeLabel.textAlignment = NSTextAlignmentCenter;
        _badgeLabel.clipsToBounds = YES;
        [self.contentView addSubview:_badgeLabel];

        _track = [UIView new];
        _track.layer.cornerRadius = 2.5;
        _track.clipsToBounds = YES;
        [self.contentView addSubview:_track];
        _fill = [UIView new];
        _fill.layer.cornerRadius = 2.5;
        [_track addSubview:_fill];
    }
    return self;
}

- (void)configure:(SWRow *)row {
    // The original colours, toned down. Rows with something left are lit; finished rows go dark ("unlit").
    NSMutableArray *cg = [NSMutableArray array];
    CGFloat lum = 0;
    for (UIColor *__strong c in row.colors) {
        CGFloat h, sat, b, a;
        [c getHue:&h saturation:&sat brightness:&b alpha:&a];
        c = row.done ? [UIColor colorWithHue:h saturation:sat * 0.30 brightness:MIN(b, 0.36) alpha:1]
                     : [UIColor colorWithHue:h saturation:sat * 0.55 brightness:b * 0.80 alpha:1];
        CGFloat r, g, bl;
        [c getRed:&r green:&g blue:&bl alpha:&a];
        lum += 0.299 * r + 0.587 * g + 0.114 * bl;
        [cg addObject:(id)c.CGColor];
    }
    if (row.colors.count) lum /= row.colors.count;
    if (cg.count == 1) [cg addObject:cg[0]];
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.gradient.colors = cg;
    self.gradient.cornerRadius = 14;
    self.gradient.masksToBounds = YES;
    self.gradient.borderWidth = 0;
    [CATransaction commit];
    UIColor *ink = lum > 0.62 ? SWHex(0x1C1C1E) : UIColor.whiteColor; // dark text on the light ones

    self.titleLabel.text = row.title;
    self.titleLabel.textColor = ink;
    self.titleLabel.font = row.lowercaseStyle ? [UIFont systemFontOfSize:30 weight:UIFontWeightBold]
                                              : [UIFont systemFontOfSize:30 weight:UIFontWeightHeavy];
    self.icon.image = row.symbol ? [UIImage systemImageNamed:row.symbol withConfiguration:
                                    [UIImageSymbolConfiguration configurationWithPointSize:24 weight:UIImageSymbolWeightMedium]] : nil;
    self.icon.hidden = row.symbol == nil;
    self.icon.tintColor = ink;
    self.detailLabel2.text = row.detail;
    self.titleLabel.alpha = row.done ? 0.45 : 1;
    self.icon.alpha = row.done ? 0.45 : 0.85;
    self.detailLabel2.textColor = [ink colorWithAlphaComponent:row.done ? 0.45 : 0.8];
    self.detailLabel2.font = [UIFont systemFontOfSize:row.done ? 15 : 20 weight:UIFontWeightSemibold];
    self.track.hidden = YES;
    self.badgeLabel.text = row.badge > 0 ? (row.badge > 999 ? @"999+" : SWFormatCount(row.badge)) : nil;
    self.badgeLabel.hidden = row.badge <= 0;
    [self setNeedsLayout];
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGRect b = self.contentView.bounds;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    self.gradient.frame = CGRectInset(b, 12 + self.safeAreaInsets.left, 4);
    [CATransaction commit];
    CGFloat inset = 28 + self.safeAreaInsets.left;
    CGFloat right = b.size.width - 28 - self.safeAreaInsets.right;
    CGFloat iconW = self.icon.hidden ? 0 : 52;
    self.icon.frame = CGRectMake(right - iconW + 12, (b.size.height - 44) / 2, iconW - 12, 44);
    CGSize ds = [self.detailLabel2 sizeThatFits:CGSizeMake(200, 30)];
    CGFloat dRight = self.icon.hidden ? right : right - iconW - 12;
    self.detailLabel2.frame = CGRectMake(dRight - ds.width, (b.size.height - ds.height) / 2, ds.width, ds.height);
    CGFloat titleRight = (self.detailLabel2.text.length ? CGRectGetMinX(self.detailLabel2.frame) : dRight) - 12;
    self.titleLabel.frame = CGRectMake(inset, 0, titleRight - inset, b.size.height);

    CGSize bs = [self.badgeLabel sizeThatFits:CGSizeMake(80, 22)];
    CGFloat bw = MAX(22, bs.width + 10);
    self.badgeLabel.frame = CGRectMake(CGRectGetMinX(self.icon.frame) - 4, CGRectGetMaxY(self.icon.frame) - 18, bw, 22);
    self.badgeLabel.layer.cornerRadius = 11;

    self.track.frame = CGRectMake(inset, b.size.height - 14, right - inset, 5);
    self.fill.frame = CGRectMake(0, 0, self.track.bounds.size.width * MAX(0, MIN(1, self.progress)), 5);
}

- (void)setHighlighted:(BOOL)highlighted animated:(BOOL)animated {
    [super setHighlighted:highlighted animated:animated];
    [UIView animateWithDuration:animated ? 0.15 : 0 animations:^{ self.contentView.alpha = highlighted ? 0.75 : 1; }];
}
@end

@interface SWHomeViewController : UIViewController <UITableViewDataSource, UITableViewDelegate>
@property (nonatomic, strong) UITableView *table;
@property (nonatomic, strong) NSArray<SWRow *> *rows;
@property (nonatomic, strong) UIButton *postButton;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic) BOOL authorized;
@property (nonatomic) NSInteger refreshToken;
@property (nonatomic, strong) UIControl *header;
@property (nonatomic, strong) UILabel *headerTitle, *headerDetail;
@property (nonatomic, strong) UIView *headerTrack, *headerFill;
@property (nonatomic) CGFloat headerProgress;
@end

@implementation SWHomeViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.systemBackgroundColor;
    self.navigationController.navigationBar.prefersLargeTitles = NO;
    self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeNever;
    self.navigationItem.backButtonDisplayMode = UINavigationItemBackButtonDisplayModeMinimal;
    self.navigationItem.rightBarButtonItem = SWReviewItem(self, @selector(openReview));
    self.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"ellipsis.circle"] style:UIBarButtonItemStylePlain target:nil action:nil];
    UIBarButtonItem *browse = [[UIBarButtonItem alloc] initWithImage:[UIImage systemImageNamed:@"photo.on.rectangle.angled"]
        style:UIBarButtonItemStylePlain target:self action:@selector(openLibrary)];
    browse.accessibilityLabel = @"Library";
    self.navigationItem.leftItemsSupplementBackButton = YES;
    self.navigationItem.leftBarButtonItems = @[self.navigationItem.leftBarButtonItem, browse];

    self.table = [[UITableView alloc] initWithFrame:self.view.bounds style:UITableViewStylePlain];
    self.table.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    self.table.separatorStyle = UITableViewCellSeparatorStyleNone;
    self.table.rowHeight = 76;
    self.table.dataSource = self;
    self.table.delegate = self;
    [self.table registerClass:SWRowCell.class forCellReuseIdentifier:@"row"];
    [self.view addSubview:self.table];
    [self buildHeader];

    self.messageLabel = [UILabel new];
    self.messageLabel.numberOfLines = 0;
    self.messageLabel.textAlignment = NSTextAlignmentCenter;
    self.messageLabel.font = [UIFont preferredFontForTextStyle:UIFontTextStyleTitle3];
    self.messageLabel.textColor = UIColor.secondaryLabelColor;
    self.messageLabel.hidden = YES;
    self.messageLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:self.messageLabel];

    self.postButton = SWMakePill(@"person.2.fill", UIColor.systemBlueColor);
    self.postButton.translatesAutoresizingMaskIntoConstraints = NO;
    self.postButton.hidden = YES;
    [self.postButton addTarget:self action:@selector(postShared) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:self.postButton];

    UILayoutGuide *g = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [self.postButton.centerXAnchor constraintEqualToAnchor:g.centerXAnchor],
        [self.postButton.bottomAnchor constraintEqualToAnchor:g.bottomAnchor constant:-12],
        [self.messageLabel.centerYAnchor constraintEqualToAnchor:g.centerYAnchor],
        [self.messageLabel.leadingAnchor constraintEqualToAnchor:g.leadingAnchor constant:32],
        [self.messageLabel.trailingAnchor constraintEqualToAnchor:g.trailingAnchor constant:-32],
    ]];

    self.rows = [self baseRowsWithCounts:nil];
    [self updateChrome];

    [PHPhotoLibrary requestAuthorizationForAccessLevel:PHAccessLevelReadWrite handler:^(PHAuthorizationStatus st) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (st == PHAuthorizationStatusAuthorized || st == PHAuthorizationStatusLimited) {
                self.authorized = YES;
                [self backfillStats];
                NSArray *recent = SWStore.shared.albumChoices;
                SWWarmAlbums([recent subarrayWithRange:NSMakeRange(0, MIN(recent.count, 8))]);
                [self refreshCounts];
            } else {
                self.table.hidden = YES;
                self.messageLabel.text = @"Sweep needs access to your photos.\n\nTurn it on in Settings → Sweep → Photos.";
                self.messageLabel.hidden = NO;
                UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"No photo access"
                    message:@"Allow access to your photos so you can sort them." preferredStyle:UIAlertControllerStyleAlert];
                [ac addAction:[UIAlertAction actionWithTitle:@"Open Settings" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
                    [UIApplication.sharedApplication openURL:[NSURL URLWithString:UIApplicationOpenSettingsURLString] options:@{} completionHandler:nil];
                }]];
                [ac addAction:[UIAlertAction actionWithTitle:@"Not Now" style:UIAlertActionStyleCancel handler:nil]];
                [self presentViewController:ac animated:YES completion:nil];
            }
        });
    }];
}

- (void)viewWillAppear:(BOOL)animated {
    [super viewWillAppear:animated];
    [self updateChrome];
    if (self.authorized) [self refreshCounts];
}

- (SWRow *)rowKind:(SWRowKind)k title:(NSString *)t symbol:(NSString *)sym colors:(NSArray *)colors {
    SWRow *r = [SWRow new];
    r.progress = -1;
    r.kind = k; r.title = t; r.symbol = sym; r.colors = colors;
    r.textColor = UIColor.whiteColor; r.lowercaseStyle = YES;
    return r;
}

// counts: nil until the library has been scanned.
- (NSArray<SWRow *> *)baseRowsWithCounts:(NSDictionary *)counts {
    NSMutableArray<SWRow *> *rows = [NSMutableArray array];
    SWRow *recents = [self rowKind:SWRowRecents title:@"camera roll" symbol:@"photo.on.rectangle" colors:@[SWHex(0x12D69B), SWHex(0x1C5BD8)]];
    NSUInteger leftAll = [counts[@"left"] unsignedIntegerValue];
    if (counts) {
        recents.detail = leftAll ? SWFormatCount(leftAll) : @"done";
        recents.done = leftAll == 0;
        recents.keptCount = [counts[@"keptAll"] unsignedIntegerValue];
    }
    recents.badge = [counts[@"newThisWeek"] integerValue];
    [rows addObject:recents];
    SWRow *random = [self rowKind:SWRowRandom title:@"random" symbol:@"shuffle" colors:@[SWHex(0x8E2DE2), SWHex(0x8FB8F5)]];
    if (counts) { random.detail = recents.detail; random.done = recents.done; random.keptCount = recents.keptCount; }
    [rows addObject:random];
    SWRow *otd = [self rowKind:SWRowOnThisDay title:@"on this day" symbol:@"calendar" colors:@[SWHex(0xFF8A00), SWHex(0xE2307E)]];
    if (counts) {
        NSUInteger n = [counts[@"onThisDay"] unsignedIntegerValue];
        NSDate *day = counts[@"otdDay"];
        otd.monthStart = day; // the day it's showing
        if (day && ![NSCalendar.currentCalendar isDateInToday:day]) {
            // Today's done: it has moved back to the latest day with photos left, and says which.
            static NSDateFormatter *df;
            if (!df) { df = [NSDateFormatter new]; df.dateFormat = @"MMM d"; }
            otd.title = [NSString stringWithFormat:@"on %@", [[df stringFromDate:day] lowercaseString]];
        }
        otd.detail = n ? SWFormatCount(n) : @"all done";
        otd.done = n == 0;
    }
    [rows addObject:otd];
    SWRow *dups = [self rowKind:SWRowDuplicates title:@"duplicates" symbol:@"square.on.square" colors:@[SWHex(0xE8245A), SWHex(0xF4E45C)]];
    if (counts[@"dupLeft"]) {
        NSUInteger n = [counts[@"dupLeft"] unsignedIntegerValue];
        dups.detail = n ? SWFormatCount(n) : @"done";
        dups.done = n == 0;
        dups.keptCount = [counts[@"dupKept"] unsignedIntegerValue];
    } else if (counts) dups.detail = @"scan";
    [rows addObject:dups];

    NSArray<UIColor *> *palette = @[SWHex(0xFF5A3C), SWHex(0xF2904D), SWHex(0xF6D25E), SWHex(0x9AD86E),
                                    SWHex(0x4FC9B5), SWHex(0x56A8EE), SWHex(0x8A7CF3), SWHex(0xE77BBE)];
    static NSDateFormatter *mf;
    if (!mf) { mf = [NSDateFormatter new]; mf.dateFormat = @"MMM ’yy"; }
    NSInteger i = 0;
    for (NSDictionary *m in counts[@"months"]) {
        SWRow *r = [SWRow new];
        r.kind = SWRowMonth;
        r.monthStart = m[@"start"];
        r.monthEnd = m[@"end"];
        r.title = [[mf stringFromDate:r.monthStart] lowercaseString];
        r.colors = @[palette[i % palette.count], palette[(i + 1) % palette.count]];
        r.textColor = SWHex(0x1C1C1E);
        r.detailColorOverride = YES;
        NSUInteger left = [m[@"left"] unsignedIntegerValue], total = [m[@"total"] unsignedIntegerValue];
        r.total = total;
        r.leftCount = left;
        r.keptCount = [m[@"kept"] unsignedIntegerValue];
        r.done = left == 0;
        r.progress = total ? (CGFloat)(total - left) / total : 0;
        r.detail = r.done ? @"done" : SWFormatCount(left);
        r.symbol = nil;
        [rows addObject:r];
        i++;
    }
    return rows;
}

- (void)refreshCounts {
    SWStore *s = SWStore.shared;
    NSSet *kept = [NSSet setWithArray:s.kept.array];
    NSSet *trash = [NSSet setWithArray:s.trash.array];
    NSArray *dupList = [NSUserDefaults.standardUserDefaults arrayForKey:@"dupIDs"];
    NSSet *dupIDs = dupList ? [NSSet setWithArray:dupList] : nil;
    NSMutableSet *queued = [NSMutableSet set];
    for (NSString *name in s.albums) [queued addObjectsFromArray:s.albums[name].array];
    NSInteger token = ++self.refreshToken;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSCalendar *cal = NSCalendar.currentCalendar;
        NSDate *now = [NSDate date];
        NSDate *weekAgo = [now dateByAddingTimeInterval:-7 * 86400];
        NSMutableDictionary<NSNumber *, NSNumber *> *dayLeft = [NSMutableDictionary dictionary]; // year*10000+month*100+day -> unsorted
        __block NSUInteger newThisWeek = 0, onThisDay = 0, totalAll = 0, leftAll = 0, keptAll = 0, dupLeft = 0, dupKept = 0;
        NSMutableArray<NSMutableDictionary *> *months = [NSMutableArray array];
        __block NSInteger lastKey = -1;
        PHFetchResult<PHAsset *> *r = SWFetch(NO, nil);
        [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
            NSDate *d = a.creationDate;
            if (!d) return;
            NSString *ident = a.localIdentifier;
            BOOL trashed = [trash containsObject:ident];
            BOOL unsorted = !trashed && ![kept containsObject:ident];
            if (unsorted && [d compare:weekAgo] == NSOrderedDescending) newThisWeek++;
            NSDateComponents *c = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:d];
            if (unsorted) {
                NSNumber *dk = @(c.year * 10000 + c.month * 100 + c.day);
                dayLeft[dk] = @([dayLeft[dk] unsignedIntegerValue] + 1);
            }
            NSInteger key = c.year * 100 + c.month;
            if (key != lastKey) {
                lastKey = key;
                NSDateComponents *mc = [NSDateComponents new];
                mc.year = c.year; mc.month = c.month; mc.day = 1;
                NSDate *start = [cal dateFromComponents:mc];
                NSDate *end = [cal dateByAddingUnit:NSCalendarUnitMonth value:1 toDate:start options:0];
                [months addObject:[@{@"key": @(key), @"start": start, @"end": end, @"left": @0, @"total": @0, @"kept": @0} mutableCopy]];
            }
            NSMutableDictionary *m = months.lastObject;
            m[@"total"] = @([m[@"total"] unsignedIntegerValue] + 1);
            totalAll++;
            if (unsorted) { m[@"left"] = @([m[@"left"] unsignedIntegerValue] + 1); leftAll++; }
            BOOL keptHere = [kept containsObject:ident] && ![queued containsObject:ident];
            if (keptHere) { m[@"kept"] = @([m[@"kept"] unsignedIntegerValue] + 1); keptAll++; }
            if ([dupIDs containsObject:ident]) { if (unsorted) dupLeft++; else if (keptHere) dupKept++; }
        }];
        // The fetch is sorted, but merge any month that shows up twice (e.g. odd dates) just in case.
        NSMutableDictionary<NSNumber *, NSMutableDictionary *> *byKey = [NSMutableDictionary dictionary];
        NSMutableArray *merged = [NSMutableArray array];
        for (NSMutableDictionary *m in months) {
            NSMutableDictionary *prev = byKey[m[@"key"]];
            if (prev) {
                for (NSString *k in @[@"left", @"total", @"kept"]) prev[k] = @([prev[k] unsignedIntegerValue] + [m[k] unsignedIntegerValue]);
                continue;
            }
            byKey[m[@"key"]] = m;
            [merged addObject:m];
        }
        // The latest day (today, then back a day at a time, up to a year) with unsorted photos from earlier years.
        NSDate *otdDay = nil;
        NSDate *startToday = [cal startOfDayForDate:now];
        for (NSInteger back = 0; back <= 366 && !otdDay; back++) {
            NSDate *day = [cal dateByAddingUnit:NSCalendarUnitDay value:-back toDate:startToday options:0];
            NSDateComponents *dc = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:day];
            NSUInteger n = 0;
            for (NSInteger y = dc.year - 1; y >= dc.year - 60; y--) n += [dayLeft[@(y * 10000 + dc.month * 100 + dc.day)] unsignedIntegerValue];
            if (n) { otdDay = day; onThisDay = n; }
        }
        NSMutableDictionary *counts = [@{@"newThisWeek": @(newThisWeek), @"onThisDay": @(onThisDay), @"months": merged,
                                 @"total": @(totalAll), @"left": @(leftAll), @"keptAll": @(keptAll)} mutableCopy];
        if (dupIDs) { counts[@"dupLeft"] = @(dupLeft); counts[@"dupKept"] = @(dupKept); }
        if (otdDay) counts[@"otdDay"] = otdDay;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (token != self.refreshToken) return;
            self.rows = [self baseRowsWithCounts:counts];
            [self updateHeaderTotal:totalAll left:leftAll];
            [self.table reloadData];
            [self updateChrome];
        });
    });
}

- (void)updateChrome {
    SWStore *s = SWStore.shared;
    NSUInteger marked = s.trash.count;
    SWSetReviewCount(self.navigationItem.rightBarButtonItem, marked);

    NSUInteger q = s.queuedCount;
    NSArray<NSString *> *albums = s.queuedAlbums;
    self.postButton.hidden = YES || q == 0; // the waiting count lives on the sorting screen and in Review
    if (q) {
        NSString *t = albums.count == 1 ? [NSString stringWithFormat:@"%@ waiting for %@", SWFormatCount(q), SWAlbumName(albums[0])]
                                        : [NSString stringWithFormat:@"%@ waiting for %lu shared albums", SWFormatCount(q), (unsigned long)albums.count];
        [self.postButton setTitle:t forState:UIControlStateNormal];
    }
    UIEdgeInsets inset = self.table.contentInset;
    inset.bottom = q ? 72 : 0;
    self.table.contentInset = inset;

    __weak typeof(self) w = self;
    UIAction *reset = [UIAction actionWithTitle:@"Reset" image:[UIImage systemImageNamed:@"arrow.counterclockwise"] identifier:nil handler:^(UIAction *x) {
        UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"Are you sure?"
            message:[NSString stringWithFormat:@"%@ go back in the pile to sort again.", SWPlural(s.kept.count, @"kept photo")]
            preferredStyle:UIAlertControllerStyleAlert];
        [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
        [ac addAction:[UIAlertAction actionWithTitle:@"Reset" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *y) {
            [s.kept removeAllObjects]; [s save]; [w refreshCounts]; [w updateChrome];
        }]];
        [w presentViewController:ac animated:YES completion:nil];
    }];
    reset.attributes = UIMenuElementAttributesDestructive;
    if (s.kept.count == 0) reset.attributes = UIMenuElementAttributesDisabled;
    NSMutableArray<UIMenuElement *> *clearItems = [NSMutableArray array];
    for (NSString *name in albums) {
        UIAction *a = [UIAction actionWithTitle:[NSString stringWithFormat:@"%@  ·  %@", SWAlbumName(name), SWFormatCount(s.albums[name].count)]
                                          image:nil identifier:nil handler:^(UIAction *x) {
            [s.albums removeObjectForKey:name]; [s save]; [w updateChrome];
        }];
        a.attributes = UIMenuElementAttributesDestructive;
        [clearItems addObject:a];
    }
    UIMenu *clearShared = [UIMenu menuWithTitle:@"Clear a Shared Album queue" image:[UIImage systemImageNamed:@"xmark.circle"]
                                     identifier:nil options:0 children:clearItems];
    NSString *freed = s.freedBytes > 0 ? [NSString stringWithFormat:@"Freed %@ so far", [NSByteCountFormatter stringFromByteCount:s.freedBytes countStyle:NSByteCountFormatterCountStyleFile]] : @"Nothing deleted yet";
    UIAction *info = [UIAction actionWithTitle:freed image:[UIImage systemImageNamed:@"sparkles"] identifier:nil handler:^(UIAction *x) {}];
    info.attributes = UIMenuElementAttributesDisabled;
    UIAction *stats = [UIAction actionWithTitle:@"Stats" image:[UIImage systemImageNamed:@"chart.bar.fill"] identifier:nil handler:^(UIAction *x) { [w openStats]; }];
    UIAction *keptPage = [UIAction actionWithTitle:@"Kept photos" image:[UIImage systemImageNamed:@"checkmark.circle"] identifier:nil handler:^(UIAction *x) { [w openKept]; }];
    if (s.kept.count == 0) keptPage.attributes = UIMenuElementAttributesDisabled;
    NSMutableArray<UIMenuElement *> *menuItems = [NSMutableArray arrayWithObjects:info, stats, keptPage, reset, nil];
    if (clearItems.count) [menuItems addObject:clearShared];
    self.navigationItem.leftBarButtonItem.menu = [UIMenu menuWithTitle:@"" children:menuItems];
}

- (void)openReview {
    [self.navigationController pushViewController:[SWInboxViewController withTab:0] animated:YES];
}

- (void)openStats { [self.navigationController pushViewController:[SWStatsViewController new] animated:YES]; }

// Stats arrived after you'd already been sorting. Once, rebuild the totals from what Sweep still
// remembers: kept, waiting to delete, queued, posted and what it hid. Deleted counts and the daily
// chart can't be rebuilt; Sweep never wrote those down before.
- (void)backfillStats {
    SWStore *s = SWStore.shared;
    if ([s.stats[@"backfilled"] boolValue]) return;
    NSSet *kept = [NSSet setWithArray:s.kept.array];
    NSMutableDictionary *queuedAlbum = [NSMutableDictionary dictionary];
    for (NSString *name in s.albums) for (NSString *ident in s.albums[name]) queuedAlbum[ident] = name;
    NSDictionary *postedTo = [s.postedTo copy], *batches = [s.batches copy];
    NSSet *trash = [NSSet setWithArray:s.trash.array];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        PHFetchOptions *o = [PHFetchOptions new];
        o.includeHiddenAssets = YES;
        o.predicate = [NSPredicate predicateWithFormat:@"isHidden == YES"];
        __block NSInteger hiddenBySweep = 0;
        [[PHAsset fetchAssetsWithOptions:o] enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
            if ([kept containsObject:a.localIdentifier]) hiddenBySweep++;
        }];
        dispatch_async(dispatch_get_main_queue(), ^{
            if ([s.stats[@"backfilled"] boolValue]) return;
            NSInteger queuedShare = 0, queuedHidden = 0;
            for (NSString *ident in queuedAlbum) { if ([queuedAlbum[ident] isEqualToString:SWHiddenKey]) queuedHidden++; else queuedShare++; }
            NSInteger posted = postedTo.count, leftSwipes = 0;
            for (NSString *ident in trash) if (!postedTo[ident]) leftSwipes++;
            NSInteger keptPure = (NSInteger)kept.count - (NSInteger)queuedAlbum.count - hiddenBySweep;
            void (^atLeast)(NSString *, NSInteger) = ^(NSString *k, NSInteger v) { if ([s.stats[k] integerValue] < v) s.stats[k] = @(v); };
            atLeast(@"swipedKeep", MAX(0, keptPure));
            atLeast(@"swipedDelete", leftSwipes);
            atLeast(@"swipedShare", queuedShare + posted);
            atLeast(@"swipedHidden", queuedHidden + hiddenBySweep);
            atLeast(@"hidden", hiddenBySweep);
            atLeast(@"posted", posted);
            NSMutableDictionary *byAlbum = s.stats[@"postedByAlbum"];
            NSMutableDictionary *found = [NSMutableDictionary dictionary];
            for (NSString *ident in postedTo) {
                NSString *album = batches[postedTo[ident]][@"album"];
                if (album) found[album] = @([found[album] integerValue] + 1);
            }
            for (NSString *album in found) if ([byAlbum[album] integerValue] < [found[album] integerValue]) byAlbum[album] = found[album];
            s.stats[@"backfilled"] = @YES;
            [s save];
        });
    });
}
- (void)openKept { [self.navigationController pushViewController:[SWKeptViewController new] animated:YES]; }

// "4,210 of 12,400 sorted" card above the rows; tap for Stats.
- (void)buildHeader {
    self.header = [[UIControl alloc] initWithFrame:CGRectMake(0, 0, self.view.bounds.size.width, 78)];
    [self.header addTarget:self action:@selector(openStats) forControlEvents:UIControlEventTouchUpInside];
    self.headerTitle = [UILabel new];
    self.headerTitle.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    self.headerTitle.text = @"Counting your library…";
    [self.header addSubview:self.headerTitle];
    self.headerDetail = [UILabel new];
    self.headerDetail.font = [UIFont systemFontOfSize:14 weight:UIFontWeightMedium];
    self.headerDetail.textColor = UIColor.secondaryLabelColor;
    self.headerDetail.textAlignment = NSTextAlignmentRight;
    [self.header addSubview:self.headerDetail];
    self.headerTrack = [UIView new];
    self.headerTrack.backgroundColor = UIColor.tertiarySystemFillColor;
    self.headerTrack.layer.cornerRadius = 4;
    self.headerTrack.clipsToBounds = YES;
    [self.header addSubview:self.headerTrack];
    self.headerFill = [UIView new];
    self.headerFill.backgroundColor = UIColor.labelColor;
    self.headerFill.layer.cornerRadius = 4;
    [self.headerTrack addSubview:self.headerFill];
    self.table.tableHeaderView = self.header;
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGFloat W = self.view.bounds.size.width;
    CGFloat l = 18 + self.view.safeAreaInsets.left, r = W - 18 - self.view.safeAreaInsets.right;
    if (self.header.frame.size.width != W) { self.header.frame = CGRectMake(0, 0, W, 78); self.table.tableHeaderView = self.header; }
    self.headerTitle.frame = CGRectMake(l, 12, r - l - 110, 24);
    self.headerDetail.frame = CGRectMake(r - 110, 12, 110, 24);
    self.headerTrack.frame = CGRectMake(l, 44, r - l, 8);
    self.headerFill.frame = CGRectMake(0, 0, (r - l) * self.headerProgress, 8);
}

- (void)updateHeaderTotal:(NSUInteger)total left:(NSUInteger)left {
    NSUInteger sorted = total - MIN(left, total);
    self.headerProgress = total ? (CGFloat)sorted / total : 0;
    self.headerTitle.text = left == 0 && total ? @"Everything's sorted 🎉"
        : [NSString stringWithFormat:@"%@ of %@ sorted", SWFormatCount(sorted), SWFormatCount(total)];
    NSMutableAttributedString *d = [[NSMutableAttributedString alloc] initWithString:
        [NSString stringWithFormat:@"%d%%  Stats ", (int)floor(self.headerProgress * 100)]
        attributes:@{NSFontAttributeName: self.headerDetail.font, NSForegroundColorAttributeName: UIColor.secondaryLabelColor}];
    [d appendAttributedString:SWSymbolText(@"chevron.right", @"", [UIFont systemFontOfSize:12 weight:UIFontWeightBold], UIColor.tertiaryLabelColor)];
    self.headerDetail.attributedText = d;
    [UIView animateWithDuration:0.4 animations:^{ [self.view setNeedsLayout]; [self.view layoutIfNeeded]; }];
}

- (void)unkeepMonthFromUnused:(NSDate *)from to:(NSDate *)to {
    SWStore *s = SWStore.shared;
    PHFetchResult<PHAsset *> *r = [PHAsset fetchAssetsWithLocalIdentifiers:s.kept.array options:nil];
    NSMutableArray *ids = [NSMutableArray array];
    [r enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        if (a.creationDate && [a.creationDate compare:from] != NSOrderedAscending && [a.creationDate compare:to] == NSOrderedAscending
            && ![s.albums.allValues filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSOrderedSet *o, NSDictionary *b) { return [o containsObject:a.localIdentifier]; }]].count)
            [ids addObject:a.localIdentifier];
    }];
    for (NSString *ident in ids) [s.kept removeObject:ident];
    [s save];
    [self refreshCounts];
    [self updateChrome];
}


- (void)postShared {
    // Opens the Shared Albums screen: check and fix what's queued, then post each album.
    [self.navigationController pushViewController:[SWInboxViewController withTab:1] animated:YES];
}

- (NSInteger)tableView:(UITableView *)tv numberOfRowsInSection:(NSInteger)section { return self.rows.count; }

- (UITableViewCell *)tableView:(UITableView *)tv cellForRowAtIndexPath:(NSIndexPath *)ip {
    SWRowCell *cell = [tv dequeueReusableCellWithIdentifier:@"row" forIndexPath:ip];
    [cell configure:self.rows[ip.row]];
    return cell;
}

// Swipe a category left (like Mail), words only:
//   Browse         – camera roll: just look through everything
//   See kept       – what you kept here; pick any to sort again
//   Redo month     – months: every decision in the month goes back in the pile
//   Keep the rest  – months: keep everything you haven't sorted, so the month is done
// A swipe action drawn as its own rounded tile (icon over a word), floating on the background.
static UIImage *SWActionTile(NSString *symbol, NSString *title, UIColor *color) {
    CGSize S = CGSizeMake(74, 68);
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:S];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [color setFill];
        [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(3, 0, S.width - 6, S.height) cornerRadius:14] fill];
        UIImage *icon = [[UIImage systemImageNamed:symbol withConfiguration:
            [UIImageSymbolConfiguration configurationWithPointSize:19 weight:UIImageSymbolWeightSemibold]] imageWithTintColor:UIColor.whiteColor];
        [icon drawAtPoint:CGPointMake((S.width - icon.size.width) / 2, 13)];
        NSDictionary *at = @{NSFontAttributeName: [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold],
                             NSForegroundColorAttributeName: UIColor.whiteColor};
        CGSize ts = [title sizeWithAttributes:at];
        [title drawAtPoint:CGPointMake((S.width - ts.width) / 2, S.height - ts.height - 11) withAttributes:at];
    }];
    return [img imageWithRenderingMode:UIImageRenderingModeAlwaysOriginal];
}

static UIContextualAction *SWTileAction(UITableView *tv, NSString *symbol, NSString *title, UIColor *color, NSString *label,
                                        void (^go)(void)) {
    UIContextualAction *a = [UIContextualAction contextualActionWithStyle:UIContextualActionStyleNormal title:nil
        handler:^(UIContextualAction *x, UIView *v, void (^done)(BOOL)) { go(); done(YES); }];
    a.image = SWActionTile(symbol, title, color);
    a.backgroundColor = tv.backgroundColor ?: UIColor.systemBackgroundColor;
    a.accessibilityLabel = label;
    return a;
}

- (UISwipeActionsConfiguration *)tableView:(UITableView *)tv trailingSwipeActionsConfigurationForRowAtIndexPath:(NSIndexPath *)ip {
    SWRow *row = self.rows[ip.row];
    __weak typeof(self) w = self;
    NSMutableArray<UIContextualAction *> *actions = [NSMutableArray array];
    if (row.kind == SWRowOnThisDay) {
        [actions addObject:SWTileAction(tv, @"calendar", @"Pick day", SWHex(0xC0895E), @"Choose a day", ^{ [w pickOnThisDay:ip]; })];
        if (row.monthStart && ![NSCalendar.currentCalendar isDateInToday:row.monthStart])
            [actions addObject:SWTileAction(tv, @"sun.max", @"Today", SWHex(0x6F8FB3), @"Today's photos", ^{ [w openOnThisDay:[NSDate date] at:ip]; })];
        [actions addObject:SWTileAction(tv, @"checkmark.circle", @"Kept", SWHex(0x6E9C84), @"Kept photos from this day", ^{ [w keptOnThisDay:row.monthStart ?: [NSDate date]]; })];
        UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:actions];
        cfg.performsFirstActionWithFullSwipe = NO;
        return cfg;
    }

    // Listed right to left as they appear: the first one sits next to the row.
    if (row.kind == SWRowRecents)
        [actions addObject:SWTileAction(tv, @"square.grid.2x2", @"Browse", SWHex(0x6F8FB3), @"Browse camera roll", ^{ [w openCameraRoll]; })];
    NSString *keptTitle = row.keptCount ? [NSString stringWithFormat:@"Kept %@", SWFormatCount(row.keptCount)] : @"None kept";
    [actions addObject:SWTileAction(tv, @"checkmark.circle", keptTitle, row.keptCount ? SWHex(0x6E9C84) : SWHex(0xA3A3A8), @"See kept photos", ^{
        if (!row.keptCount) return;
        SWKeptViewController *k = [SWKeptViewController new];
        if (row.kind == SWRowMonth) { k.from = row.monthStart; k.to = row.monthEnd; }
        if (row.kind == SWRowDuplicates) k.onlyIDs = [NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"dupIDs"] ?: @[]];
        [w.navigationController pushViewController:k animated:YES];
    })];
    if (row.kind == SWRowMonth && row.total > row.leftCount)
        [actions addObject:SWTileAction(tv, @"arrow.counterclockwise", @"Redo", SWHex(0xC0895E), @"Sort this month again", ^{ [w startOverMonth:row]; })];
    if (row.kind == SWRowMonth && row.leftCount > 0)
        [actions addObject:SWTileAction(tv, @"tray.and.arrow.down", @"Keep rest", SWHex(0x8A80B5), @"Keep the rest of this month", ^{ [w keepRestOfMonth:row]; })];
    UISwipeActionsConfiguration *cfg = [UISwipeActionsConfiguration configurationWithActions:actions];
    cfg.performsFirstActionWithFullSwipe = NO;
    return cfg;
}

- (void)openLibrary {
    [self.navigationController pushViewController:[SWLibraryViewController new] animated:YES];
}

- (void)openOnThisDay:(NSDate *)day at:(NSIndexPath *)ip {
    if (ip.row >= (NSInteger)self.rows.count) return;
    self.rows[ip.row].monthStart = day;
    [self tableView:self.table didSelectRowAtIndexPath:ip];
}

- (void)pickOnThisDay:(NSIndexPath *)ip {
    UIViewController *vc = [UIViewController new];
    UIDatePicker *dp = [UIDatePicker new];
    dp.datePickerMode = UIDatePickerModeDate;
    if ([dp respondsToSelector:@selector(setPreferredDatePickerStyle:)]) dp.preferredDatePickerStyle = UIDatePickerStyleInline;
    dp.maximumDate = [NSDate date];
    dp.date = self.rows[ip.row].monthStart ?: [NSDate date];
    dp.translatesAutoresizingMaskIntoConstraints = NO;
    vc.view.backgroundColor = UIColor.systemBackgroundColor;
    [vc.view addSubview:dp];
    [NSLayoutConstraint activateConstraints:@[
        [dp.leadingAnchor constraintEqualToAnchor:vc.view.leadingAnchor constant:12],
        [dp.trailingAnchor constraintEqualToAnchor:vc.view.trailingAnchor constant:-12],
        [dp.topAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.topAnchor constant:8],
    ]];
    vc.title = @"Pick a day";
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    __weak typeof(self) w = self;
    __weak UIViewController *wvc = vc;
    vc.navigationItem.leftBarButtonItem = [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemCancel primaryAction:
        [UIAction actionWithTitle:@"" image:nil identifier:nil handler:^(UIAction *x) { [wvc dismissViewControllerAnimated:YES completion:nil]; }]];
    vc.navigationItem.rightBarButtonItem = [[UIBarButtonItem alloc] initWithTitle:@"Go" style:UIBarButtonItemStyleDone target:nil action:nil];
    vc.navigationItem.rightBarButtonItem.primaryAction = [UIAction actionWithTitle:@"Go" image:nil identifier:nil handler:^(UIAction *x) {
        NSDate *day = dp.date;
        [wvc dismissViewControllerAnimated:YES completion:^{ [w openOnThisDay:day at:ip]; }];
    }];
    if ([nav respondsToSelector:@selector(sheetPresentationController)]) {
        id sheet = [nav valueForKey:@"sheetPresentationController"];
        Class det = NSClassFromString(@"UISheetPresentationControllerDetent");
        if (sheet && det) [sheet setValue:@[[det performSelector:@selector(mediumDetent)], [det performSelector:@selector(largeDetent)]] forKey:@"detents"];
    }
    [self presentViewController:nav animated:YES completion:nil];
}

- (void)keptOnThisDay:(NSDate *)day {
    NSCalendar *cal = NSCalendar.currentCalendar;
    NSDateComponents *t = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:day];
    NSSet *kept = [NSSet setWithArray:SWStore.shared.kept.array];
    NSMutableSet *ids = [NSMutableSet set];
    [SWFetch(NO, nil) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
        if (!a.creationDate || ![kept containsObject:a.localIdentifier]) return;
        NSDateComponents *dc = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:a.creationDate];
        if (dc.month == t.month && dc.day == t.day && dc.year < t.year) [ids addObject:a.localIdentifier];
    }];
    SWKeptViewController *k = [SWKeptViewController new];
    k.onlyIDs = ids;
    [self.navigationController pushViewController:k animated:YES];
}

- (void)openCameraRoll {
    SWAlbumBrowserViewController *b = [SWAlbumBrowserViewController new];
    b.cameraRoll = YES;
    [self.navigationController pushViewController:b animated:YES];
}

- (NSArray<PHAsset *> *)assetsInMonth:(SWRow *)row {
    NSMutableArray *out = [NSMutableArray array];
    NSPredicate *p = [NSPredicate predicateWithFormat:@"creationDate >= %@ AND creationDate < %@", row.monthStart, row.monthEnd];
    [SWFetch(YES, p) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) { [out addObject:a]; }];
    return out;
}

- (void)startOverMonth:(SWRow *)row {
    SWStore *s = SWStore.shared;
    NSMutableSet *locked = [NSMutableSet setWithArray:s.postedTo.allKeys]; // posted: waiting for their checked delete
    for (NSString *name in s.albums) [locked addObjectsFromArray:s.albums[name].array]; // queued for an album
    NSMutableArray *kept = [NSMutableArray array], *marked = [NSMutableArray array];
    for (PHAsset *a in [self assetsInMonth:row]) {
        NSString *ident = a.localIdentifier;
        if ([locked containsObject:ident]) continue;
        if ([s.kept containsObject:ident]) [kept addObject:ident];
        else if ([s.trash containsObject:ident]) [marked addObject:ident];
    }
    if (!kept.count && !marked.count) return;
    NSMutableArray *parts = [NSMutableArray array];
    if (kept.count) [parts addObject:[NSString stringWithFormat:@"%@ kept", SWFormatCount(kept.count)]];
    if (marked.count) [parts addObject:[NSString stringWithFormat:@"%@ marked for deleting", SWFormatCount(marked.count)]];
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Start %@ over?", row.title]
        message:[NSString stringWithFormat:@"The %@ go back in the pile, so you can swipe the whole month again. Photos waiting for a shared album stay put.",
                 [parts componentsJoinedByString:@" and "]] preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) w = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"Start over" style:UIAlertActionStyleDestructive handler:^(UIAlertAction *x) {
        for (NSString *ident in kept) [s.kept removeObject:ident];
        for (NSString *ident in marked) [s.trash removeObject:ident];
        [s save];
        [w refreshCounts];
        [w updateChrome];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)keepRestOfMonth:(SWRow *)row {
    SWStore *s = SWStore.shared;
    NSMutableArray *rest = [NSMutableArray array];
    for (PHAsset *a in [self assetsInMonth:row])
        if (![s.kept containsObject:a.localIdentifier] && ![s.trash containsObject:a.localIdentifier]) [rest addObject:a.localIdentifier];
    if (!rest.count) return;
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Keep the rest of %@?", row.title]
        message:[NSString stringWithFormat:@"The %@ you haven't sorted are marked as kept, and the month is done. You can bring them back with Kept.",
                 SWPlural(rest.count, @"photo")] preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) w = self;
    [ac addAction:[UIAlertAction actionWithTitle:@"Keep them" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) {
        for (NSString *ident in rest) [s.kept addObject:ident];
        [s save];
        [w refreshCounts];
        [w updateChrome];
    }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)sortKeptAgainIn:(SWRow *)row {
    SWStore *s = SWStore.shared;
    NSMutableSet *queued = [NSMutableSet set];
    for (NSString *name in s.albums) [queued addObjectsFromArray:s.albums[name].array];
    NSSet *dups = row.kind == SWRowDuplicates ? [NSSet setWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"dupIDs"] ?: @[]] : nil;
    NSMutableArray<NSString *> *ids = [NSMutableArray array];
    if (row.kind == SWRowMonth) {
        [[PHAsset fetchAssetsWithLocalIdentifiers:s.kept.array options:nil] enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
            if (a.creationDate && [a.creationDate compare:row.monthStart] != NSOrderedAscending && [a.creationDate compare:row.monthEnd] == NSOrderedAscending)
                [ids addObject:a.localIdentifier];
        }];
    } else {
        for (NSString *ident in s.kept) if (!dups || [dups containsObject:ident]) [ids addObject:ident];
    }
    [ids filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(NSString *ident, NSDictionary *b) { return ![queued containsObject:ident]; }]];
    if (!ids.count) return;
    __weak typeof(self) w = self;
    dispatch_block_t go = ^{
        for (NSString *ident in ids) [s.kept removeObject:ident];
        [s save];
        [[[UINotificationFeedbackGenerator alloc] init] notificationOccurred:UINotificationFeedbackTypeSuccess];
        [w refreshCounts];
        [w updateChrome];
    };
    if (row.kind == SWRowMonth) { go(); return; }
    // Recents, Random and Duplicates reach across the whole library: check first.
    NSString *what = row.kind == SWRowDuplicates ? @"kept duplicates" : @"photos you've kept";
    UIAlertController *ac = [UIAlertController alertControllerWithTitle:[NSString stringWithFormat:@"Sort %@ again?", SWPlural(ids.count, @"photo")]
        message:[NSString stringWithFormat:@"All %@ go back in the pile. To pick just some, use Kept instead.", what]
        preferredStyle:UIAlertControllerStyleAlert];
    [ac addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [ac addAction:[UIAlertAction actionWithTitle:@"Sort again" style:UIAlertActionStyleDefault handler:^(UIAlertAction *x) { go(); }]];
    [self presentViewController:ac animated:YES completion:nil];
}

- (void)tableView:(UITableView *)tv didSelectRowAtIndexPath:(NSIndexPath *)ip {
    if (!self.authorized) return;
    SWRow *row = self.rows[ip.row];
    if (row.kind == SWRowDuplicates) {
        [self.navigationController pushViewController:[SWDuplicatesViewController new] animated:YES];
        return;
    }
    SWCategory *c = [SWCategory new];
    switch (row.kind) {
        case SWRowRecents:
            c.title = @"Camera Roll";
            c.build = ^NSDictionary *(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
                NSMutableArray *q = [NSMutableArray array];
                [SWFetch(NO, nil) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
                    if (![kept containsObject:a.localIdentifier] && ![trash containsObject:a.localIdentifier]) [q addObject:a];
                }];
                return @{@"queue": q};
            };
            break;
        case SWRowRandom:
            c.title = @"Random";
            c.build = ^NSDictionary *(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
                NSMutableArray *q = [NSMutableArray array];
                [SWFetch(NO, nil) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
                    if (![kept containsObject:a.localIdentifier] && ![trash containsObject:a.localIdentifier]) [q addObject:a];
                }];
                for (NSUInteger i = q.count; i > 1; i--) [q exchangeObjectAtIndex:i - 1 withObjectAtIndex:arc4random_uniform((uint32_t)i)];
                return @{@"queue": q};
            };
            break;
        case SWRowOnThisDay: {
            // Today, or (once today is done) the latest earlier day that still has photos to sort.
            NSDate *day = row.monthStart ?: [NSDate date];
            BOOL isToday = [NSCalendar.currentCalendar isDateInToday:day];
            static NSDateFormatter *tf;
            if (!tf) { tf = [NSDateFormatter new]; tf.dateFormat = @"MMMM d"; }
            c.title = isToday ? @"On This Day" : [NSString stringWithFormat:@"On %@", [tf stringFromDate:day]];
            c.emptyText = @"Nothing from this day in past years.";
            // Includes photos you kept before: it's about memories, not just unsorted photos.
            c.build = ^NSDictionary *(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
                NSCalendar *cal = NSCalendar.currentCalendar;
                NSDateComponents *t = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:day];
                NSMutableArray *q = [NSMutableArray array];
                NSMutableDictionary *captions = [NSMutableDictionary dictionary];
                [SWFetch(NO, nil) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
                    if (!a.creationDate || [trash containsObject:a.localIdentifier]) return;
                    NSDateComponents *dc = [cal components:NSCalendarUnitYear | NSCalendarUnitMonth | NSCalendarUnitDay fromDate:a.creationDate];
                    if (dc.month == t.month && dc.day == t.day && dc.year < t.year) {
                        [q addObject:a];
                        NSInteger y = t.year - dc.year;
                        captions[a.localIdentifier] = y == 1 ? @"1 yr ago" : [NSString stringWithFormat:@"%ld yrs ago", (long)y];
                    }
                }];
                return @{@"queue": q, @"captions": captions};
            };
            break;
        }
        case SWRowDuplicates:
            c.title = @"Duplicates";
            c.emptyText = @"No duplicates or near-duplicates found.";
            c.build = ^NSDictionary *(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
                NSDictionary *res = SWFindDuplicates(kept, trash, progress);
                NSMutableArray *ids = [NSMutableArray array];
                for (PHAsset *a in res[@"queue"]) [ids addObject:a.localIdentifier];
                // Merge with what earlier scans found, so kept duplicates can still be sent back.
                NSMutableOrderedSet *all = [NSMutableOrderedSet orderedSetWithArray:[NSUserDefaults.standardUserDefaults arrayForKey:@"dupIDs"] ?: @[]];
                [all addObjectsFromArray:ids];
                [NSUserDefaults.standardUserDefaults setObject:all.array forKey:@"dupIDs"];
                return res;
            };
            break;
        case SWRowMonth: {
            c.title = row.title;
            NSDate *start = row.monthStart, *end = row.monthEnd;
            c.build = ^NSDictionary *(NSSet *kept, NSSet *trash, void (^progress)(NSString *)) {
                NSMutableArray *q = [NSMutableArray array];
                NSPredicate *p = [NSPredicate predicateWithFormat:@"creationDate >= %@ AND creationDate < %@", start, end];
                [SWFetch(YES, p) enumerateObjectsUsingBlock:^(PHAsset *a, NSUInteger i, BOOL *stop) {
                    if (![kept containsObject:a.localIdentifier] && ![trash containsObject:a.localIdentifier]) [q addObject:a];
                }];
                return @{@"queue": q};
            };
            break;
        }
    }
    SWSwipeViewController *vc = [SWSwipeViewController new];
    vc.category = c;
    [self.navigationController pushViewController:vc animated:YES];
}
@end

#pragma mark - App

@interface SWAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@end

#pragma mark - Self-test (for checking a build without a Mac)

@interface SWSwipeViewController (SelfTest)
- (void)openTray;
- (void)cancelPick;
- (void)skip;
- (void)undo;
@end

static NSString *SWDocs(NSString *name) {
    return [[NSHomeDirectory() stringByAppendingPathComponent:@"Documents"] stringByAppendingPathComponent:name];
}

static void SWLogLine(NSString *line) {
    NSString *path = SWDocs(@"selftest/log.txt");
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    [[old stringByAppendingFormat:@"%@ %@\n", [NSDate date], line] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void SWExceptionHandler(NSException *e) {
    NSString *text = [NSString stringWithFormat:@"%@\n%@: %@\n%@\n", [NSDate date], e.name, e.reason,
                      [e.callStackSymbols componentsJoinedByString:@"\n"]];
    [text writeToFile:SWDocs(@"sweep-exception.txt") atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static void SWShot(UIWindow *win, NSString *name) {
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithBounds:win.bounds];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [win drawViewHierarchyInRect:win.bounds afterScreenUpdates:YES];
    }];
    [UIImageJPEGRepresentation(img, 0.7) writeToFile:SWDocs([NSString stringWithFormat:@"selftest/%@.jpg", name]) atomically:YES];
    SWLogLine([@"shot " stringByAppendingString:name]);
}

// Opens each screen in turn and saves a screenshot of it to Documents/selftest (Files app: On My
// iPhone > Sweep). Decisions made during the run are undone so nothing in the library changes.
static void SWRunSelfTest(UIWindow *win) {
    NSFileManager *fm = NSFileManager.defaultManager;
    [fm removeItemAtPath:SWDocs(@"selftest") error:nil];
    [fm createDirectoryAtPath:SWDocs(@"selftest") withIntermediateDirectories:YES attributes:nil error:nil];
    UINavigationController *nav = (UINavigationController *)win.rootViewController;
    SWHomeViewController *home = (SWHomeViewController *)nav.viewControllers.firstObject;
    NSString *shared = [PHAssetCollection fetchAssetCollectionsWithType:PHAssetCollectionTypeAlbum
        subtype:PHAssetCollectionSubtypeAlbumCloudShared options:nil].firstObject.localizedTitle;

    NSArray *steps = @[
        ^{ [nav popToRootViewControllerAnimated:NO]; },
        ^{ SWShot(win, @"01-home"); [nav pushViewController:[SWLibraryViewController new] animated:NO]; },
        ^{ SWShot(win, @"02-library"); [nav popToRootViewControllerAnimated:NO];
           [home.table setContentOffset:CGPointMake(0, 300) animated:NO]; },
        ^{ SWShot(win, @"03-home-scrolled"); [home.table setContentOffset:CGPointZero animated:NO];
           [home tableView:home.table didSelectRowAtIndexPath:[NSIndexPath indexPathForRow:0 inSection:0]]; },
        ^{ SWShot(win, @"04-swipe"); },
        ^{ SWSwipeViewController *sv = (SWSwipeViewController *)nav.topViewController;
           if ([sv isKindOfClass:SWSwipeViewController.class]) [sv openTray]; },
        ^{ SWShot(win, @"05-tray"); SWSwipeViewController *sv = (SWSwipeViewController *)nav.topViewController;
           if ([sv isKindOfClass:SWSwipeViewController.class]) [sv cancelPick]; },
        ^{ SWSwipeViewController *sv = (SWSwipeViewController *)nav.topViewController;
           if ([sv isKindOfClass:SWSwipeViewController.class]) [sv skip]; },
        ^{ SWShot(win, @"06-after-skip"); SWSwipeViewController *sv = (SWSwipeViewController *)nav.topViewController;
           if ([sv isKindOfClass:SWSwipeViewController.class]) [sv undo]; },
        ^{ SWShot(win, @"07-after-undo"); if (shared) SWShowPeople(nav.topViewController, shared); },
        ^{ SWShot(win, @"08-members"); [nav.topViewController dismissViewControllerAnimated:NO completion:nil];
           [nav popToRootViewControllerAnimated:NO]; },
        ^{ SWLogLine(@"done"); SWProbeIfAsked(); },
    ];
    SWLogLine(@"start");
    for (NSUInteger i = 0; i < steps.count; i++) {
        dispatch_block_t step = steps[i];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)((1 + i * 2.5) * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            @try { step(); } @catch (NSException *e) { SWLogLine([NSString stringWithFormat:@"step %lu threw %@: %@", (unsigned long)i, e.name, e.reason]); }
        });
    }
}

@implementation SWAppDelegate
- (BOOL)application:(UIApplication *)app didFinishLaunchingWithOptions:(NSDictionary *)opts {
    self.window = [[UIWindow alloc] initWithFrame:UIScreen.mainScreen.bounds];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:[SWHomeViewController new]];
    self.window.rootViewController = nav;
    NSSetUncaughtExceptionHandler(&SWExceptionHandler);
    self.window.tintColor = UIColor.systemIndigoColor;
    [self.window makeKeyAndVisible];
    return YES;
}

- (void)applicationDidBecomeActive:(UIApplication *)app {
    SWForgetAlbumCaches(); // shared albums may have changed while Sweep was away
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(SWAppDelegate.class));
    }
}
