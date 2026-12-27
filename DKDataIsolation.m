#import "DKDataIsolation.h"
#import "DKAccountManager.h"

static NSString *DKAppGroupRelativePath(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return nil;
    NSRange marker = [path rangeOfString:@"/Containers/Shared/AppGroup/"];
    if (marker.location == NSNotFound) return nil;

    NSString *tail = [path substringFromIndex:NSMaxRange(marker)];
    if (tail.length == 0) return nil;

    NSArray<NSString *> *parts = [tail componentsSeparatedByString:@"/"];
    NSString *containerUUID = parts.firstObject;
    if (containerUUID.length == 0) return nil;

    if (parts.count <= 1) return containerUUID;
    NSArray<NSString *> *rest = [parts subarrayWithRange:NSMakeRange(1, parts.count - 1)];
    NSString *relative = [rest componentsJoinedByString:@"/"];
    return relative.length > 0 ? [containerUUID stringByAppendingPathComponent:relative] : containerUUID;
}

BOOL DKIsDKInternalDefaultsPath(NSString *path) {
    if (![path isKindOfClass:[NSString class]] || path.length == 0) return NO;
    NSString *home = NSHomeDirectory();
    if (![home isKindOfClass:[NSString class]] || ![path hasPrefix:home]) return NO;

    NSString *relative = [path substringFromIndex:home.length];
    if (![relative hasPrefix:@"/Library/Preferences/"]) return NO;

    NSString *name = relative.lastPathComponent;
    NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier] ?: @"";
    NSString *expected = [NSString stringWithFormat:@"dk_%@.plist", bundleID];
    return [name isEqualToString:expected];
}

@implementation DKDataIsolation

+ (instancetype)sharedInstance {
    static DKDataIsolation *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[DKDataIsolation alloc] init];
    });
    return instance;
}

- (void)setup {
    // 数据隔离由各个 Hook 模块独立实现
    // 此方法在账号切换时调用，用于刷新隔离状态
    NSString *currentAccount = [[DKAccountManager sharedManager] currentAccountName];
    NSLog(@"[DK] 数据隔离已激活，当前账号: %@", currentAccount);
}

- (NSString *)_ensureParentDirectoryForPath:(NSString *)mappedPath {
    if (mappedPath.length == 0) return mappedPath;
    NSString *parentDir = [mappedPath stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:parentDir]) {
        [fm createDirectoryAtPath:parentDir
      withIntermediateDirectories:YES
                       attributes:@{NSFileProtectionKey: NSFileProtectionNone}
                            error:nil];
    }
    return mappedPath;
}

- (NSString *)mappedPathForOriginalPath:(NSString *)originalPath {
    if (!originalPath) return nil;

    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    // 默认账号不映射
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return originalPath;
    }
    // 指定默认账号也不映射
    NSString *designatedDefault = [manager designatedDefaultAccountName];
    if (designatedDefault && [currentAccount isEqualToString:designatedDefault]) {
        return originalPath;
    }
    
    NSString *homePath = NSHomeDirectory();
    NSString *accountDataPath = [manager dataPathForAccount:currentAccount];

    // App Group 共享容器（group.com.facebook.hatch 等）不在 NSHomeDirectory 下，
    // 旧逻辑不会重定向，导致子账号登录时直接改写默认账号的共享容器数据。
    // 将 .../Containers/Shared/AppGroup/<UUID>/... 映射到当前账号自己的目录。
    NSString *appGroupRelative = DKAppGroupRelativePath(originalPath);
    if (appGroupRelative.length > 0) {
        NSString *mappedPath = [[accountDataPath stringByAppendingPathComponent:@"SharedAppGroup"]
                                stringByAppendingPathComponent:appGroupRelative];
        return [self _ensureParentDirectoryForPath:mappedPath];
    }
    
    // 如果路径在沙盒内，映射到账号数据目录
    if ([originalPath hasPrefix:homePath]) {
        NSString *relativePath = [originalPath substringFromIndex:homePath.length];

        // 隔离 UserDefaults 的 dk_<bundleID>.plist 必须始终走原始路径，
        // 由 DKUserDefaultsHook / DKAppDataManager 自行维护，不能被通用文件映射改写到账号目录。
        if (DKIsDKInternalDefaultsPath(originalPath)) {
            return originalPath;
        }
        
        // 排除 DK 自身的数据目录
        if ([relativePath hasPrefix:@"/Documents/DKAccounts"]) {
            return originalPath;
        }
        
        // 排除 tmp/ 和 Caches/ 目录 — 临时文件/缓存目录
        // 这些目录用于文件分享（UIActivity）、上传预览、系统缓存等，
        // 系统框架（NSItemProvider、NSFileCoordinator）可能绕过 Hook，
        // 若文件在隔离目录中，分享/上传时会因找不到文件而崩溃。
        // tmp/ 和 Caches/ 是临时/可清除数据，无需账号隔离。
        if ([relativePath hasPrefix:@"/tmp/"] || [relativePath isEqualToString:@"/tmp"]) {
            return originalPath;
        }
        if ([relativePath hasPrefix:@"/Library/Caches/"] || [relativePath isEqualToString:@"/Library/Caches"]) {
            return originalPath;
        }
        
        NSString *mappedPath = [accountDataPath stringByAppendingPathComponent:relativePath];
        return [self _ensureParentDirectoryForPath:mappedPath];
    }
    
    return originalPath;
}

- (NSString *)userDefaultsFileForSuiteName:(NSString *)suiteName {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return nil; // 使用默认路径
    }
    
    NSString *accountPath = [manager dataPathForAccount:currentAccount];
    return [accountPath stringByAppendingPathComponent:
            [NSString stringWithFormat:@"Library/Preferences/%@.plist", suiteName ?: @"dk_defaults"]];
}

- (NSString *)keychainAccessGroupForOriginalGroup:(NSString *)originalGroup {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return originalGroup;
    }
    
    // 为每个账号创建独立的 keychain access group
    return [NSString stringWithFormat:@"%@.dk.%@", originalGroup ?: @"com.dk", currentAccount];
}

- (NSString *)keychainServicePrefix {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return @"";
    }
    
    return [NSString stringWithFormat:@"DK_%@_", currentAccount];
}

@end
