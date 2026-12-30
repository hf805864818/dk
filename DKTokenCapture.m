// DKTokenCapture.m — 登录后自动捕获 Access Token / Refresh Token
// 采集面：
//   1. NSURLSession 响应头 + JSON 响应体（swizzle dataTaskWithRequest:completionHandler:）
//   2. WKWebView 登录页 cookie + localStorage（didFinishNavigation 后扫描）
//   3. NSUserDefaults 写入扫描（定时 + CFPreferences 通知）
//   4. Keychain（复用 Tweak.x 已有 hooked_SecItemAdd/CopyMatching，见文末接入说明）
// 命中后：持久化到 NSUserDefaults "dk_captured_tokens" + 自动写 UIPasteboard + 本地通知

#import "DKTokenCapture.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <WebKit/WebKit.h>
#import <objc/runtime.h>
#import <UserNotifications/UserNotifications.h>
#import <Security/Security.h>

// TokenCapture 就绪标记：setup 在主线程完成前，Keychain / CFPreferences
// 等早期回调一律直接返回，避免在 App 启动阶段触碰 UIPasteboard/通知中心导致闪退。
static BOOL DKTokenCaptureReady = NO;
static BOOL DKMuseScanRunning = NO;
static BOOL DKKeychainScanRunning = NO;
BOOL DKMuseScanEnabled = YES;

static NSDictionary *DKDKConfig(void) {
    static NSDictionary *cfg = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSString *path = [[NSBundle mainBundle] pathForResource:@"dk" ofType:@"plist"];
        if (!path) {
            for (NSString *candidate in @[@"/Library/MobileSubstrate/DynamicLibraries/dk.plist",
                                          @"/var/jb/Library/MobileSubstrate/DynamicLibraries/dk.plist"]) {
                if ([[NSFileManager defaultManager] fileExistsAtPath:candidate]) { path = candidate; break; }
            }
        }
        if (path) {
            NSDictionary *plist = [NSDictionary dictionaryWithContentsOfFile:path];
            if ([plist isKindOfClass:[NSDictionary class]]) cfg = plist[@"DKConfig"];
        }
        if (![cfg isKindOfClass:[NSDictionary class]]) cfg = @{};
    });
    return cfg;
}

// 读取 dk.plist → DKConfig 里的布尔开关，缺省时用 fallback。
static BOOL DKConfigFlag(NSString *key, BOOL fallback) {
    id v = DKDKConfig()[key];
    if (!v) return fallback;
    return [v respondsToSelector:@selector(boolValue)] ? [v boolValue] : fallback;
}

static NSArray<NSString *> *DKTokenKeys(void) {
    static NSArray<NSString *> *keys = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSMutableArray<NSString *> *all = [NSMutableArray arrayWithArray:@[
            @"access_token", @"refresh_token", @"accessToken", @"refreshToken",
            @"Authorization", @"id_token", @"auth_token",
            // Muse/Hatch（com.facebook.hatch）
            @"hch_session_abra_token", @"hch_session_abra_user_id",
            @"abraToken", @"abra_token", @"abraAccessToken", @"abraRefreshToken",
            @"abraUserID", @"abraDeviceAppFbid", @"hch_session_meta_account_id",
            @"frl_access_token", @"meta_access_token", @"device_access_token",
            @"hatch_sess", @"hatch_native_auth_device", @"hatch_vml", @"hatch_gw",
            @"muse_api_key", @"museApiKey"
        ]];
        NSArray *cfg = DKDKConfig()[@"TokenKeys"];
        if (!cfg.count) cfg = [[NSUserDefaults standardUserDefaults] arrayForKey:@"TokenKeys"];
        for (id item in cfg) {
            if ([item isKindOfClass:[NSString class]] && ![(NSString *)item hasPrefix:@"dk_"] &&
                ![all containsObject:item]) {
                [all addObject:item];
            }
        }
        keys = [all copy];
    });
    return keys;
}

static BOOL DKIsTokenKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return NO;
    NSString *lower = [key lowercaseString];
    for (NSString *k in DKTokenKeys()) {
        if ([lower containsString:[k lowercaseString]]) return YES;
    }
    return NO;
}

static NSString *DKStringValue(id v) {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [(NSNumber *)v stringValue];
    if ([v isKindOfClass:[NSData class]])
        return [[NSString alloc] initWithData:(NSData *)v encoding:NSUTF8StringEncoding];
    return nil;
}

static NSString *DKExtractStringInJSONValue(NSString *s) {
    if (![s isKindOfClass:[NSString class]] || s.length == 0) return nil;
    @try {
        id decoded = [NSJSONSerialization JSONObjectWithData:[s dataUsingEncoding:NSUTF8StringEncoding]
                                                     options:0
                                                     error:nil];
        if ([decoded isKindOfClass:[NSDictionary class]]) {
            NSDictionary *dict = (NSDictionary *)decoded;
            if (dict.count > 0) {
                for (id v in dict.allValues) {
                    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > 0 &&
                        [(NSString *)v length] < 16384) {
                        return (NSString *)v;
                    }
                }
            }
        }
    } @catch (NSException *e) { (void)e; }
    return nil;
}

// ============================================================
// Muse/Hatch 专用键值
// ============================================================
static NSArray<NSString *> *DKMuseTokenKeys(void) {
    return @[@"jarvisAuthToken", @"HCHLobster.jarvisAuthToken", @"museAPIKey",
             @"hch_session_abra_token", @"abraToken", @"abra_token",
             @"abraAccessToken", @"abraRefreshToken", @"abraUserID",
             @"abraDeviceAppFbid", @"hch_session_abra_user_id",
             @"hch_session_meta_account_id", @"frl_access_token",
             @"meta_access_token", @"device_access_token",
             @"accessToken", @"access_token", @"refreshToken", @"refresh_token",
             @"id_token", @"auth_token", @"Authorization", @"bearerToken",
             @"hatch_sess", @"hatch_native_auth_device", @"hatch_vml", @"hatch_gw",
             @"muse_api_key", @"museApiKey"];
}

static BOOL DKIsMuseTokenKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return NO;
    NSString *lower = [key lowercaseString];
    if ([lower containsString:@"abra"]) return YES;
    if ([lower containsString:@"jarvis"]) return YES;
    if ([lower containsString:@"museapi"] || [lower containsString:@"muse-key"] ||
        [lower containsString:@"muse_key"]) return YES;
    if ([lower containsString:@"tokenstore"]) return YES;
    for (NSString *k in DKMuseTokenKeys()) {
        if ([lower containsString:[k lowercaseString]]) return YES;
    }
    return NO;
}

static BOOL DKLooksLikeMuseKey(NSString *key, NSString *value) {
    if (![value isKindOfClass:[NSString class]] || value.length == 0 || value.length > 16384) return NO;
    if ([value hasPrefix:@"muse-"]) return YES;
    if (key && DKIsMuseTokenKey(key)) return YES;
    if ([key isKindOfClass:[NSString class]] &&
        ([key containsString:@"muse"] || [key containsString:@"abra"] ||
         [key containsString:@"jarvis"])) return YES;
    return NO;
}

/// 从任意 JSON/plist 对象中递归挖 Muse/Hatch token。
/// 注意：Hatch 的 token 多为非 JWT（如 hch_session_abra_token），
/// 所以不能只依赖 DKLooksLikeJWT，必须同时按键名匹配。
static NSDictionary *DKMineMuseTokens(id obj, NSUInteger depth) {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    if (depth > 4 || obj == nil) return found;
    if ([obj isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dictObj = (NSDictionary *)obj;
        for (id rawKey in dictObj) {
            if (![rawKey isKindOfClass:[NSString class]]) continue;
            NSString *k = (NSString *)rawKey;
            id v = dictObj[rawKey];
            // 只收集 Muse/Hatch 相关键；通用 accessToken 只在 Muse/Hatch 进程内收集
            if (DKIsMuseTokenKey(k) || DKLooksLikeMuseKey(k, DKStringValue(v))) {
                NSString *s = DKStringValue(v);
                if (s.length && s.length < 8192) found[k] = s;
            }
            if ([v isKindOfClass:[NSDictionary class]] || [v isKindOfClass:[NSArray class]]) {
                NSDictionary *nested = DKMineMuseTokens(v, depth + 1);
                for (NSString *nk in nested) found[nk] = nested[nk];
            }
        }
    } else if ([obj isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)obj) {
            NSDictionary *nested = DKMineMuseTokens(item, depth + 1);
            for (NSString *nk in nested) found[nk] = nested[nk];
        }
    }
    return found;
}

void DKTokenCaptureScanMuse(void);
void DKTokenCaptureInspectKeychainResult(id result, NSDictionary *query, NSString *source);
void DKScanKeychainForMuse(void);

@interface DKTokenCapture ()
+ (void)scheduleCookieScan;
+ (void)scanAllCookies;
+ (void)scanWebViewCookies;
+ (void)scheduleMuseScan;
+ (void)collectWebViews:(UIView *)view into:(NSMutableArray *)out;
@end

@implementation DKTokenCapture

+ (instancetype)sharedInstance {
    static DKTokenCapture *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [[DKTokenCapture alloc] init]; });
    return instance;
}

- (void)setup {
    id cfgValue = DKDKConfig()[@"EnableTokenCapture"];
    BOOL enabled = cfgValue ? [cfgValue boolValue] : YES;
    if (!enabled) {
        NSLog(@"[DK][TokenCapture] disabled by config");
        return;
    }
    [self swizzleSession];
    [self swizzleWebView];
    [self scheduleDefaultsScan];
    [DKTokenCapture scheduleCookieScan];
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.facebook.hatch"] && DKMuseScanEnabled) {
        [DKTokenCapture scheduleMuseScan];
    }
    DKTokenCaptureReady = YES;
    NSLog(@"[DK][TokenCapture] enabled, listening on session/webview/defaults");
}

#pragma mark - 存储 / 输出

static NSMutableDictionary *DKLatestTokens = nil;

+ (NSDictionary<NSString *, NSString *> *)latestTokens {
    @synchronized ([DKTokenCapture class]) {
    if (!DKLatestTokens) {
        NSData *d = [[NSUserDefaults standardUserDefaults] objectForKey:@"dk_captured_tokens"];
        if (d) {
            NSDictionary *saved = [NSPropertyListSerialization
                propertyListWithData:d options:0 format:nil error:nil];
            if ([saved isKindOfClass:[NSDictionary class]])
                DKLatestTokens = [saved mutableCopy];
        }
        if (!DKLatestTokens) DKLatestTokens = [NSMutableDictionary dictionary];
    }
    return [DKLatestTokens copy];
    }
}

+ (void)copyLatestTokensToPasteboard {
    NSDictionary *tokens = [self latestTokens];
    if (!tokens.count) return;
    NSMutableString *out = [NSMutableString string];
    [tokens enumerateKeysAndObjectsUsingBlock:^(NSString *k, NSString *v, BOOL *stop) {
        [out appendFormat:@"%@=%@\n", k, v];
    }];
    [UIPasteboard generalPasteboard].string = out;
    NSLog(@"[DK][TokenCapture] copied %lu keys to pasteboard", (unsigned long)tokens.count);
}

+ (nullable NSString *)museAPIKey {
    NSDictionary *tokens = [self latestTokens];
    NSArray *priority = @[
        @"jarvisAuthToken", @"HCHLobster.jarvisAuthToken", @"museAPIKey",
        @"hch_session_abra_token", @"abraAccessToken", @"abraToken", @"abra_token",
        @"abraTokenStore-accessToken", @"abraTokenStore-token", @"abraAccessToken",
        @"muse_api_key", @"museApiKey",
        @"abraRefreshToken", @"abraUserID", @"abraDeviceAppFbid",
        @"hch_session_abra_user_id", @"hch_session_meta_account_id",
        @"meta_access_token", @"device_access_token", @"frl_access_token",
        @"hatch_sess", @"accessToken", @"access_token", @"refreshToken",
        @"refresh_token", @"id_token", @"auth_token", @"Authorization"
    ];
    for (NSString *key in priority) {
        NSString *raw = tokens[key];
        if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
        NSString *unwrapped = DKExtractStringInJSONValue(raw);
        if (unwrapped) return unwrapped;
        if (![raw containsString:@"KeyValueStoreKeychainStorageKey"] ||
            (![raw containsString:@">{"] && ![raw containsString:@">\""])) {
            return raw;
        }
    }
    // 大小写不敏感 + 模糊匹配
    for (NSString *key in tokens) {
        NSString *raw = tokens[key];
        if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
        NSString *lower = [key lowercaseString];
        BOOL relevant = [lower containsString:@"abra"] || [lower containsString:@"muse"] ||
            [lower containsString:@"apikey"] || [lower containsString:@"access_token"] ||
            [lower containsString:@"accesstoken"] || [lower containsString:@"jarvis"] ||
            [lower containsString:@"tokenstore"];
        if (!relevant) continue;
        NSString *unwrapped = DKExtractStringInJSONValue(raw);
        if (unwrapped) return unwrapped;
        if (![raw containsString:@"KeyValueStoreKeychainStorageKey"] ||
            (![raw containsString:@">{"] && ![raw containsString:@">\""])) {
            return raw;
        }
    }
    for (NSString *key in tokens) {
        NSString *raw = tokens[key];
        if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
        NSString *unwrapped = DKExtractStringInJSONValue(raw);
        if (unwrapped && [unwrapped hasPrefix:@"muse-"]) return unwrapped;
        if (![raw containsString:@"KeyValueStoreKeychainStorageKey"] ||
            (![raw containsString:@">{"] && ![raw containsString:@">\""])) {
            if ([raw hasPrefix:@"muse-"]) return raw;
        }
    }
    // 最后兜底：只返回 Hatch 进程里捕获到的、看起来像 Muse 凭据的值
    // 不再无条件返回任意长度 >=16 的 token（会把其他 App 的 token 误当 Muse API Key）
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.facebook.hatch"]) {
        NSArray<NSString *> *sortedKeys = [tokens.allKeys sortedArrayUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            return [tokens[b] length] > [tokens[a] length] ? NSOrderedAscending : NSOrderedDescending;
        }];
        for (NSString *key in sortedKeys) {
            NSString *raw = tokens[key];
            if (![raw isKindOfClass:[NSString class]] || !raw.length) continue;
            NSString *unwrapped = DKExtractStringInJSONValue(raw);
            if (unwrapped && unwrapped.length >= 16 && ![key hasPrefix:@"dk_"]) return unwrapped;
            if (![raw containsString:@"KeyValueStoreKeychainStorageKey"] ||
                (![raw containsString:@">{"] && ![raw containsString:@">\""])) {
                if (raw.length >= 16 && ![key hasPrefix:@"dk_"]) return raw;
            }
        }
    }
    return nil;
}

+ (void)rescanNow {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        NSDictionary *all = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        for (NSString *k in all) {
            if (DKIsTokenKey(k)) {
                NSString *v = DKStringValue(all[k]);
                if (v && v.length < 8192 && ![k hasPrefix:@"dk_"]) found[k] = v;
            }
        }
        if (found.count)
            [DKTokenCapture reportTokens:found source:@"manual-rescan"];
    });
    dispatch_async(dispatch_get_main_queue(), ^{
        [[self class] scanAllWebViews];
        [[self class] scanAllCookies];
    });
    if ([[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.facebook.hatch"]) {
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            if (DKMuseScanEnabled) {
                DKTokenCaptureScanMuse();
            }
        });
    }
}

+ (void)reportTokens:(NSDictionary<NSString *, NSString *> *)tokens source:(NSString *)source {
    if (!tokens.count) return;
    BOOL changed = NO;
    @synchronized ([DKTokenCapture class]) {
        if (!DKLatestTokens) [self latestTokens]; // lazy load
        for (NSString *k in tokens) {
            NSString *v = tokens[k];
            if (v.length && ![DKLatestTokens[k] isEqualToString:v]) {
                DKLatestTokens[k] = v;
                changed = YES;
            }
        }
        if (!changed) return;
        @try {
            [[NSUserDefaults standardUserDefaults]
                setObject:[NSPropertyListSerialization dataWithPropertyList:DKLatestTokens
                                                                     format:NSPropertyListXMLFormat_v1_0
                                                                    options:0
                                                                      error:nil]
                   forKey:@"dk_captured_tokens"];
            [[NSUserDefaults standardUserDefaults] synchronize];
        } @catch (NSException *e) { (void)e; }
        NSLog(@"[DK][TokenCapture] captured %@ via %@", DKLatestTokens.allKeys, source);
    }

    // 剪贴板 / 通知中心只能在主线程安全操作：
    // Keychain、CFPreferences 回调可能发生在任意后台线程，必须异步切回主线程。
    // 两者都受 dk.plist 开关控制，默认全关：后台抓取只落盘，不再打扰前台。
    BOOL autoCopy = DKConfigFlag(@"AutoCopyTokensToPasteboard", NO);
    BOOL notify   = DKConfigFlag(@"NotifyOnTokenCapture", NO);
    if (!autoCopy && !notify) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        if (autoCopy) {
            @try { [self copyLatestTokensToPasteboard]; } @catch (NSException *e) { (void)e; }
        }
        if (!notify) return;
        @try {
            NSDictionary *snapshot = [self latestTokens];
            UNMutableNotificationContent *c = [UNMutableNotificationContent new];
            c.title = @"DK Token 捕获";
            c.body = [NSString stringWithFormat:@"已捕获并复制到剪贴板：%@",
                      [snapshot.allKeys componentsJoinedByString:@", "]];
            UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:
                [NSString stringWithFormat:@"dk-token-%.0f", [[NSDate date] timeIntervalSince1970]]
                content:c trigger:nil];
            [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req
                withCompletionHandler:nil];
        } @catch (NSException *e) { (void)e; }
    });
}

/// 从任意字典/JSON 对象里挖 token 键
static NSDictionary *DKMineTokens(id obj) {
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    if ([obj isKindOfClass:[NSDictionary class]]) {
        for (NSString *k in obj) {
            if (DKIsTokenKey(k)) {
                NSString *v = DKStringValue(obj[k]);
                if (v && v.length < 8192) found[k] = v;
            } else {
                // 递归一层嵌套 JSON
                NSDictionary *nested = DKMineTokens(obj[k]);
                for (NSString *nk in nested) found[nk] = nested[nk];
            }
        }
    }
    return found;
}

#pragma mark - 1. NSURLSession 响应捕获

- (void)swizzleSession {
    SEL sel = @selector(dataTaskWithRequest:completionHandler:);
    Method m = class_getInstanceMethod([NSURLSession class], sel);
    if (!m) return;
    orig_dataTask = (void *(*)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *)))method_getImplementation(m);
    method_setImplementation(m, imp_implementationWithBlock(^(id self_, NSURLRequest *req, void (^cb)(NSData *, NSURLResponse *, NSError *)) {
        return orig_dataTask(self_, sel, req, ^(NSData *data, NSURLResponse *resp, NSError *err) {
            @try {
                // 响应头
                NSHTTPURLResponse *hr = (NSHTTPURLResponse *)resp;
                if ([hr isKindOfClass:[NSHTTPURLResponse class]]) {
                    NSDictionary *hdrTokens = DKMineTokens(hr.allHeaderFields);
                    if (hdrTokens.count)
                        [DKTokenCapture reportTokens:hdrTokens source:@"network-header"];
                }
                // JSON 响应体（登录接口的返回一般带 access_token/refresh_token）
                if (data.length && data.length < 4 * 1024 * 1024) {
                    id json = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    NSDictionary *bodyTokens = DKMineTokens(json);
                    if (bodyTokens.count)
                        [DKTokenCapture reportTokens:bodyTokens source:@"network-body"];
                }
            } @catch (NSException *e) {
                NSLog(@"[DK][TokenCapture] session scan error: %@", e);
            }
            if (cb) cb(data, resp, err);
        });
    }));
}

static void *(*orig_dataTask)(id, SEL, NSURLRequest *, void (^)(NSData *, NSURLResponse *, NSError *));

#pragma mark - 2. WKWebView cookie + localStorage 扫描

- (void)swizzleWebView {
    // 对主 window 的 WKWebView 全局扫描：登录后命中即写入剪贴板
    [NSTimer scheduledTimerWithTimeInterval:5.0 repeats:YES block:^(NSTimer *t) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [[self class] scanAllWebViews];
        });
    }];
}

+ (void)scanAllWebViews {
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        [self scanView:w];
    }
}

#pragma mark - 3. NSUserDefaults 扫描

- (void)scheduleDefaultsScan {
    [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *t) {
        NSDictionary *all = [[NSUserDefaults standardUserDefaults] dictionaryRepresentation];
        NSMutableDictionary *found = [NSMutableDictionary dictionary];
        for (NSString *k in all) {
            if (DKIsTokenKey(k)) {
                NSString *v = DKStringValue(all[k]);
                if (v && v.length < 8192 && ![k hasPrefix:@"dk_"]) found[k] = v;
            }
        }
        if (found.count)
            [DKTokenCapture reportTokens:found source:@"defaults"];
    }];
}


#pragma mark - 4b. Cookie 扫描（小浣熊：raccoon_token / raccoon_refresh_token 存于 WKHTTPCookieStore）

+ (void)scheduleCookieScan {
    [NSTimer scheduledTimerWithTimeInterval:3.0 repeats:YES block:^(NSTimer *t) {
        [[self class] scanAllCookies];
    }];
}

// JWT 值模式兜底：不看键名，看值本身
static BOOL DKLooksLikeJWT(NSString *v) {
    if (v.length < 40 || v.length > 8192) return NO;
    return [v hasPrefix:@"eyJ"] &&
           [v rangeOfString:@"."].location != NSNotFound;
}

+ (void)scanAllCookies {
    // 3.1 进程级 NSHTTPCookieStorage
    NSMutableDictionary *found = [NSMutableDictionary dictionary];
    for (NSHTTPCookie *c in [NSHTTPCookieStorage sharedHTTPCookieStorage].cookies) {
        if (DKIsTokenKey(c.name) || DKLooksLikeJWT(c.value)) {
            if (c.value.length && c.value.length < 8192) found[c.name] = c.value;
        }
    }
    if (found.count)
        [DKTokenCapture reportTokens:found source:@"cookie-storage"];

    // 3.2 WKWebView 进程内 cookie（真身在这）：对每个 WKWebView 的 dataStore 扫
    dispatch_async(dispatch_get_main_queue(), ^{
        [self scanWebViewCookies];
    });
}

+ (void)scanWebViewCookies {
    NSMutableArray<WKWebView *> *wvs = [NSMutableArray array];
    for (UIWindow *w in [UIApplication sharedApplication].windows)
        [self collectWebViews:w into:wvs];
    for (WKWebView *wv in wvs) {
        WKHTTPCookieStore *store = wv.configuration.websiteDataStore.httpCookieStore;
        if (!store) continue;
        [store getAllCookies:^(NSArray<NSHTTPCookie *> *cookies) {
            NSMutableDictionary *wf = [NSMutableDictionary dictionary];
            for (NSHTTPCookie *c in cookies) {
                if ((DKIsTokenKey(c.name) || DKLooksLikeJWT(c.value))
                    && c.value.length && c.value.length < 8192) {
                    // 排除 i18n 等噪音键
                    if ([c.name isEqualToString:@"i18nextLng"]) continue;
                    wf[c.name] = c.value;
                }
            }
            if (wf.count)
                [DKTokenCapture reportTokens:wf source:@"wkhttpcookiestore"];
        }];
    }
}

+ (void)collectWebViews:(UIView *)view into:(NSMutableArray *)out {
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:NSClassFromString(@"WKWebView")]) [out addObject:(WKWebView *)sub];
        else [self collectWebViews:sub into:out];
    }
}

// 3.3 JS 直读兜底：document.cookie（httpOnly 之外的）+ localStorage 全量枚举
+ (void)scanView:(UIView *)view {
    for (UIView *sub in view.subviews) {
        if ([sub isKindOfClass:NSClassFromString(@"WKWebView")]) {
            [(id)sub evaluateJavaScript:
                @"JSON.stringify({ck:document.cookie, ls:Object.fromEntries("
                "Object.entries(localStorage))})"
                completionHandler:^(id result, NSError *err) {
                if (![result isKindOfClass:[NSString class]]) return;
                NSData *d = [(NSString *)result dataUsingEncoding:NSUTF8StringEncoding];
                id json = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
                if (![json isKindOfClass:[NSDictionary class]]) return;
                NSMutableDictionary *tokens = [NSMutableDictionary dictionary];
                NSDictionary *ls = json[@"ls"];
                if ([ls isKindOfClass:[NSDictionary class]]) {
                    for (NSString *k in ls) {
                        NSString *v = DKStringValue(ls[k]);
                        if ((DKIsTokenKey(k) || DKLooksLikeJWT(v)) && v.length < 8192) tokens[k] = v;
                    }
                }
                NSString *ck = DKStringValue(json[@"ck"]);
                if (ck.length) {
                    for (NSString *pair in [ck componentsSeparatedByString:@";"]) {
                        NSArray *kv = [pair componentsSeparatedByString:@"="];
                        if (kv.count == 2) {
                            NSString *k = [kv[0] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
                            NSString *v = kv[1];
                            if ((DKIsTokenKey(k) || DKLooksLikeJWT(v)) && v.length < 8192) tokens[k] = v;
                        }
                    }
                }
                if (tokens.count)
                    [DKTokenCapture reportTokens:tokens source:@"webview-js"];
            }];
        } else {
            [self scanView:sub];
        }
    }
}

// 定时扫描（仅 Hatch/Muse 进程；通过 DKMuseScanEnabled 开关 + rescan 的 guard 兜底）
+ (void)scheduleMuseScan {
    if (!DKMuseScanEnabled) return;
    [NSTimer scheduledTimerWithTimeInterval:30.0 repeats:YES block:^(NSTimer *t) {
        if (!DKMuseScanEnabled) return;
        dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
            DKTokenCaptureScanMuse();
        });
    }];
}
+ (void)DKToggleMuseScan:(BOOL)enable {
    DKMuseScanEnabled = enable;
    NSLog(@"[DK][TokenCapture] muse scan %@", enable ? @"enabled" : @"disabled");
}
@end

#pragma mark - 5. Muse/Hatch 专用扫描

void DKTokenCaptureReportKeyValue(NSString *key, id value, NSString *source) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) return;
    if (!DKTokenCaptureReady) return;
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.facebook.hatch"]) return;
    NSString *s = DKStringValue(value);
    if (s.length == 0 || s.length >= 8192) return;
    if (!DKIsMuseTokenKey(key) && !DKLooksLikeMuseKey(key, s)) return;
    NSDictionary *found = @{ key: s };
    @try {
        [DKTokenCapture reportTokens:found source:source ?: @"muse-defaults"];
    } @catch (NSException *e) { (void)e; }
}

/// 读取一个 plist 文件并挖 Muse token
static void DKScanPlistFile(NSString *path, NSString *source, NSMutableDictionary *agg) {
    if (path.length == 0) return;
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:path];
    if (![dict isKindOfClass:[NSDictionary class]] || dict.count == 0) return;
    NSDictionary *found = DKMineMuseTokens(dict, 0);
    if (found.count) {
        @synchronized (agg) {
            [agg addEntriesFromDictionary:found];
        }
    }
}

/// 枚举目录下的 plist（不递归子目录，避免扫到无关缓存）
static void DKScanPlistDirectory(NSString *dir, NSString *source, NSMutableDictionary *agg) {
    if (dir.length == 0) return;
    NSArray<NSString *> *names = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:dir error:nil];
    for (NSString *name in names) {
        if (![name hasSuffix:@".plist"]) continue;
        NSString *lower = [name lowercaseString];
        // 只解析 Hatch/Muse 相关 suite，避免遍历整个 App Group 目录导致启动卡死
        BOOL relevant = [lower containsString:@"hatch"] || [lower containsString:@"abra"] ||
                        [lower containsString:@"stella"] || [lower containsString:@"muse"] ||
                        [lower containsString:@"facebook"] || [lower containsString:@"meta"];
        if (!relevant) continue;
        NSString *full = [dir stringByAppendingPathComponent:name];
        NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:full error:nil];
        if ([attrs[NSFileSize] unsignedLongLongValue] > 2 * 1024 * 1024) continue;
        DKScanPlistFile(full, source, agg);
    }
}

void DKTokenCaptureScanMuse(void) {
    if (!DKTokenCaptureReady) return;
    if (DKMuseScanRunning) return;
    DKMuseScanRunning = YES;
    @try {
    if (![[[NSBundle mainBundle] bundleIdentifier] isEqualToString:@"com.facebook.hatch"]) return;
    NSMutableDictionary *agg = [NSMutableDictionary dictionary];
    NSString *home = NSHomeDirectory();
    NSString *prefs = [home stringByAppendingPathComponent:@"Library/Preferences"];
    DKScanPlistDirectory(prefs, @"muse-prefs", agg);

    // App Group 共享容器里的 preferences（默认账号直接读；子账号由 DK 路径映射到账号目录）
    NSString *sharedRoot = @"/private/var/mobile/Containers/Shared/AppGroup";
    NSArray<NSString *> *groups = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:sharedRoot error:nil];
    for (NSString *uuid in groups) {
        NSString *p = [sharedRoot stringByAppendingPathComponent:
                       [uuid stringByAppendingPathComponent:@"Library/Preferences"]];
        DKScanPlistDirectory(p, @"muse-appgroup-prefs", agg);
    }

    // DK 账号目录（子账号隔离 suite）
    NSString *accountsRoot = [home stringByAppendingPathComponent:@"Documents/DKAccounts"];
    NSArray<NSString *> *accounts = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:accountsRoot error:nil];
    for (NSString *acct in accounts) {
        NSString *p = [accountsRoot stringByAppendingPathComponent:
                       [acct stringByAppendingPathComponent:@"Library/Preferences"]];
        DKScanPlistDirectory(p, @"muse-account-prefs", agg);
        // 子账号 App Group 共享容器（DK 映射后的 SharedAppGroup/<UUID>/Library/Preferences）
        NSString *shared = [accountsRoot stringByAppendingPathComponent:
                            [acct stringByAppendingPathComponent:@"SharedAppGroup"]];
        NSArray<NSString *> *uuids = [[NSFileManager defaultManager] contentsOfDirectoryAtPath:shared error:nil];
        for (NSString *uuid in uuids) {
            NSString *sp = [shared stringByAppendingPathComponent:
                            [uuid stringByAppendingPathComponent:@"Library/Preferences"]];
        DKScanPlistDirectory(sp, @"muse-account-appgroup-prefs", agg);
        }
    }

    if (agg.count) {
        [DKTokenCapture reportTokens:agg source:@"muse-plist"];
    }
    } @catch (NSException *e) {
        NSLog(@"[DK][TokenCapture] muse scan error: %@", e);
    }
    DKScanKeychainForMuse();
    DKMuseScanRunning = NO;
}

void DKTokenCaptureInspectKeychainResult(id result, NSDictionary *query, NSString *source) {
    if (!DKTokenCaptureReady) return;
    if (!result) return;
    if ([result isKindOfClass:[NSArray class]]) {
        for (id item in (NSArray *)result) {
            DKTokenCaptureInspectKeychainResult(item, query, source);
        }
        return;
    }
    NSMutableDictionary *agg = [NSMutableDictionary dictionary];
    // 结果可能是 NSDictionary（含 kSecValueData）或 NSData/NSString
    if ([result isKindOfClass:[NSDictionary class]]) {
        NSDictionary *dict = (NSDictionary *)result;
        // 收集 service/account/label/generic 作为键名提示，优先命中 Muse 关键字的
        NSMutableArray<NSString *> *hints = [NSMutableArray array];
        for (id k in @[ (__bridge id)kSecAttrService, (__bridge id)kSecAttrAccount,
                        (__bridge id)kSecAttrLabel, (__bridge id)kSecAttrGeneric ]) {
            id v = query ? query[k] : nil;
            if (!v) v = dict[k];
            NSString *s = DKStringValue(v);
            if (s.length && s.length < 256 && ![hints containsObject:s]) [hints addObject:s];
        }
        NSString *hint = nil;
        for (NSString *h in hints) {
            if (DKIsMuseTokenKey(h)) { hint = h; break; }
        }
        if (!hint.length && hints.count) hint = hints.firstObject;

        // 判断这个 Keychain 项是否属于 Hatch/Muse（service/account/label/generic 任一命中）
        BOOL museItem = NO;
        for (NSString *h in hints) {
            NSString *lower = [h lowercaseString];
            if ([lower containsString:@"hatch"] || [lower containsString:@"abra"] ||
                [lower containsString:@"stella"] || [lower containsString:@"muse"] ||
                [lower containsString:@"com.facebook.graph"] ||
                [lower containsString:@"platformfamily"] ||
                [lower containsString:@"appgrouptokenshare"]) {
                museItem = YES;
                break;
            }
        }

        NSDictionary *found = DKMineMuseTokens(dict, 0);
        for (NSString *k in found) agg[k] = found[k];

        id rawData = dict[(__bridge id)kSecValueData];
        NSString *valueData = DKStringValue(rawData);
        if ([rawData isKindOfClass:[NSData class]]) {
            NSData *data = (NSData *)rawData;
            // 尝试把 Keychain 二进制/JSON/plist 数据解析成字典再挖
            if (data.length > 2 && data.length < 256 * 1024) {
                id parsed = nil;
                @try {
                    parsed = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
                    if (!parsed) {
                        parsed = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
                    }
                } @catch (NSException *e) { (void)e; }
                if ([parsed isKindOfClass:[NSDictionary class]] || [parsed isKindOfClass:[NSArray class]]) {
                    NSDictionary *nested = DKMineMuseTokens(parsed, 0);
                    for (NSString *k in nested) agg[k] = nested[k];
                }
            }
        }
        if (valueData.length && valueData.length < 16384) {
            NSString *keyName = hint.length ? hint : @"keychain-value";
            BOOL hit = DKIsMuseTokenKey(keyName) || DKLooksLikeMuseKey(keyName, valueData) ||
                [valueData hasPrefix:@"muse-"] || [valueData containsString:@"abra"] ||
                (hint && [hint lowercaseString].length && DKIsMuseTokenKey(hint)) ||
                (museItem && valueData.length >= 16);
            if (hit) {
                agg[keyName] = valueData;
                if (hint && ![keyName isEqualToString:hint]) agg[hint] = valueData;
            }
        }
        // 多个 hint 都带上（方便用户在 Token 列表里认出）
        if (valueData.length && valueData.length < 8192) {
            for (NSString *h in hints) {
                if (DKIsMuseTokenKey(h) && !agg[h]) agg[h] = valueData;
            }
        }
    } else {
        NSString *s = DKStringValue(result);
        if (s.length && s.length < 8192 &&
            ([s hasPrefix:@"muse-"] || [s containsString:@"abra"] || DKLooksLikeJWT(s))) {
            agg[@"keychain-value"] = s;
        }
    }
    // 清理空值
    for (NSString *k in [agg allKeys]) {
        if ([agg[k] length] == 0) [agg removeObjectForKey:k];
    }
    if (agg.count) {
        [DKTokenCapture reportTokens:agg source:source ?: @"keychain"];
    }
}

// ============================================================
// 4. Keychain 接入说明（复用 Tweak.x 已有 hook，无需改 DKKeychainHook.m）
//    在 Tweak.x 的 hooked_SecItemAdd / hooked_SecItemCopyMatching 成功分支
//    （ret == errSecSuccess 处）加两行：
//
//      NSDictionary *dkTk = DKMineKeychainResult(result);
//      if (dkTk.count) [DKTokenCapture reportTokens:dkTk source:@"keychain"];
//
//    DKMineKeychainResult 可直接用本文件的思路实现：取 query/attrs 中
//    kSecAttrAccount / kSecAttrService 命中 DKIsTokenKey 的 value。
//    SecItemAdd 的 query 本身含 kSecValueData（明文 token），直接挖。
// ============================================================
