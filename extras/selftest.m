// Self-test and shared-album probe, taken out of the app. Not built: the Makefile only compiles main.m.
// To use again, paste these back into main.m above `@implementation SWAppDelegate` (they need
// SWDocs, SWShowPeople and the screen classes from there) and add a menu item that calls
// SWRunSelfTest(view.window). Results land in Documents/selftest; pull them with
//   ios.exe fsync --app=com.pavangovu.sweep pull --srcPath=Documents --dstPath=<dir>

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

@interface SWSwipeViewController (SelfTest)
- (void)openTray;
- (void)cancelPick;
- (void)skip;
- (void)undo;
@end

static void SWLogLine(NSString *line) {
    NSString *path = SWDocs(@"selftest/log.txt");
    NSString *old = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil] ?: @"";
    [[old stringByAppendingFormat:@"%@ %@\n", [NSDate date], line] writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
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
