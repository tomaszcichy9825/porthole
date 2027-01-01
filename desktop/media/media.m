// Bridge to Apple's networking, Keychain and video decoders. It carries out what Blood decides:
// every policy (what to fetch, which source to show, when to reconnect) lives in src/.
//
// Results come back through one event queue that Blood drains with pm_next/pm_take. Decoded
// frames are handed over as CVPixelBuffers, which the UI binds as textures without copying.
#import <AVFoundation/AVFoundation.h>
#import <AppKit/AppKit.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Security/Security.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#import <CommonCrypto/CommonDigest.h>
#import <os/lock.h>
#include <stdatomic.h>
#include <time.h>

uint64_t blood_ui_post_event(uint64_t host, uint64_t kind, uint64_t mods, int64_t a, int64_t b);

enum { MAX_CAMS = 16, CACHED_FRAMES = 400, CLIPS_IN_MEMORY = 16, STILL_FETCHES = 4, THUMBS_KEPT = 300 };
enum { SRC_PREVIEW = 0, SRC_PLAY = 1, SRC_LIVE = 2, SRC_COUNT = 3 };
enum { EV_HTTP = 1, EV_LIVE_DATA = 2, EV_LIVE_TEXT = 3, EV_LIVE_CLOSED = 4, EV_PINCH = 5, EV_CLIP = 6, EV_LOGIN = 7, EV_THUMB = 8, EV_SAVED = 9 };
static const long long PREVIEW_CACHE_BYTES = 2LL << 30;

static _Atomic uint64_t g_host;
static void wake(void) {
    uint64_t h = atomic_load(&g_host);
    if (h) blood_ui_post_event(h, 1, 0, 0, 0);
}

static NSString *str(const uint8_t *p, size_t n) {
    return [[NSString alloc] initWithBytes:p length:n encoding:NSUTF8StringEncoding] ?: @"";
}

// ---- events ----------------------------------------------------------------------------------

@interface PMEvent : NSObject
@property uint32_t kind; @property uint64_t ident; @property int64_t status; @property NSData *data;
@end
@implementation PMEvent @end

static NSMutableArray<PMEvent *> *g_events;
static os_unfair_lock g_events_lock = OS_UNFAIR_LOCK_INIT;
static NSData *g_taken;

static void push_event(uint32_t kind, uint64_t ident, int64_t status, NSData *data) {
    PMEvent *e = [PMEvent new];
    e.kind = kind; e.ident = ident; e.status = status; e.data = data ?: [NSData data];
    os_unfair_lock_lock(&g_events_lock);
    [g_events addObject:e];
    os_unfair_lock_unlock(&g_events_lock);
    wake();
}

uint32_t pm_next(uint64_t *ident, int64_t *status, uint64_t *len) {
    os_unfair_lock_lock(&g_events_lock);
    PMEvent *e = g_events.firstObject;
    if (e) [g_events removeObjectAtIndex:0];
    os_unfair_lock_unlock(&g_events_lock);
    if (!e) return 0;
    *ident = e.ident; *status = e.status; *len = e.data.length;
    g_taken = e.data;
    return e.kind;
}

uint64_t pm_take(uint8_t *out, size_t cap) {
    size_t n = MIN(cap, g_taken.length);
    memcpy(out, g_taken.bytes, n);
    g_taken = nil;
    return n;
}

// ---- cameras ---------------------------------------------------------------------------------

@interface Clip : NSObject {
@public
    CFMutableArrayRef samples;
    double *pts;
    bool *sync;
    long count;
}
@property uint64_t ident;
@end
@implementation Clip
- (void)dealloc { if (samples) CFRelease(samples); free(pts); free(sync); }
@end

@interface Cam : NSObject {
@public
    os_unfair_lock lock;
    CVPixelBufferRef front[SRC_COUNT];
    double frontPts[SRC_COUNT];
    bool fresh[SRC_COUNT];
    CVPixelBufferRef held;

    uint64_t wantClip; double wantTime; bool seekQueued;
    VTDecompressionSessionRef previewVT;
    CMFormatDescriptionRef previewFmt;
    uint64_t atClip; long atIndex; long shownIndex; uint64_t shownClip;
    uint64_t wantStill, shownStill;

    VTDecompressionSessionRef liveVT;
    CMFormatDescriptionRef liveFmt;
    bool liveNeedsKey;
}
@property dispatch_queue_t previewQ, liveQ;
@property NSMutableDictionary<NSNumber *, Clip *> *clips;
@property NSMutableArray<NSNumber *> *clipOrder;
@property NSMutableDictionary<NSNumber *, id> *frames;
@property NSMutableArray<NSNumber *> *frameOrder;
@property NSMutableDictionary<NSNumber *, NSData *> *stills;
@property NSMutableSet<NSNumber *> *stillFetches;
@property NSURLSessionWebSocketTask *ws;
@property AVPlayer *player; @property AVPlayerItemVideoOutput *output;
@property double pendingSeek; @property float rate; @property BOOL seeking, ended;
@property uint64_t playGen;
@end
@implementation Cam @end

static Cam *g_cams[MAX_CAMS];
static NSURLSession *g_http;
static NSString *g_base;

static Cam *cam_at(uint64_t i) { return i < MAX_CAMS ? g_cams[i] : nil; }

static void publish(Cam *c, int src, CVPixelBufferRef pb, double pts) {
    CVPixelBufferRetain(pb);
    os_unfair_lock_lock(&c->lock);
    CVPixelBufferRef old = c->front[src];
    c->front[src] = pb; c->frontPts[src] = pts; c->fresh[src] = true;
    os_unfair_lock_unlock(&c->lock);
    if (old) CVPixelBufferRelease(old);
    wake();
}

static void clear_source(Cam *c, int src) {
    os_unfair_lock_lock(&c->lock);
    CVPixelBufferRef old = c->front[src];
    c->front[src] = NULL; c->fresh[src] = false;
    os_unfair_lock_unlock(&c->lock);
    if (old) CVPixelBufferRelease(old);
}

static NSDictionary *bgra_attrs(void) {
    return @{ (id)kCVPixelBufferPixelFormatTypeKey: @(kCVPixelFormatType_32BGRA),
              (id)kCVPixelBufferIOSurfacePropertiesKey: @{},
              (id)kCVPixelBufferMetalCompatibilityKey: @YES };
}

static VTDecompressionSessionRef make_decoder(CMFormatDescriptionRef fmt) {
    VTDecompressionSessionRef s = NULL;
    VTDecompressionSessionCreate(NULL, fmt, NULL, (__bridge CFDictionaryRef)bgra_attrs(), NULL, &s);
    return s;
}

static void drop_decoder(VTDecompressionSessionRef *s) {
    if (!*s) return;
    VTDecompressionSessionInvalidate(*s);
    CFRelease(*s);
    *s = NULL;
}

// The newest decoded frame for a source, or 0 if nothing arrived since the last call. The buffer
// stays alive until the next call for the same camera; the UI retains it while it is bound.
uint64_t pm_frame(uint64_t cam, uint64_t src, double *pts, uint32_t *w, uint32_t *h) {
    Cam *c = cam_at(cam);
    if (!c || src >= SRC_COUNT) return 0;
    if (src == SRC_PLAY && c.output) {
        CMTime t = [c.output itemTimeForHostTime:CACurrentMediaTime()];
        CMTime shown = kCMTimeInvalid;
        if ([c.output hasNewPixelBufferForItemTime:t]) {
            CVPixelBufferRef pb = [c.output copyPixelBufferForItemTime:t itemTimeForDisplay:&shown];
            if (pb) {
                os_unfair_lock_lock(&c->lock);
                CVPixelBufferRef old = c->front[src];
                c->front[src] = pb; c->frontPts[src] = CMTimeGetSeconds(shown); c->fresh[src] = true;
                os_unfair_lock_unlock(&c->lock);
                if (old) CVPixelBufferRelease(old);
            }
        }
    }
    os_unfair_lock_lock(&c->lock);
    CVPixelBufferRef pb = c->fresh[src] ? CVPixelBufferRetain(c->front[src]) : NULL;
    *pts = c->frontPts[src];
    c->fresh[src] = false;
    os_unfair_lock_unlock(&c->lock);
    if (!pb) return 0;
    if (c->held) CVPixelBufferRelease(c->held);
    c->held = pb;
    *w = (uint32_t)CVPixelBufferGetWidth(pb);
    *h = (uint32_t)CVPixelBufferGetHeight(pb);
    return (uint64_t)(uintptr_t)pb;
}

// Makes the next seek deliver its picture even if it is the one that was shown last.
void pm_reshow(uint64_t cam) {
    Cam *c = cam_at(cam);
    if (c) dispatch_async(c.previewQ, ^{ c->shownIndex = -1; c->shownStill = 0; });
}

// BGR of one pixel of the held frame, for tests that read the clock drawn into mock footage.
uint32_t pm_probe(uint64_t cam, float fx, float fy) {
    Cam *c = cam_at(cam);
    if (!c || !c->held) return 0;
    CVPixelBufferLockBaseAddress(c->held, kCVPixelBufferLock_ReadOnly);
    size_t w = CVPixelBufferGetWidth(c->held), h = CVPixelBufferGetHeight(c->held);
    size_t x = MIN((size_t)(fx * w), w - 1), y = MIN((size_t)(fy * h), h - 1);
    const uint8_t *p = (const uint8_t *)CVPixelBufferGetBaseAddress(c->held) + y * CVPixelBufferGetBytesPerRow(c->held) + x * 4;
    uint32_t v = (uint32_t)p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16;
    CVPixelBufferUnlockBaseAddress(c->held, kCVPixelBufferLock_ReadOnly);
    return v;
}

// ---- preview clips ---------------------------------------------------------------------------

static Clip *load_clip(NSURL *file, uint64_t ident) {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:file options:@{ AVURLAssetPreferPreciseDurationAndTimingKey: @YES }];
    AVAssetTrack *track = [asset tracksWithMediaType:AVMediaTypeVideo].firstObject;
#pragma clang diagnostic pop
    if (!track) return nil;
    AVAssetReader *reader = [AVAssetReader assetReaderWithAsset:asset error:NULL];
    AVAssetReaderTrackOutput *out = [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track outputSettings:nil];
    if (!reader || ![reader canAddOutput:out]) return nil;
    [reader addOutput:out];
    if (![reader startReading]) return nil;
    Clip *clip = [Clip new];
    clip.ident = ident;
    clip->samples = CFArrayCreateMutable(NULL, 0, &kCFTypeArrayCallBacks);
    long cap = 0;
    CMSampleBufferRef sb;
    while ((sb = [out copyNextSampleBuffer])) {
        if (CMSampleBufferGetNumSamples(sb) == 1 && CMSampleBufferMakeDataReady(sb) == noErr) {
            if (clip->count == cap) {
                cap = cap ? cap * 2 : 1024;
                clip->pts = reallocf(clip->pts, cap * sizeof(double));
                clip->sync = reallocf(clip->sync, cap * sizeof(bool));
            }
            CFArrayRef att = CMSampleBufferGetSampleAttachmentsArray(sb, false);
            bool notSync = att && CFArrayGetCount(att) && CFDictionaryContainsKey(CFArrayGetValueAtIndex(att, 0), kCMSampleAttachmentKey_NotSync)
                && CFBooleanGetValue(CFDictionaryGetValue(CFArrayGetValueAtIndex(att, 0), kCMSampleAttachmentKey_NotSync));
            clip->pts[clip->count] = CMTimeGetSeconds(CMSampleBufferGetPresentationTimeStamp(sb));
            clip->sync[clip->count] = !notSync;
            clip->count++;
            CFArrayAppendValue(clip->samples, sb);
        }
        CFRelease(sb);
    }
    return clip->count && reader.status == AVAssetReaderStatusCompleted ? clip : nil;
}

static void decode_wanted(Cam *c) {
    os_unfair_lock_lock(&c->lock);
    uint64_t ident = c->wantClip; double t = c->wantTime;
    c->seekQueued = false;
    os_unfair_lock_unlock(&c->lock);
    Clip *clip = c.clips[@(ident)];
    if (!clip) return;
    [c.clipOrder removeObject:@(ident)];
    [c.clipOrder addObject:@(ident)];

    long lo = 0, hi = clip->count;
    while (hi - lo > 1) { long m = (lo + hi) / 2; if (clip->pts[m] <= t) lo = m; else hi = m; }
    c->wantStill = 0; c->shownStill = 0;
    if (c->shownClip == ident && c->shownIndex == lo) return;
    c->shownClip = ident; c->shownIndex = lo;

    NSNumber *key = @(ident << 20 | (uint64_t)lo);
    id cached = c.frames[key];
    if (cached) { publish(c, SRC_PREVIEW, (__bridge CVPixelBufferRef)cached, clip->pts[lo]); return; }

    long from = lo;
    while (from > 0 && !clip->sync[from]) from--;
    if (c->previewVT && c->atClip == ident && c->atIndex >= from && c->atIndex < lo) from = c->atIndex + 1;

    CMSampleBufferRef first = (CMSampleBufferRef)CFArrayGetValueAtIndex(clip->samples, from);
    CMFormatDescriptionRef fmt = CMSampleBufferGetFormatDescription(first);
    if (!c->previewVT || !VTDecompressionSessionCanAcceptFormatDescription(c->previewVT, fmt)) {
        drop_decoder(&c->previewVT);
        c->previewVT = make_decoder(fmt);
        from = lo;
        while (from > 0 && !clip->sync[from]) from--;
    }
    if (!c->previewVT) return;
    for (long i = from; i <= lo; i++) {
        CMSampleBufferRef sb = (CMSampleBufferRef)CFArrayGetValueAtIndex(clip->samples, i);
        NSNumber *k = @(ident << 20 | (uint64_t)i);
        double pts = clip->pts[i];
        // Without the async flag VideoToolbox calls the handler before returning.
        OSStatus err = VTDecompressionSessionDecodeFrameWithOutputHandler(c->previewVT, sb, 0, NULL,
            ^(OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime p, CMTime d) {
                if (st != noErr || !img) return;
                if (!c.frames[k]) [c.frameOrder addObject:k];
                c.frames[k] = (__bridge id)img;
                if (i == lo) publish(c, SRC_PREVIEW, img, pts);
            });
        if (err != noErr) { drop_decoder(&c->previewVT); c->shownIndex = -1; return; }
    }
    c->atClip = ident; c->atIndex = lo;
    while (c.frameOrder.count > CACHED_FRAMES) {
        [c.frames removeObjectForKey:c.frameOrder.firstObject];
        [c.frameOrder removeObjectAtIndex:0];
    }
}

void pm_clip_seek(uint64_t cam, uint64_t ident, double t) {
    Cam *c = cam_at(cam);
    if (!c) return;
    os_unfair_lock_lock(&c->lock);
    c->wantClip = ident; c->wantTime = t;
    bool queue = !c->seekQueued;
    c->seekQueued = true;
    os_unfair_lock_unlock(&c->lock);
    if (queue) dispatch_async(c.previewQ, ^{ @autoreleasepool { decode_wanted(c); } });
}

static NSURL *cache_dir(void) {
    NSURL *d = [[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask].firstObject
        URLByAppendingPathComponent:@"com.tomaszcichy.porthole/previews" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:d withIntermediateDirectories:YES attributes:nil error:NULL];
    return d;
}

static void prune_cache(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *keys = @[ NSURLContentModificationDateKey, NSURLFileSizeKey ];
    NSArray<NSURL *> *files = [fm contentsOfDirectoryAtURL:cache_dir() includingPropertiesForKeys:keys options:0 error:NULL];
    files = [files sortedArrayUsingComparator:^(NSURL *a, NSURL *b) {
        return [[b resourceValuesForKeys:keys error:NULL][NSURLContentModificationDateKey] ?: NSDate.distantPast
            compare:[a resourceValuesForKeys:keys error:NULL][NSURLContentModificationDateKey] ?: NSDate.distantPast];
    }];
    long long total = 0;
    for (NSURL *f in files) {
        total += [[f resourceValuesForKeys:keys error:NULL][NSURLFileSizeKey] longLongValue];
        if (total > PREVIEW_CACHE_BYTES) [fm removeItemAtURL:f error:NULL];
    }
}

// ---- http and login --------------------------------------------------------------------------

static NSURL *url_for(NSString *path) { return [NSURL URLWithString:[g_base stringByAppendingString:path]]; }

static NSMutableDictionary *keychain_query(NSString *user) {
    return [@{ (id)kSecClass: (id)kSecClassGenericPassword, (id)kSecAttrService: @"com.tomaszcichy.porthole",
               (id)kSecAttrAccount: [NSString stringWithFormat:@"%@ %@", user, g_base] } mutableCopy];
}

static NSString *saved_password(NSString *user) {
    NSMutableDictionary *q = keychain_query(user);
    q[(id)kSecReturnData] = @YES;
    CFTypeRef out = NULL;
    if (SecItemCopyMatching((__bridge CFDictionaryRef)q, &out) != errSecSuccess) return nil;
    return [[NSString alloc] initWithData:CFBridgingRelease(out) encoding:NSUTF8StringEncoding];
}

static void save_password(NSString *user, NSString *pw) {
    NSMutableDictionary *q = keychain_query(user);
    SecItemDelete((__bridge CFDictionaryRef)q);
    q[(id)kSecValueData] = [pw dataUsingEncoding:NSUTF8StringEncoding];
    SecItemAdd((__bridge CFDictionaryRef)q, NULL);
}

static void login(NSString *user, NSString *pw, void (^done)(int status)) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url_for(@"/api/login")];
    r.HTTPMethod = @"POST";
    [r setValue:@"application/json" forHTTPHeaderField:@"Content-Type"];
    r.HTTPBody = [NSJSONSerialization dataWithJSONObject:@{ @"user": user, @"password": pw } options:0 error:NULL];
    [[g_http dataTaskWithRequest:r completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        done(e ? 0 : (int)((NSHTTPURLResponse *)resp).statusCode);
    }] resume];
}

// Frigate sessions expire after a day. Requests that fail together share one new login.
static NSMutableArray *g_relogin_waiters;
static void relogin(void (^done)(bool ok)) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (g_relogin_waiters) { [g_relogin_waiters addObject:done]; return; }
        NSString *user = [NSUserDefaults.standardUserDefaults stringForKey:@"user"];
        NSString *pw = user.length ? saved_password(user) : nil;
        if (!pw) { done(false); return; }
        g_relogin_waiters = [NSMutableArray arrayWithObject:done];
        login(user, pw, ^(int status) {
            dispatch_async(dispatch_get_main_queue(), ^{
                NSArray *w = g_relogin_waiters; g_relogin_waiters = nil;
                for (void (^f)(bool) in w) f(status == 200);
            });
        });
    });
}

static void get(uint64_t ident, NSString *path, bool retried) {
    NSURL *u = url_for(path);
    if (!u) { push_event(EV_HTTP, ident, 0, nil); return; }
    [[g_http dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        int status = e ? 0 : (int)((NSHTTPURLResponse *)resp).statusCode;
        if (status == 401 && !retried) {
            relogin(^(bool ok) { if (ok) get(ident, path, true); else push_event(EV_HTTP, ident, 401, nil); });
            return;
        }
        push_event(EV_HTTP, ident, status, d);
    }] resume];
}

void pm_get(uint64_t ident, const uint8_t *path, size_t n) { get(ident, str(path, n), false); }

// ---- stills: the current hour, which has no preview clip yet ---------------------------------

static CVPixelBufferRef pixels_of(CGImageRef img) CF_RETURNS_RETAINED {
    size_t w = CGImageGetWidth(img), h = CGImageGetHeight(img);
    CVPixelBufferRef pb = NULL;
    CVPixelBufferCreate(NULL, w, h, kCVPixelFormatType_32BGRA, (__bridge CFDictionaryRef)bgra_attrs(), &pb);
    if (pb) {
        CVPixelBufferLockBaseAddress(pb, 0);
        CGColorSpaceRef cs = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
        CGContextRef ctx = CGBitmapContextCreate(CVPixelBufferGetBaseAddress(pb), w, h, 8, CVPixelBufferGetBytesPerRow(pb), cs,
            (CGBitmapInfo)kCGImageAlphaNoneSkipFirst | kCGBitmapByteOrder32Little);
        CGContextDrawImage(ctx, CGRectMake(0, 0, w, h), img);
        CGContextRelease(ctx);
        CGColorSpaceRelease(cs);
        CVPixelBufferUnlockBaseAddress(pb, 0);
    }
    return pb;
}

static CVPixelBufferRef decode_still(NSData *d) CF_RETURNS_RETAINED {
    CGImageSourceRef src = CGImageSourceCreateWithData((__bridge CFDataRef)d, NULL);
    CGImageRef img = src ? CGImageSourceCreateImageAtIndex(src, 0, NULL) : NULL;
    if (src) CFRelease(src);
    if (!img) return NULL;
    CVPixelBufferRef pb = pixels_of(img);
    CGImageRelease(img);
    return pb;
}

// Shows the still nearest to the wanted one among those already here.
static void show_still(Cam *c) {
    uint64_t want = c->wantStill, best = 0;
    if (!want) return;
    if (c.stills[@(want)]) best = want;
    else for (NSNumber *k in c.stills) {
        uint64_t v = k.unsignedLongLongValue;
        if (!best || llabs((long long)(v - want)) < llabs((long long)(best - want))) best = v;
    }
    if (!best || best == c->shownStill) return;
    CVPixelBufferRef pb = decode_still(c.stills[@(best)]);
    if (!pb) return;
    c->shownStill = best; c->shownIndex = -1;
    publish(c, SRC_PREVIEW, pb, best / 10.0);
    CVPixelBufferRelease(pb);
}

static void fetch_still(Cam *c, uint64_t ident, NSURL *u, float priority) {
    NSNumber *k = @(ident);
    if (c.stills[k] || [c.stillFetches containsObject:k]) return;
    [c.stillFetches addObject:k];
    NSURLSessionDataTask *t = [g_http dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
        dispatch_async(c.previewQ, ^{
            [c.stillFetches removeObject:k];
            if (e || ((NSHTTPURLResponse *)resp).statusCode != 200 || !d.length) return;
            c.stills[k] = d;
            show_still(c);
        });
    }];
    t.priority = priority;
    [t resume];
}

// Idents are tenths of a second since 1970, so the nearest still is the nearest number.
void pm_still_seek(uint64_t cam, uint64_t ident, const uint8_t *path, size_t n) {
    Cam *c = cam_at(cam);
    if (!c) return;
    NSURL *u = url_for(str(path, n));
    dispatch_async(c.previewQ, ^{
        if (c->wantStill == ident && c->shownStill == ident) return;
        c->wantStill = ident;
        show_still(c);
        if (c.stillFetches.count < STILL_FETCHES) fetch_still(c, ident, u, 1);
    });
}

void pm_still_load(uint64_t cam, uint64_t ident, const uint8_t *path, size_t n) {
    Cam *c = cam_at(cam);
    if (!c) return;
    NSURL *u = url_for(str(path, n));
    dispatch_async(c.previewQ, ^{ fetch_still(c, ident, u, 0.1f); });
}

// Drops stills from before `ident`; a preview clip covers them by now.
void pm_still_trim(uint64_t cam, uint64_t ident) {
    Cam *c = cam_at(cam);
    if (!c) return;
    dispatch_async(c.previewQ, ^{
        for (NSNumber *k in c.stills.allKeys) if (k.unsignedLongLongValue < ident) [c.stills removeObjectForKey:k];
    });
}

// ---- clip downloads --------------------------------------------------------------------------

static void clip_done(uint64_t cam, uint64_t ident, Clip *clip) {
    Cam *c = cam_at(cam);
    dispatch_async(c.previewQ, ^{
        if (clip) {
            c.clips[@(ident)] = clip;
            [c.clipOrder addObject:@(ident)];
            while (c.clipOrder.count > CLIPS_IN_MEMORY) {
                uint64_t gone = c.clipOrder.firstObject.unsignedLongLongValue;
                [c.clips removeObjectForKey:@(gone)];
                [c.clipOrder removeObjectAtIndex:0];
                push_event(EV_CLIP, gone, -1, nil);
            }
        }
        push_event(EV_CLIP, ident, clip ? 1 : 0, nil);
    });
}

// Finished clips never change, so the file name is a hash of the address.
static NSURL *cache_file(NSURL *u) {
    NSData *key = [u.absoluteString dataUsingEncoding:NSUTF8StringEncoding];
    unsigned char hash[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(key.bytes, (CC_LONG)key.length, hash);
    NSMutableString *name = [NSMutableString string];
    for (int i = 0; i < 16; i++) [name appendFormat:@"%02x", hash[i]];
    return [cache_dir() URLByAppendingPathComponent:[name stringByAppendingString:@".mp4"]];
}

// Downloads a preview clip if it is not on disk, then indexes it.
void pm_clip_load(uint64_t cam, uint64_t ident, const uint8_t *path, size_t n, float priority) {
    if (!cam_at(cam)) return;
    NSURL *u = url_for(str(path, n));
    NSURL *file = cache_file(u);
    dispatch_queue_t bg = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    dispatch_async(bg, ^{
        Clip *hit = [file checkResourceIsReachableAndReturnError:NULL] ? load_clip(file, ident) : nil;
        if (hit) { clip_done(cam, ident, hit); return; }
        NSURLSessionDownloadTask *t = [g_http downloadTaskWithURL:u completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *e) {
            Clip *clip = nil;
            if (!e && ((NSHTTPURLResponse *)resp).statusCode == 200) {
                [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];
                if ([[NSFileManager defaultManager] moveItemAtURL:tmp toURL:file error:NULL]) clip = load_clip(file, ident);
                if (!clip) [[NSFileManager defaultManager] removeItemAtURL:file error:NULL];
            }
            clip_done(cam, ident, clip);
        }];
        t.priority = priority;
        [t resume];
    });
}

void pm_login_panel(void) {
    NSUserDefaults *d = NSUserDefaults.standardUserDefaults;
    NSAlert *a = [NSAlert new];
    a.messageText = @"Connect to Frigate";
    a.informativeText = @"Leave the user and password empty if your server has no login.";
    [a addButtonWithTitle:@"Connect"];
    [a addButtonWithTitle:@"Cancel"];
    NSTextField *url = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 64, 300, 24)];
    NSTextField *user = [[NSTextField alloc] initWithFrame:NSMakeRect(0, 32, 300, 24)];
    NSSecureTextField *pw = [[NSSecureTextField alloc] initWithFrame:NSMakeRect(0, 0, 300, 24)];
    url.placeholderString = @"https://frigate.example.com"; user.placeholderString = @"User"; pw.placeholderString = @"Password";
    url.accessibilityLabel = @"Server address"; user.accessibilityLabel = @"User"; pw.accessibilityLabel = @"Password";
    url.stringValue = [d stringForKey:@"url"] ?: @""; user.stringValue = [d stringForKey:@"user"] ?: @"";
    url.nextKeyView = user; user.nextKeyView = pw; pw.nextKeyView = url;
    NSView *box = [[NSView alloc] initWithFrame:NSMakeRect(0, 0, 300, 88)];
    [box addSubview:url]; [box addSubview:user]; [box addSubview:pw];
    a.accessoryView = box;
    a.window.initialFirstResponder = url.stringValue.length ? pw : url;
    if ([a runModal] != NSAlertFirstButtonReturn) { push_event(EV_LOGIN, 0, -1, nil); return; }
    NSString *base = [url.stringValue stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceCharacterSet];
    while ([base hasSuffix:@"/"]) base = [base substringToIndex:base.length - 1];
    if (base.length && ![base containsString:@"://"]) base = [@"https://" stringByAppendingString:base];
    NSString *name = user.stringValue, *secret = pw.stringValue;
    g_base = base;
    void (^keep)(void) = ^{ [d setObject:base forKey:@"url"]; [d setObject:name forKey:@"user"]; };
    if (!name.length) { keep(); push_event(EV_LOGIN, 0, 200, nil); return; }
    login(name, secret, ^(int status) {
        if (status == 200) { keep(); save_password(name, secret); }
        push_event(EV_LOGIN, 0, status, nil);
    });
}

// ---- small pictures for the activity list ----------------------------------------------------

static NSMutableDictionary<NSNumber *, id> *g_thumbs;
static NSMutableArray<NSNumber *> *g_thumb_order;

static void thumb_done(uint64_t ident, CVPixelBufferRef pb) {
    id held = (__bridge id)pb;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (held) {
            if (!g_thumbs[@(ident)]) [g_thumb_order addObject:@(ident)];
            g_thumbs[@(ident)] = held;
            while (g_thumb_order.count > THUMBS_KEPT) {
                [g_thumbs removeObjectForKey:g_thumb_order.firstObject];
                [g_thumb_order removeObjectAtIndex:0];
            }
        }
        push_event(EV_THUMB, ident, held ? 1 : 0, nil);
    });
}

static CVPixelBufferRef frame_of_file(NSURL *file, double t) CF_RETURNS_RETAINED {
    AVAssetImageGenerator *g = [AVAssetImageGenerator assetImageGeneratorWithAsset:[AVURLAsset URLAssetWithURL:file options:nil]];
    g.requestedTimeToleranceBefore = g.requestedTimeToleranceAfter = CMTimeMakeWithSeconds(1, 600);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    CGImageRef img = [g copyCGImageAtTime:CMTimeMakeWithSeconds(t, 600) actualTime:NULL error:NULL];
#pragma clang diagnostic pop
    CVPixelBufferRef pb = img ? pixels_of(img) : NULL;
    if (img) CGImageRelease(img);
    return pb;
}

// Makes the picture `t` seconds into the preview clip at `path`; a negative `t` means that the
// path is a picture already.
void pm_thumb_load(uint64_t ident, const uint8_t *path, size_t n, double t) {
    NSURL *u = url_for(str(path, n));
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        if (t < 0) {
            [[g_http dataTaskWithURL:u completionHandler:^(NSData *d, NSURLResponse *resp, NSError *e) {
                CVPixelBufferRef pb = !e && ((NSHTTPURLResponse *)resp).statusCode == 200 ? decode_still(d) : NULL;
                thumb_done(ident, pb);
                if (pb) CVPixelBufferRelease(pb);
            }] resume];
            return;
        }
        NSURL *file = cache_file(u);
        void (^cut)(void) = ^{
            CVPixelBufferRef pb = frame_of_file(file, t);
            thumb_done(ident, pb);
            if (pb) CVPixelBufferRelease(pb);
        };
        if ([file checkResourceIsReachableAndReturnError:NULL]) { cut(); return; }
        [[g_http downloadTaskWithURL:u completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *e) {
            if (!e && ((NSHTTPURLResponse *)resp).statusCode == 200) [[NSFileManager defaultManager] moveItemAtURL:tmp toURL:file error:NULL];
            cut();
        }] resume];
    });
}

// The finished picture, or 0. It stays alive while it is among the newest; the UI retains it.
uint64_t pm_thumb(uint64_t ident) { return (uint64_t)(uintptr_t)(__bridge CVPixelBufferRef)g_thumbs[@(ident)]; }

// ---- saving ----------------------------------------------------------------------------------

static NSURL *g_saved;

// `name`, or `name 2` and so on when that exists: saving never replaces a file.
static NSURL *free_name(NSString *name) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSURL *dir = [fm URLsForDirectory:NSDownloadsDirectory inDomains:NSUserDomainMask].firstObject;
    NSString *safe = [[name stringByReplacingOccurrencesOfString:@"/" withString:@"-"] stringByReplacingOccurrencesOfString:@":" withString:@"."];
    NSURL *f = [dir URLByAppendingPathComponent:safe];
    for (int i = 2; [fm fileExistsAtPath:f.path]; i++)
        f = [dir URLByAppendingPathComponent:[NSString stringWithFormat:@"%@ %d.%@", safe.stringByDeletingPathExtension, i, safe.pathExtension]];
    return f;
}

static void saved(NSURL *file, bool ok) {
    dispatch_async(dispatch_get_main_queue(), ^{
        if (ok) g_saved = file;
        push_event(EV_SAVED, 0, ok ? 1 : 0, nil);
    });
}

// Saves the picture that camera `cam` is showing.
void pm_save_frame(uint64_t cam, const uint8_t *name, size_t n) {
    Cam *c = cam_at(cam);
    if (!c || !c->held) { saved(nil, false); return; }
    id held = (__bridge id)c->held;
    NSString *nm = str(name, n);
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        CGImageRef img = NULL;
        VTCreateCGImageFromCVPixelBuffer((__bridge CVPixelBufferRef)held, NULL, &img);
        NSURL *file = free_name(nm);
        bool ok = false;
        CGImageDestinationRef d = img ? CGImageDestinationCreateWithURL((__bridge CFURLRef)file, CFSTR("public.jpeg"), 1, NULL) : NULL;
        if (d) {
            CGImageDestinationAddImage(d, img, (__bridge CFDictionaryRef)@{ (id)kCGImageDestinationLossyCompressionQuality: @0.92 });
            ok = CGImageDestinationFinalize(d);
            CFRelease(d);
        }
        if (img) CGImageRelease(img);
        saved(file, ok);
    });
}

void pm_save_clip(const uint8_t *path, size_t n, const uint8_t *name, size_t nn) {
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:url_for(str(path, n))];
    // The server cuts the clip before it sends the first byte.
    r.timeoutInterval = 300;
    NSString *nm = str(name, nn);
    [[g_http downloadTaskWithRequest:r completionHandler:^(NSURL *tmp, NSURLResponse *resp, NSError *e) {
        NSURL *file = free_name(nm);
        bool ok = !e && ((NSHTTPURLResponse *)resp).statusCode == 200
            && [[NSFileManager defaultManager] attributesOfItemAtPath:tmp.path error:NULL].fileSize > 0
            && [[NSFileManager defaultManager] moveItemAtURL:tmp toURL:file error:NULL];
        saved(file, ok);
    }] resume];
}

void pm_reveal(void) { if (g_saved) [NSWorkspace.sharedWorkspace activateFileViewerSelectingURLs:@[ g_saved ]]; }

// ---- settings --------------------------------------------------------------------------------

static NSString *view_key(void) { return [@"view " stringByAppendingString:g_base ?: @""]; }

// 0 the server address, 1 the name of the time zone, 2 the saved view of this server.
uint64_t pm_text(uint32_t what, uint8_t *out, size_t cap) {
    NSString *s = what == 0 ? g_base : what == 1 ? NSTimeZone.localTimeZone.name : [NSUserDefaults.standardUserDefaults stringForKey:view_key()];
    NSData *d = [s ?: @"" dataUsingEncoding:NSUTF8StringEncoding];
    if (d.length > cap) return 0;
    memcpy(out, d.bytes, d.length);
    return d.length;
}

void pm_keep_view(const uint8_t *p, size_t n) { [NSUserDefaults.standardUserDefaults setObject:str(p, n) forKey:view_key()]; }

// ---- playback --------------------------------------------------------------------------------

void pm_play_close(uint64_t cam) {
    Cam *c = cam_at(cam);
    if (!c) return;
    c.playGen++;
    [c.player pause];
    [c.player replaceCurrentItemWithPlayerItem:nil];
    c.output = nil;
    clear_source(c, SRC_PLAY);
}

void pm_play_open(uint64_t cam, const uint8_t *path, size_t n, double at, float rate) {
    Cam *c = cam_at(cam);
    if (!c) return;
    pm_play_close(cam);
    NSURL *u = url_for(str(path, n));
    NSArray *cookies = [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:u] ?: @[];
    AVURLAsset *asset = [AVURLAsset URLAssetWithURL:u options:@{ AVURLAssetHTTPCookiesKey: cookies }];
    if (!c.player) { c.player = [AVPlayer new]; c.player.muted = YES; }
    [c.player replaceCurrentItemWithPlayerItem:[AVPlayerItem playerItemWithAsset:asset]];
    c.pendingSeek = at; c.rate = rate; c.seeking = NO;
}

void pm_play_seek(uint64_t cam, double at) { Cam *c = cam_at(cam); if (c) { c.pendingSeek = at; c.seeking = NO; } }

void pm_play_sound(uint64_t cam, uint32_t on) { Cam *c = cam_at(cam); if (c && c.player.muted == (on != 0)) c.player.muted = !on; }

void pm_play_rate(uint64_t cam, float rate) {
    Cam *c = cam_at(cam);
    if (!c) return;
    c.rate = rate;
    if (c.pendingSeek < 0 && !c.seeking) c.player.rate = rate;
}

// 0 nothing open, 1 loading, 2 ready, 3 failed, 4 reached the end.
uint32_t pm_play_state(uint64_t cam, double *at) {
    Cam *c = cam_at(cam);
    AVPlayerItem *it = c.player.currentItem;
    *at = 0;
    if (!it) return 0;
    if (it.status == AVPlayerItemStatusFailed) return 3;
    if (it.status != AVPlayerItemStatusReadyToPlay) return 1;
    if (!c.output) {
        c.output = [[AVPlayerItemVideoOutput alloc] initWithPixelBufferAttributes:bgra_attrs()];
        [it addOutput:c.output];
    }
    if (c.pendingSeek >= 0) {
        uint64_t gen = ++c.playGen;
        double to = c.pendingSeek;
        c.pendingSeek = -1; c.seeking = YES;
        [c.player pause];
        [c.player seekToTime:CMTimeMakeWithSeconds(to, 90000) toleranceBefore:kCMTimeZero toleranceAfter:kCMTimeZero
            completionHandler:^(BOOL ok) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    if (c.playGen != gen) return;
                    c.seeking = NO;
                    c.player.rate = c.rate;
                    wake();
                });
            }];
    }
    if (c.seeking) return 1;
    *at = CMTimeGetSeconds(c.player.currentTime);
    double dur = CMTimeGetSeconds(it.duration);
    return isfinite(dur) && dur > 0 && *at >= dur - 0.05 ? 4 : 2;
}

// ---- live ------------------------------------------------------------------------------------

static void receive(Cam *c, uint64_t cam, NSURLSessionWebSocketTask *ws) {
    [ws receiveMessageWithCompletionHandler:^(NSURLSessionWebSocketMessage *m, NSError *e) {
        if (c.ws != ws) return;
        if (e) {
            NSInteger code = [ws.response isKindOfClass:NSHTTPURLResponse.class] ? ((NSHTTPURLResponse *)ws.response).statusCode : 0;
            c.ws = nil;
            push_event(EV_LIVE_CLOSED, cam, code, nil);
            return;
        }
        if (m.type == NSURLSessionWebSocketMessageTypeData) push_event(EV_LIVE_DATA, cam, 0, m.data);
        else push_event(EV_LIVE_TEXT, cam, 0, [m.string dataUsingEncoding:NSUTF8StringEncoding]);
        receive(c, cam, ws);
    }];
}

void pm_live_close(uint64_t cam) {
    Cam *c = cam_at(cam);
    NSURLSessionWebSocketTask *ws = c.ws;
    c.ws = nil;
    [ws cancel];
}

void pm_live_open(uint64_t cam, const uint8_t *path, size_t n, const uint8_t *hello, size_t hn) {
    Cam *c = cam_at(cam);
    if (!c) return;
    pm_live_close(cam);
    clear_source(c, SRC_LIVE);
    NSURLComponents *u = [NSURLComponents componentsWithURL:url_for(str(path, n)) resolvingAgainstBaseURL:NO];
    u.scheme = [u.scheme isEqual:@"http"] ? @"ws" : @"wss";
    // Cookies are matched against the http address; a ws request would otherwise go out without them.
    NSMutableURLRequest *r = [NSMutableURLRequest requestWithURL:u.URL];
    NSArray *cookies = [NSHTTPCookieStorage.sharedHTTPCookieStorage cookiesForURL:url_for(@"/")] ?: @[];
    r.allHTTPHeaderFields = [NSHTTPCookie requestHeaderFieldsWithCookies:cookies];
    NSURLSessionWebSocketTask *ws = [g_http webSocketTaskWithRequest:r];
    ws.maximumMessageSize = 32 << 20;
    c.ws = ws;
    [ws resume];
    [ws sendMessage:[[NSURLSessionWebSocketMessage alloc] initWithString:str(hello, hn)] completionHandler:^(NSError *e) {}];
    receive(c, cam, ws);
}

// codec: 1 H.264 (avcC), 2 H.265 (hvcC).
void pm_live_config(uint64_t cam, uint32_t codec, uint32_t w, uint32_t h, const uint8_t *cfg, size_t n) {
    Cam *c = cam_at(cam);
    if (!c) return;
    NSData *box = [NSData dataWithBytes:cfg length:n];
    dispatch_async(c.liveQ, ^{
        drop_decoder(&c->liveVT);
        if (c->liveFmt) { CFRelease(c->liveFmt); c->liveFmt = NULL; }
        NSDictionary *ext = @{ (id)kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms: @{ codec == 2 ? @"hvcC" : @"avcC": box } };
        CMVideoFormatDescriptionCreate(NULL, codec == 2 ? kCMVideoCodecType_HEVC : kCMVideoCodecType_H264, (int)w, (int)h,
            (__bridge CFDictionaryRef)ext, &c->liveFmt);
        if (c->liveFmt) c->liveVT = make_decoder(c->liveFmt);
        c->liveNeedsKey = true;
    });
}

void pm_live_sample(uint64_t cam, const uint8_t *p, size_t n, uint32_t key) {
    Cam *c = cam_at(cam);
    if (!c || !n) return;
    NSData *d = [NSData dataWithBytes:p length:n];
    dispatch_async(c.liveQ, ^{
        if (!c->liveVT || (c->liveNeedsKey && !key)) return;
        CMBlockBufferRef bb = NULL;
        CMSampleBufferRef sb = NULL;
        size_t size = d.length;
        if (CMBlockBufferCreateWithMemoryBlock(NULL, NULL, size, NULL, NULL, 0, size, kCMBlockBufferAssureMemoryNowFlag, &bb) == noErr
            && CMBlockBufferReplaceDataBytes(d.bytes, bb, 0, size) == noErr
            && CMSampleBufferCreateReady(NULL, bb, c->liveFmt, 1, 0, NULL, 1, &size, &sb) == noErr) {
            OSStatus err = VTDecompressionSessionDecodeFrameWithOutputHandler(c->liveVT, sb, 0, NULL,
                ^(OSStatus st, VTDecodeInfoFlags f, CVImageBufferRef img, CMTime pt, CMTime du) {
                    if (st == noErr && img) publish(c, SRC_LIVE, img, 0);
                });
            c->liveNeedsKey = err != noErr;
            if (err == kVTInvalidSessionErr) { drop_decoder(&c->liveVT); c->liveVT = make_decoder(c->liveFmt); }
        }
        if (sb) CFRelease(sb);
        if (bb) CFRelease(bb);
    });
}

// ---- lifecycle -------------------------------------------------------------------------------

// `base` overrides the saved server. Returns 1 when there is a server to talk to.
uint32_t pm_start(uint64_t host, const uint8_t *base, size_t n) {
    g_events = [NSMutableArray array];
    g_thumbs = [NSMutableDictionary dictionary]; g_thumb_order = [NSMutableArray array];
    NSURLSessionConfiguration *cfg = NSURLSessionConfiguration.defaultSessionConfiguration;
    cfg.HTTPCookieStorage = NSHTTPCookieStorage.sharedHTTPCookieStorage;
    cfg.HTTPMaximumConnectionsPerHost = 8;
    cfg.timeoutIntervalForRequest = 20;
    cfg.URLCache = nil;
    g_http = [NSURLSession sessionWithConfiguration:cfg];
    for (int i = 0; i < MAX_CAMS; i++) {
        Cam *c = [Cam new];
        c->lock = OS_UNFAIR_LOCK_INIT;
        c->shownIndex = -1; c->atIndex = -1;
        dispatch_queue_attr_t hi = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0);
        c.previewQ = dispatch_queue_create("porthole.preview", hi);
        c.liveQ = dispatch_queue_create("porthole.live", hi);
        c.clips = [NSMutableDictionary dictionary]; c.clipOrder = [NSMutableArray array];
        c.frames = [NSMutableDictionary dictionary]; c.frameOrder = [NSMutableArray array];
        c.stills = [NSMutableDictionary dictionary]; c.stillFetches = [NSMutableSet set];
        c.pendingSeek = -1;
        g_cams[i] = c;
    }
    atomic_store(&g_host, host);
    [NSEvent addLocalMonitorForEventsMatchingMask:NSEventMaskMagnify handler:^NSEvent *(NSEvent *e) {
        push_event(EV_PINCH, 0, (int64_t)(e.magnification * 1e6), nil);
        return nil;
    }];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{ prune_cache(); });
    g_base = n ? str(base, n) : [NSUserDefaults.standardUserDefaults stringForKey:@"url"];
    return g_base.length ? 1 : 0;
}

void pm_stop(void) {
    atomic_store(&g_host, 0);
    for (uint64_t i = 0; i < MAX_CAMS; i++) { pm_live_close(i); pm_play_close(i); }
    [g_http invalidateAndCancel];
}

double pm_now(void) { return [NSDate date].timeIntervalSince1970; }

int64_t pm_utc_offset(double epoch) {
    time_t t = (time_t)epoch;
    struct tm tm;
    localtime_r(&t, &tm);
    return tm.tm_gmtoff;
}
