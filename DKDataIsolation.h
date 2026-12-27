#import <Foundation/Foundation.h>

// ============================================================
// DKDataIsolation - 数据隔离核心
// 通过 Hook 系统 API 实现每个账号的数据完全隔离
// ============================================================

@interface DKDataIsolation : NSObject

+ (instancetype)sharedInstance;

/// 判断路径是否为 DK 子账号隔离 UserDefaults 的底层 plist
/// 该文件必须始终通过原始沙盒路径访问，不能被文件 Hook 改写到账号目录，
/// 否则“存在性检查”会看账号目录，而 NSDictionary 读写会看原始沙盒，导致默认值丢失。
BOOL DKIsDKInternalDefaultsPath(NSString *path);

/// 初始化数据隔离 Hook
- (void)setup;

/// 获取当前账号的沙盒路径映射
- (NSString *)mappedPathForOriginalPath:(NSString *)originalPath;

/// 获取当前账号的 UserDefaults 文件名
- (NSString *)userDefaultsFileForSuiteName:(NSString *)suiteName;

/// 获取当前账号的 Keychain 访问组
- (NSString *)keychainAccessGroupForOriginalGroup:(NSString *)originalGroup;

/// 获取当前账号的 Keychain 服务名前缀
- (NSString *)keychainServicePrefix;

@end
