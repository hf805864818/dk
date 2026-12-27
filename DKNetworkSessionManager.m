#import "DKNetworkSessionManager.h"
#import "DKAccountManager.h"
#import "DKUserDefaultsHook.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <unistd.h>

// ============================================================
// Keychain 备份校验和工具
// ============================================================
static NSString* DKSHA256ForData(NSData *data) {
    if (!data) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);
    NSMutableString *output = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [output appendFormat:@"%02x", digest[i]];
    }
    return output;
}

// ============================================================
// DKNetworkSessionManager
// 管理每个账号的网络会话状态（Cookie、Token 等）
// 确保切换账号后无需重新登录
// ============================================================

static BOOL DKSessionRestoreInProgress = NO;
static NSDate *DKSessionBackupSuspendedUntil = nil;

static NSArray<NSString *>* DKAuthHeaderKeys(void) {
    return @[@"auth_token", @"access_token", @"refresh_token",
             @"session_id", @"Authorization", @"Bearer",
             @"x-auth-token", @"token",
             @"uid", @"user_id", @"userId", @"account_id", @"accountId",
             @"user", @"account", @"profile", @"jwt", @"credential"];
}

static BOOL DKIsSessionRelatedDefaultsKey(NSString *key) {
    if (![key isKindOfClass:[NSString class]] || key.length == 0) {
        return NO;
    }

    NSString *lowerKey = [key lowercaseString];
    NSArray<NSString *> *keywords = @[
        @"token", @"auth", @"session", @"login", @"jwt", @"bearer",
        @"credential", @"uid", @"userid", @"user_id",
        @"accountid", @"account_id", @"profile"
    ];

    for (NSString *keyword in keywords) {
        if ([lowerKey containsString:keyword]) {
            return YES;
        }
    }

    return NO;
}

@implementation DKNetworkSessionManager

+ (instancetype)sharedInstance {
    static DKNetworkSessionManager *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[DKNetworkSessionManager alloc] init];
    });
    return instance;
}

+ (instancetype)sharedManager {
    return [self sharedInstance];
}

- (void)setup {
    // 监听应用进入后台，保存会话
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_applicationDidEnterBackground)
                                                 name:UIApplicationDidEnterBackgroundNotification
                                               object:nil];

    // 监听应用即将终止
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(_applicationWillTerminate)
                                                 name:UIApplicationWillTerminateNotification
                                               object:nil];

    NSLog(@"[DK] 网络会话管理器已初始化");
}

- (void)saveCurrentSession {
    // 恢复会话时会批量删除/写入 Cookie，NSHTTPCookieStorage Hook 会触发本方法。
    // 此时不能备份，否则会把切换前账号的 Cookie 覆盖到目标账号快照里。
    if (DKSessionRestoreInProgress) {
        return;
    }

    if (DKSessionBackupSuspendedUntil &&
        [[NSDate date] compare:DKSessionBackupSuspendedUntil] == NSOrderedAscending) {
        NSLog(@"[DK] 自动会话备份已暂停，跳过本次保存");
        return;
    }

    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];

    // 默认账号也必须保存。
    // NSHTTPCookieStorage 是进程级共享存储，B 账号登录后可能覆盖当前 Cookie；
    // 如果默认账号不备份，切回默认账号时就容易掉到登录页。
    [self backupSessionForAccount:currentAccount];
}

- (void)suspendAutomaticSessionBackupForSeconds:(NSTimeInterval)seconds {
    NSTimeInterval duration = MAX(seconds, 0);
    DKSessionBackupSuspendedUntil = [NSDate dateWithTimeIntervalSinceNow:duration];
    NSLog(@"[DK] 自动会话备份暂停 %.1f 秒", duration);
}

- (BOOL)snapshotDefaultSessionIfActive {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    if (![currentAccount isEqualToString:[manager defaultAccountName]]) {
        NSLog(@"[DK] 当前不是默认账号，跳过默认账号快照");
        return NO;
    }

    [[NSUserDefaults standardUserDefaults] synchronize];
    [self backupSessionForAccount:[manager defaultAccountName]];
    NSLog(@"[DK] 默认账号会话快照已保存");
    return YES;
}

- (BOOL)hasSessionSnapshotForAccount:(NSString *)accountName {
    NSString *sessionPath = [self sessionPathForAccount:accountName];
    return [[NSFileManager defaultManager] fileExistsAtPath:sessionPath];
}

- (void)restoreSessionForAccount:(NSString *)accountName {
    [self restoreSessionForAccount:accountName clearSessionIfMissing:NO];
}

- (void)restoreSessionForAccount:(NSString *)accountName clearSessionIfMissing:(BOOL)clearSessionIfMissing {
    NSString *sessionPath = [self sessionPathForAccount:accountName];
    NSFileManager *fm = [NSFileManager defaultManager];

    if (![fm fileExistsAtPath:sessionPath]) {
        NSLog(@"[DK] 账号 %@ 没有已保存的会话数据", accountName);
        // 新增的非默认账号没有会话时，清空当前 Cookie，避免沿用上一个账号。
        // 如果升级插件时当前在 B/C/D，默认账号可能没有快照；
        // 用户主动切回默认账号时也要清空子账号 Cookie，进入干净的默认账号环境。
        DKAccountManager *manager = [DKAccountManager sharedManager];
        if (clearSessionIfMissing ||
            ![accountName isEqualToString:[manager defaultAccountName]]) {
            DKSessionRestoreInProgress = YES;
            @try {
                [self _clearCurrentSessionStateForAccount:accountName];
            } @finally {
                DKSessionRestoreInProgress = NO;
            }
        }
        return;
    }

    // 读取会话数据
    NSDictionary *sessionData = [NSDictionary dictionaryWithContentsOfFile:sessionPath];
    if (!sessionData) return;

    DKSessionRestoreInProgress = YES;

    @try {
        DKAccountManager *manager = [DKAccountManager sharedManager];
        BOOL isDefault = [accountName isEqualToString:[manager defaultAccountName]];
        NSArray *cookiesData = sessionData[@"cookies"];
        BOOL hasCookiesToRestore = [cookiesData isKindOfClass:[NSArray class]] && cookiesData.count > 0;

        // 恢复前先清理旧登录态，避免不同账号互相污染。
        // 默认账号：只有在快照里确实有 Cookie 可恢复时才清 Cookie；
        // 若没有 Cookie 快照，绝不能清掉 AppDataManager 刚从 .default_backup
        // 恢复出来的 Library/Cookies（Hatch 的 NSHTTPCookieStorage 会因此全空）。
        if (!isDefault || hasCookiesToRestore) {
            [self _clearCurrentSessionStateForAccount:accountName];
        }

        // 恢复 Cookie
        if (hasCookiesToRestore) {
            [self _restoreCookiesFromData:cookiesData];
        }

        // 恢复 HTTP 头部 Token
        NSDictionary *headers = sessionData[@"authHeaders"];
        if (headers) {
            // 默认账号：如果有完整域快照（__DK_FULL_DOMAIN__），则恢复。
            // 完整域快照是可靠的：它记录了切换前默认账号的完整 UserDefaults 状态。
            // 如果没有完整域快照，跳过恢复，避免旧白名单快照覆盖默认账号登录态。
            NSDictionary *fullDomain = headers[@"__DK_FULL_DOMAIN__"];
            BOOL hasFullDomain = [fullDomain isKindOfClass:[NSDictionary class]] && fullDomain.count > 0;
            if (!isDefault || hasFullDomain) {
                [self _restoreAuthHeaders:headers];
            } else {
                NSLog(@"[DK] 默认账号无完整域快照，跳过 authHeaders 恢复，仅恢复 Cookie");
            }
        }

        // 恢复 NSURLSession 配置
        NSData *sessionConfigData = sessionData[@"sessionConfig"];
        if (sessionConfigData) {
            [self _restoreSessionConfig:sessionConfigData];
        }
    } @finally {
        DKSessionRestoreInProgress = NO;
    }

    NSLog(@"[DK] 账号 %@ 的网络会话已恢复", accountName);
}

- (void)backupSessionForAccount:(NSString *)accountName {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSMutableDictionary *sessionData = [NSMutableDictionary dictionary];

    // 备份 Cookie
    NSArray *cookies = [self _captureCookies];
    if (cookies) {
        sessionData[@"cookies"] = cookies;
    }

    // 备份 HTTP 头部
    // 注意：authHeaders 中包含 __DK_ISOLATION_PLIST__ / __DK_FULL_DOMAIN__
    // 等 DK 内部元数据键（用于会话恢复），不应被注入为 HTTP 头。
    // NSURLSessionConfiguration Hook 中的 DKFilterAuthHeadersForHTTP()
    // 会过滤这些键，仅注入合法的 HTTP 头。
    NSDictionary *headers = [self _captureAuthHeaders];
    if (headers) {
        sessionData[@"authHeaders"] = headers;
    }

    // 备份 NSURLSession 配置
    NSData *configData = [self _captureSessionConfig];
    if (configData) {
        sessionData[@"sessionConfig"] = configData;
    }

    BOOL isDefaultAccount = [accountName isEqualToString:[manager defaultAccountName]];
    BOOL hasCookies = cookies.count > 0;
    BOOL hasFullDomain = [headers[@"__DK_FULL_DOMAIN__"] isKindOfClass:[NSDictionary class]] &&
                         [headers[@"__DK_FULL_DOMAIN__"] count] > 0;
    NSString *sessionPath = [self sessionPathForAccount:accountName];

    // 默认账号：只有当捕获到完整域快照时才允许覆盖旧快照。
    // 防止 NSUserDefaults 被意外清空时用空数据覆盖有效备份。
    if (isDefaultAccount && !hasCookies && !hasFullDomain &&
        [[NSFileManager defaultManager] fileExistsAtPath:sessionPath]) {
        NSLog(@"[DK] 默认账号当前未检测到有效完整域快照，保留已有默认账号快照");
        return;
    }

    // 保存时间戳
    sessionData[@"backupTime"] = [NSDate date];
    sessionData[@"accountName"] = accountName;

    // 写入文件
    // 确保目录存在
    NSString *sessionDir = [sessionPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:sessionDir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    [sessionData writeToFile:sessionPath atomically:YES];
    // 强制刷盘，避免 exit(0) 前数据丢失
    sync();
    NSLog(@"[DK] 账号 %@ 的网络会话已备份", accountName);
}

- (NSString *)sessionPathForAccount:(NSString *)accountName {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    if ([accountName isEqualToString:[manager defaultAccountName]]) {
        // 默认账号的会话快照放在 DK 自己的数据根目录，避免污染应用原始 Cookie 目录。
        return [manager.accountsRootPath stringByAppendingPathComponent:@".dk_default_session.plist"];
    }

    NSString *accountPath = [manager dataPathForAccount:accountName];
    return [accountPath stringByAppendingPathComponent:@"Library/Cookies/.dk_session.plist"];
}

- (void)scheduleSessionRefresh {
    // 每 30 分钟刷新一次所有账号的会话
    [NSTimer scheduledTimerWithTimeInterval:1800
                                    repeats:YES
                                      block:^(NSTimer *timer) {
        [self _refreshAllSessions];
    }];

    NSLog(@"[DK] 会话定期刷新已启动（每30分钟）");
}

#pragma mark - Private

- (void)_applicationDidEnterBackground {
    [self saveCurrentSession];
    // 后台刷新所有会话
    [self _refreshAllSessions];
}

- (void)_applicationWillTerminate {
    [self saveCurrentSession];
}

- (void)_refreshAllSessions {
    NSArray *accounts = [[DKAccountManager sharedManager] allAccountNames];
    for (NSString *accountName in accounts) {
        // 尝试刷新会话（发送心跳请求）
        [self _sendHeartbeatForAccount:accountName];
    }
}

- (void)_sendHeartbeatForAccount:(NSString *)accountName {
    // 发送轻量心跳请求保持 Token 活跃
    // 具体实现取决于目标应用的后端 API
    // 这里提供框架，实际 API 端点需要根据 TRAE 后端调整
    //
    // 心跳 URL (api.trae.ai/heartbeat) 是 TRAE 专属端点。
    // 非 TRAE 应用（如 MonkeyCode）跳过心跳，避免向无关 API 发送请求。
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
    if (![bundleID isEqualToString:@"com.stone.solo.cn"]) {
        return;
    }

    NSString *sessionPath = [self sessionPathForAccount:accountName];
    NSDictionary *sessionData = [NSDictionary dictionaryWithContentsOfFile:sessionPath];
    if (!sessionData) return;

    NSDictionary *headers = sessionData[@"authHeaders"];
    if (!headers) return;

    // 发送心跳请求
    NSURL *url = [NSURL URLWithString:@"https://api.trae.ai/heartbeat"];
    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = @"POST";
    request.timeoutInterval = 10;

    for (NSString *key in headers) {
        [request setValue:headers[key] forHTTPHeaderField:key];
    }

    NSURLSession *session = [NSURLSession sharedSession];
    [[session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            NSLog(@"[DK] 账号 %@ 心跳失败: %@", accountName, error.localizedDescription);
        } else {
            NSLog(@"[DK] 账号 %@ 心跳成功", accountName);
        }
    }] resume];
}

#pragma mark - Cookie 管理

- (void)_clearAllCookies {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    NSArray *cookies = [[storage cookies] copy];
    for (NSHTTPCookie *cookie in cookies) {
        [storage deleteCookie:cookie];
    }
}

- (NSArray *)_captureCookies {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];
    NSArray *cookies = [storage cookies];

    NSMutableArray *cookieDataList = [NSMutableArray array];
    for (NSHTTPCookie *cookie in cookies) {
        NSDictionary *props = [cookie properties];
        if (props) {
            [cookieDataList addObject:props];
        }
    }

    return cookieDataList;
}

- (void)_restoreCookiesFromData:(NSArray *)cookieDataList {
    NSHTTPCookieStorage *storage = [NSHTTPCookieStorage sharedHTTPCookieStorage];

    for (NSDictionary *props in cookieDataList) {
        NSHTTPCookie *cookie = [NSHTTPCookie cookieWithProperties:props];
        if (cookie) {
            [storage setCookie:cookie];
        }
    }
}

#pragma mark - Auth Header 管理

- (NSDictionary *)_captureAuthHeaders {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    NSMutableDictionary *headers = [NSMutableDictionary dictionary];

    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];

    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        // 默认账号：保存完整 NSUserDefaults 域快照。
        // TTAccountSDK 使用 com.toutiao.account.userdefault.* 等键名，
        // 固定白名单无法覆盖，必须全量备份。
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        NSDictionary *fullDomain = [defaults persistentDomainForName:bundleID];
        if ([fullDomain isKindOfClass:[NSDictionary class]] && fullDomain.count > 0) {
            headers[@"__DK_FULL_DOMAIN__"] = fullDomain;
            NSLog(@"[DK] 默认账号完整 UserDefaults 域已捕获 %lu 键", (unsigned long)fullDomain.count);
        }
    } else {
        // 子账号：直接从隔离 plist 读取全部数据。
        // [NSUserDefaults dictionaryRepresentation] 没有被 Hook，
        // 子账号时它返回的是沙盒（空）的字典，而非隔离 plist 的数据。
        // 必须用 DKReadAccountUserDefaultsDictionary 直接读取隔离 plist 文件。
        NSDictionary *isolationDict = DKReadAccountUserDefaultsDictionary();
        if (isolationDict && isolationDict.count > 0) {
            headers[@"__DK_ISOLATION_PLIST__"] = isolationDict;
            NSLog(@"[DK] 子账号隔离 plist 已捕获 %lu 键", (unsigned long)isolationDict.count);
        }
    }

    for (NSString *key in DKAuthHeaderKeys()) {
        id value = [defaults objectForKey:key];
        if (value) {
            headers[key] = value;
        }
    }

    // 子账号的 dictionaryRepresentation 返回的是沙盒（空），
    // 所以 session-related keys 扫描对子账号无效。跳过这步，
    // 子账号的完整数据已通过 __DK_ISOLATION_PLIST__ 捕获。
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        NSDictionary *allDefaults = [defaults dictionaryRepresentation];
        for (NSString *key in allDefaults) {
            if (DKIsSessionRelatedDefaultsKey(key)) {
                id value = allDefaults[key];
                if (value) {
                    headers[key] = value;
                }
            }
        }
    }

    return headers;
}

- (void)_restoreAuthHeaders:(NSDictionary *)headers {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];

    // 检查是否有完整域快照（默认账号专用）
    NSDictionary *fullDomain = headers[@"__DK_FULL_DOMAIN__"];
    if ([fullDomain isKindOfClass:[NSDictionary class]] && fullDomain.count > 0) {
        DKAccountManager *manager = [DKAccountManager sharedManager];
        NSString *currentAccount = [manager currentAccountName];
        if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
            // 默认账号：恢复完整 NSUserDefaults 域。
            // 先清除当前域，再全量写入快照。
            NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
            [defaults removePersistentDomainForName:bundleID];
            [defaults setPersistentDomain:fullDomain forName:bundleID];
            [defaults synchronize];
            NSLog(@"[DK] 默认账号完整 UserDefaults 域已恢复 %lu 键", (unsigned long)fullDomain.count);
            return;
        }
    }

    // 检查是否有隔离 plist 快照（子账号专用）
    NSDictionary *isolationDict = headers[@"__DK_ISOLATION_PLIST__"];
    if (isolationDict) {
        DKAccountManager *manager = [DKAccountManager sharedManager];
        NSString *currentAccount = [manager currentAccountName];
        if (![currentAccount isEqualToString:[manager defaultAccountName]]) {
            // 子账号：直接写入隔离 plist 文件，恢复全部 NSUserDefaults 数据
            DKWriteAccountUserDefaultsDictionary(isolationDict);
            NSLog(@"[DK] 子账号隔离 plist 已恢复 %lu 键", (unsigned long)isolationDict.count);
            return;
        }
    }

    [self _clearAuthHeaders];
    for (NSString *key in headers) {
        if ([key isEqualToString:@"__DK_FULL_DOMAIN__"]) continue;
        if ([key isEqualToString:@"__DK_ISOLATION_PLIST__"]) continue;
        [defaults setObject:headers[key] forKey:key];
    }
    [defaults synchronize];
}

- (void)_clearAuthHeaders {
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    for (NSString *key in DKAuthHeaderKeys()) {
        [defaults removeObjectForKey:key];
    }

    NSDictionary *allDefaults = [defaults dictionaryRepresentation];
    for (NSString *key in allDefaults) {
        if (DKIsSessionRelatedDefaultsKey(key)) {
            [defaults removeObjectForKey:key];
        }
    }

    [defaults synchronize];
}

- (void)_clearCurrentSessionStateForAccount:(NSString *)accountName {
    [self _clearAllCookies];

    DKAccountManager *manager = [DKAccountManager sharedManager];
    if (![accountName isEqualToString:[manager defaultAccountName]]) {
        // 非默认账号：清除认证键，避免子账号残留污染。
        [self _clearAuthHeaders];
    }
    // 默认账号：只清 Cookie，保留原始 UserDefaults 认证数据。
    // 默认账号快照可能未完整捕获应用实际使用的认证键，
    // 若预先清除会导致原始登录态丢失且无法恢复。
}

#pragma mark - URLSession 配置管理

- (NSData *)_captureSessionConfig {
    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];
    NSMutableDictionary *configDict = [NSMutableDictionary dictionary];

    if (config.HTTPAdditionalHeaders) {
        configDict[@"HTTPAdditionalHeaders"] = config.HTTPAdditionalHeaders;
    }
    if (config.HTTPCookieStorage) {
        configDict[@"hasCookieStorage"] = @YES;
    }
    configDict[@"timeoutIntervalForRequest"] = @(config.timeoutIntervalForRequest);
    configDict[@"timeoutIntervalForResource"] = @(config.timeoutIntervalForResource);

    return [NSKeyedArchiver archivedDataWithRootObject:configDict requiringSecureCoding:NO error:nil];
}

- (void)_restoreSessionConfig:(NSData *)configData {
    NSDictionary *configDict = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSDictionary class]
                                                                  fromData:configData
                                                                     error:nil];
    if (!configDict) return;

    NSURLSessionConfiguration *config = [NSURLSessionConfiguration defaultSessionConfiguration];

    NSDictionary *headers = configDict[@"HTTPAdditionalHeaders"];
    if (headers) {
        config.HTTPAdditionalHeaders = headers;
    }
    if ([configDict[@"timeoutIntervalForRequest"] doubleValue] > 0) {
        config.timeoutIntervalForRequest = [configDict[@"timeoutIntervalForRequest"] doubleValue];
    }
    if ([configDict[@"timeoutIntervalForResource"] doubleValue] > 0) {
        config.timeoutIntervalForResource = [configDict[@"timeoutIntervalForResource"] doubleValue];
    }
}

// ============================================================
// 默认账号 Keychain 备份/恢复
// 切换前保存默认账号所有 Keychain 项（无 DK_ 前缀），
// 切回默认账号时恢复。防止 TTAccountSDK 在子账号登录
// 时误删或覆盖默认账号的 Keychain 数据。
// ============================================================

// 只备份可导出、可完整重建的账号凭证类。
// kSecClassKey 的私钥无法通过 kSecReturnData 导出；旧代码把 Key 类也清掉，
// Hatch/Muse 的登录加密密钥、App Attest/设备密钥会被永久破坏，切回默认账号
// 后表现为“会话失效、必须重新登录”。设备密钥本来就被 Keychain Hook 跳过，
// 不应在切走时删除。
static NSArray *DKDefaultAccountKeychainClasses(void) {
    return @[
        (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecClassInternetPassword,
    ];
}

static BOOL DKKeychainValueHasDKPrefix(id value) {
    if ([value isKindOfClass:[NSString class]]) {
        return [(NSString *)value hasPrefix:@"DK_"];
    }
    if ([value isKindOfClass:[NSData class]]) {
        NSString *str = [[NSString alloc] initWithData:(NSData *)value encoding:NSUTF8StringEncoding];
        return [str hasPrefix:@"DK_"];
    }
    return NO;
}

static BOOL DKKeychainItemIsSubAccount(NSDictionary *item) {
    if (![item isKindOfClass:[NSDictionary class]]) return NO;
    NSArray *keys = @[
        (__bridge id)kSecAttrService,
        (__bridge id)kSecAttrAccount,
        (__bridge id)kSecAttrLabel,
        (__bridge id)kSecAttrGeneric,
    ];
    for (id key in keys) {
        if (DKKeychainValueHasDKPrefix(item[key])) return YES;
    }
    return NO;
}

- (NSString *)_defaultKeychainPendingMarkerPath {
    return [[[DKAccountManager sharedManager] accountsRootPath]
            stringByAppendingPathComponent:@".dk_default_keychain_pending"];
}

- (NSArray *)_copyAllDefaultKeychainItemsForClass:(id)secClass status:(OSStatus *)outStatus {
    NSMutableDictionary *query = [NSMutableDictionary dictionary];
    query[(__bridge id)kSecClass] = secClass;
    query[(__bridge id)kSecMatchLimit] = (__bridge id)kSecMatchLimitAll;
    query[(__bridge id)kSecReturnAttributes] = @YES;
    query[(__bridge id)kSecReturnData] = @YES;
    // 同时覆盖 iCloud Keychain 同步项；部分系统版本不接受 Any，回退重试。
    query[(__bridge id)kSecAttrSynchronizable] = (__bridge id)kSecAttrSynchronizableAny;

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (status == errSecParam) {
        if (result) { CFRelease(result); result = NULL; }
        [query removeObjectForKey:(__bridge id)kSecAttrSynchronizable];
        status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    }
    if (outStatus) *outStatus = status;

    if (status == errSecItemNotFound) {
        if (result) CFRelease(result);
        return @[];
    }
    if (status != errSecSuccess || !result) {
        if (result) CFRelease(result);
        return nil;
    }

    NSArray *items = nil;
    if (CFGetTypeID(result) == CFArrayGetTypeID()) {
        items = (__bridge_transfer NSArray *)result;
    } else if (CFGetTypeID(result) == CFDictionaryGetTypeID()) {
        items = @[(__bridge_transfer NSDictionary *)result];
    } else {
        CFRelease(result);
        return nil;
    }
    NSMutableArray *dicts = [NSMutableArray arrayWithCapacity:items.count];
    for (id item in items) {
        if ([item isKindOfClass:[NSDictionary class]]) [dicts addObject:item];
    }
    return dicts;
}

- (NSData *)_defaultKeychainBackupDataIfValid {
    NSString *snapshotPath = [self sessionPathForAccount:@"__default_keychain__"];
    NSData *archivedData = [NSData dataWithContentsOfFile:snapshotPath];
    if (!archivedData) return nil;
    NSString *checksumPath = [snapshotPath stringByAppendingString:@".sha256"];
    NSString *savedChecksum = [NSString stringWithContentsOfFile:checksumPath
                                                        encoding:NSUTF8StringEncoding
                                                           error:nil];
    if (savedChecksum.length == 0) return nil;
    NSString *actualChecksum = DKSHA256ForData(archivedData);
    if (![savedChecksum isEqualToString:actualChecksum]) {
        NSLog(@"[DK] ❌ 默认账号 Keychain 备份校验失败（expected=%@ actual=%@）",
              savedChecksum, actualChecksum);
        return nil;
    }
    return archivedData;
}

- (BOOL)_backupDefaultAccountKeychainNow {
    NSLog(@"[DK] 备份默认账号 Keychain 数据...");
    NSMutableArray *allItems = [NSMutableArray array];

    for (id secClass in DKDefaultAccountKeychainClasses()) {
        OSStatus status = errSecSuccess;
        NSArray *items = [self _copyAllDefaultKeychainItemsForClass:secClass status:&status];
        if (!items) {
            NSLog(@"[DK] ❌ 读取默认账号 Keychain 失败 class=%@ status=%d，放弃备份",
                  secClass, (int)status);
            return NO;
        }
        for (NSDictionary *item in items) {
            if (DKKeychainItemIsSubAccount(item)) continue;
            NSData *valueData = item[(__bridge id)kSecValueData];
            if (![valueData isKindOfClass:[NSData class]] || valueData.length == 0) {
                // 无法导出 data 的项（例如受 ACL 保护）不备份也不删除。
                continue;
            }
            NSMutableDictionary *taggedItem = [item mutableCopy];
            taggedItem[@"__DK_KeychainClass__"] = secClass;
            [allItems addObject:taggedItem];
        }
    }

    NSString *snapshotPath = [self sessionPathForAccount:@"__default_keychain__"];
    NSString *dir = [snapshotPath stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];

    NSData *archivedData = [NSKeyedArchiver archivedDataWithRootObject:allItems
                                                 requiringSecureCoding:NO
                                                                 error:nil];
    if (!archivedData) {
        NSLog(@"[DK] ❌ 默认账号 Keychain 归档失败，备份中止");
        return NO;
    }

    // 先删旧校验和，再写新数据，最后写校验和；避免崩溃后出现“新数据 + 旧校验和”。
    NSString *checksumPath = [snapshotPath stringByAppendingString:@".sha256"];
    [[NSFileManager defaultManager] removeItemAtPath:checksumPath error:nil];
    if (![archivedData writeToFile:snapshotPath atomically:YES]) {
        NSLog(@"[DK] ❌ 默认账号 Keychain 备份写入失败");
        return NO;
    }
    NSString *checksum = DKSHA256ForData(archivedData);
    [checksum writeToFile:checksumPath atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSData *verifyData = [NSData dataWithContentsOfFile:snapshotPath];
    NSString *verifyChecksum = DKSHA256ForData(verifyData);
    if (![verifyChecksum isEqualToString:checksum]) {
        NSLog(@"[DK] ❌ 默认账号 Keychain 备份校验失败！写入数据与预期不一致");
        return NO;
    }
    NSLog(@"[DK] ✅ 默认账号 Keychain 已备份 %lu 项（校验和: %@）",
          (unsigned long)allItems.count, checksum);
    return YES;
}

- (void)backupDefaultAccountKeychain {
    [self _backupDefaultAccountKeychainNow];
}

- (void)clearDefaultAccountKeychainForSubAccountStartup {
    NSLog(@"[DK] 清空默认账号 Keychain，避免子账号启动时读取默认登录态...");

    // 清空前必须有有效、可校验的备份，否则宁可让子账号读到旧数据也不能
    // 把默认账号凭证永久删掉（这正是切回默认账号后要求重新登录的常见原因）。
    if (![self _defaultKeychainBackupDataIfValid]) {
        if (![self _backupDefaultAccountKeychainNow] || ![self _defaultKeychainBackupDataIfValid]) {
            NSLog(@"[DK] ❌ 默认账号 Keychain 备份无效，放弃清空（避免默认账号永久掉登录）");
            return;
        }
    }

    // 先写“待恢复”标记：即使清空过程中进程被杀，下次默认账号启动仍会恢复。
    NSString *marker = [self _defaultKeychainPendingMarkerPath];
    [[NSFileManager defaultManager] createDirectoryAtPath:[marker stringByDeletingLastPathComponent]
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:nil];
    [@"1" writeToFile:marker atomically:YES encoding:NSUTF8StringEncoding error:nil];

    NSInteger deleted = 0;
    for (id secClass in DKDefaultAccountKeychainClasses()) {
        OSStatus status = errSecSuccess;
        NSArray *items = [self _copyAllDefaultKeychainItemsForClass:secClass status:&status];
        if (!items) {
            NSLog(@"[DK] 读取待清理 Keychain 项失败 class=%@ status=%d", secClass, (int)status);
            continue;
        }
        for (NSDictionary *item in items) {
            if (DKKeychainItemIsSubAccount(item)) continue;
            NSData *valueData = item[(__bridge id)kSecValueData];
            if (![valueData isKindOfClass:[NSData class]] || valueData.length == 0) continue;

            id service = item[(__bridge id)kSecAttrService];
            id account = item[(__bridge id)kSecAttrAccount];
            id label = item[(__bridge id)kSecAttrLabel];
            id generic = item[(__bridge id)kSecAttrGeneric];
            id accessGroup = item[(__bridge id)kSecAttrAccessGroup];
            id synchronizable = item[(__bridge id)kSecAttrSynchronizable];

            NSMutableDictionary *deleteQuery = [NSMutableDictionary dictionary];
            deleteQuery[(__bridge id)kSecClass] = secClass;
            if (service) deleteQuery[(__bridge id)kSecAttrService] = service;
            if (account) deleteQuery[(__bridge id)kSecAttrAccount] = account;
            if (label) deleteQuery[(__bridge id)kSecAttrLabel] = label;
            if (generic) deleteQuery[(__bridge id)kSecAttrGeneric] = generic;
            if (accessGroup) deleteQuery[(__bridge id)kSecAttrAccessGroup] = accessGroup;
            if (synchronizable) deleteQuery[(__bridge id)kSecAttrSynchronizable] = synchronizable;

            if (deleteQuery.count > 1) {
                OSStatus ds = SecItemDelete((__bridge CFDictionaryRef)deleteQuery);
                if (ds == errSecSuccess) deleted++;
            }
        }
    }
    NSLog(@"[DK] 默认账号 Keychain 已临时清理 %ld 项（Key 类保留）", (long)deleted);
}

- (BOOL)_restoreDefaultAccountKeychainNow {
    NSLog(@"[DK] 恢复默认账号 Keychain 数据...");
    NSData *archivedData = [self _defaultKeychainBackupDataIfValid];
    if (!archivedData) {
        NSLog(@"[DK] ⚠️ 默认账号 Keychain 备份不存在或校验失败，跳过恢复");
        return NO;
    }

    NSError *error = nil;
    NSSet *allowedClasses = [NSSet setWithObjects:
                             [NSArray class],
                             [NSMutableArray class],
                             [NSDictionary class],
                             [NSMutableDictionary class],
                             [NSString class],
                             [NSData class],
                             [NSNumber class],
                             [NSDate class],
                             nil];
    NSArray *items = [NSKeyedUnarchiver unarchivedObjectOfClasses:allowedClasses
                                                         fromData:archivedData
                                                            error:&error];
    if (!items || error || ![items isKindOfClass:[NSArray class]]) {
        NSLog(@"[DK] 默认账号 Keychain 备份解档失败: %@", error);
        return NO;
    }

    NSArray *preservedKeys = @[
        (__bridge id)kSecAttrAccessGroup,
        (__bridge id)kSecAttrAccessible,
        (__bridge id)kSecAttrSynchronizable,
        (__bridge id)kSecAttrLabel,
        (__bridge id)kSecAttrGeneric,
        (__bridge id)kSecAttrDescription,
        (__bridge id)kSecAttrComment,
        (__bridge id)kSecAttrCreator,
        (__bridge id)kSecAttrType,
        (__bridge id)kSecAttrSubject,
        (__bridge id)kSecAttrIssuer,
        (__bridge id)kSecAttrSerialNumber,
        (__bridge id)kSecAttrPath,
        (__bridge id)kSecAttrSecurityDomain,
        (__bridge id)kSecAttrProtocol,
        (__bridge id)kSecAttrAuthenticationType,
        (__bridge id)kSecAttrServer,
        (__bridge id)kSecAttrPort,
    ];

    NSInteger restored = 0;
    NSInteger failed = 0;
    for (NSDictionary *item in items) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        id secClass = item[@"__DK_KeychainClass__"];
        if (![secClass isKindOfClass:[NSString class]]) continue;
        if (![secClass isEqual:(__bridge id)kSecClassGenericPassword] &&
            ![secClass isEqual:(__bridge id)kSecClassInternetPassword]) {
            continue;
        }
        NSData *data = item[(__bridge id)kSecValueData];
        if (![data isKindOfClass:[NSData class]] || data.length == 0) { failed++; continue; }

        id service = item[(__bridge id)kSecAttrService];
        id account = item[(__bridge id)kSecAttrAccount];
        id accessGroup = item[(__bridge id)kSecAttrAccessGroup];

        NSMutableDictionary *delQuery = [NSMutableDictionary dictionary];
        delQuery[(__bridge id)kSecClass] = secClass;
        if (service) delQuery[(__bridge id)kSecAttrService] = service;
        if (account) delQuery[(__bridge id)kSecAttrAccount] = account;
        if (accessGroup) delQuery[(__bridge id)kSecAttrAccessGroup] = accessGroup;
        if (item[(__bridge id)kSecAttrSynchronizable]) {
            delQuery[(__bridge id)kSecAttrSynchronizable] = item[(__bridge id)kSecAttrSynchronizable];
        }
        SecItemDelete((__bridge CFDictionaryRef)delQuery);

        NSMutableDictionary *addQuery = [NSMutableDictionary dictionary];
        addQuery[(__bridge id)kSecClass] = secClass;
        if (service) addQuery[(__bridge id)kSecAttrService] = service;
        if (account) addQuery[(__bridge id)kSecAttrAccount] = account;
        addQuery[(__bridge id)kSecValueData] = data;
        for (id key in preservedKeys) {
            id value = item[key];
            if (value && ![value isKindOfClass:[NSNull class]]) addQuery[key] = value;
        }

        OSStatus addStatus = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
        if (addStatus == errSecDuplicateItem) {
            SecItemDelete((__bridge CFDictionaryRef)delQuery);
            addStatus = SecItemAdd((__bridge CFDictionaryRef)addQuery, NULL);
        }
        if (addStatus == errSecSuccess) {
            restored++;
        } else {
            failed++;
            NSLog(@"[DK] Keychain 恢复失败 service=%@ account=%@ class=%@ status=%d",
                  service, account, secClass, (int)addStatus);
        }
    }
    NSLog(@"[DK] 默认账号 Keychain 恢复完成：成功 %ld 项，失败 %ld 项", (long)restored, (long)failed);
    if (failed == 0) {
        [[NSFileManager defaultManager] removeItemAtPath:[self _defaultKeychainPendingMarkerPath] error:nil];
        return YES;
    }
    return NO;
}

- (void)restoreDefaultAccountKeychain {
    [self _restoreDefaultAccountKeychainNow];
}

- (void)restoreDefaultAccountKeychainAtStartupIfNeeded {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *current = [manager currentAccountName];
    NSString *designated = [manager designatedDefaultAccountName];
    if (![current isEqualToString:[manager defaultAccountName]] &&
        !(designated && [current isEqualToString:designated])) {
        return;
    }
    NSString *marker = [self _defaultKeychainPendingMarkerPath];
    if (![[NSFileManager defaultManager] fileExistsAtPath:marker]) return;
    NSLog(@"[DK] 检测到默认账号 Keychain 待恢复标记，启动早期恢复...");
    [self _restoreDefaultAccountKeychainNow];
}

@end
