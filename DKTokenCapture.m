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

static NSArray<NSString *> *DKTokenKeys(void) {
    NSArray *cfg = [[NSUserDefaults standardUserDefaults] arrayForKey:@"TokenKeys"];
    if (cfg.count) return cfg;
    return @[@"access_token", @"refresh_token", @"accessToken", @"refreshToken",
             @"Authorization", @"id_token", @"auth_token"];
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

@interface DKTokenCapture ()
+ (void)scheduleCookieScan;
+ (void)scanAllCookies;
+ (void)scanWebViewCookies;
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
    BOOL enabled = [[NSUserDefaults standardUserDefaults] boolForKey:@"EnableTokenCapture"];
    // dk.plist 的 DKConfig 键未显式写入 standardUserDefaults 时默认 YES
    NSDictionary *cfg = nil;
    // 兼容：EnableTokenCapture 缺省时启用
    if (![[NSUserDefaults standardUserDefaults] objectForKey:@"EnableTokenCapture"] && enabled == NO) {
        // 无法从 plist 读到时保守启用
        enabled = YES;
    }
    if (!enabled) {
        NSLog(@"[DK][TokenCapture] disabled by config");
        return;
    }
    [self swizzleSession];
    [self swizzleWebView];
    [self scheduleDefaultsScan];
    [DKTokenCapture scheduleCookieScan];
    NSLog(@"[DK][TokenCapture] enabled, listening on session/webview/defaults");
}

#pragma mark - 存储 / 输出

static NSMutableDictionary *DKLatestTokens = nil;

+ (NSDictionary<NSString *, NSString *> *)latestTokens {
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
}

+ (void)reportTokens:(NSDictionary<NSString *, NSString *> *)tokens source:(NSString *)source {
    if (!tokens.count) return;
    if (!DKLatestTokens) [self latestTokens]; // lazy load
    BOOL changed = NO;
    for (NSString *k in tokens) {
        NSString *v = tokens[k];
        if (v.length && ![DKLatestTokens[k] isEqualToString:v]) {
            DKLatestTokens[k] = v;
            changed = YES;
        }
    }
    if (!changed) return;
    [[NSUserDefaults standardUserDefaults]
        setObject:[NSPropertyListSerialization dataWithPropertyList:DKLatestTokens
                                                             format:NSPropertyListXMLFormat_v1_0
                                                            options:0
                                                              error:nil]
           forKey:@"dk_captured_tokens"];
    [[NSUserDefaults standardUserDefaults] synchronize];
    NSLog(@"[DK][TokenCapture] captured %@ via %@: %@", DKLatestTokens.allKeys, source,
          [DKLatestTokens keysOfEntriesPassingTest:^BOOL(NSString *k, NSString *v, BOOL *stop) {
              return k.length > 0;
          }]);

    // 自动复制 + 通知
    [self copyLatestTokensToPasteboard];

    UNMutableNotificationContent *c = [UNMutableNotificationContent new];
    c.title = @"DK Token 捕获";
    c.body = [NSString stringWithFormat:@"已捕获并复制到剪贴板：%@",
              [DKLatestTokens.allKeys componentsJoinedByString:@", "]];
    UNNotificationRequest *req = [UNNotificationRequest requestWithIdentifier:
        [NSString stringWithFormat:@"dk-token-%@", [[NSDate date] timeIntervalSince1970]]
        content:c trigger:nil];
    [[UNUserNotificationCenter currentNotificationCenter] addNotificationRequest:req
        withCompletionHandler:nil];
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
@end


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
