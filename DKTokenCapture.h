// DKTokenCapture.h — 登录后自动捕获 Access/Refresh Token
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DKTokenCapture : NSObject

+ (instancetype)sharedInstance;

/// 在 %ctor 中调用；根据 dk.plist 的 EnableTokenCapture 决定是否启用
- (void)setup;

/// 最近一次捕获到的 token 字典（access_token / refresh_token / 其他命中键）
+ (NSDictionary<NSString *, NSString *> *)latestTokens;

/// 返回最适合作为 Muse API Key 的已捕获值（优先 hch_session_abra_token / abraToken / muse-...）
+ (nullable NSString *)museAPIKey;

/// 手动把 latestTokens 写入 UIPasteboard（格式：key=value 换行分隔）
+ (void)copyLatestTokensToPasteboard;

/// 立即重扫 UserDefaults / WebView（菜单“刷新”用）
+ (void)rescanNow;

/// 外部（Keychain / Defaults hook 等）命中 token 时调用
/// source: "network-header" / "network-body" / "defaults" / "keychain" / "webview"
+ (void)reportTokens:(NSDictionary<NSString *, NSString *> *)tokens
              source:(NSString *)source;

/// 从 Keychain 查询/写入字典中挖掘 Muse token（由 Tweak.x 的 SecItem hook 调用）
void DKTokenCaptureInspectKeychainResult(id result, NSDictionary *query, NSString *source);

/// 开关定时 Muse 扫描（菜单“设置”里可切换；默认开启）。
extern BOOL DKMuseScanEnabled;
/// 立即启动一次 Muse 扫描（菜单“刷新”用）。
void DKTokenCaptureScanMuse(void);

/// 单个键值命中 Muse/Hatch token 时立即上报（UserDefaults / CFPreferences hook 调用）
void DKTokenCaptureReportKeyValue(NSString *key, id value, NSString *source);

/// 开关定时 Muse 扫描（菜单“设置”里可切换）。
// 注意：在 .h 里声明为 C 函数，Tweak.x 通过 [DKTokenCapture DKToggleMuseScan:YES] 调用
extern void DKToggleMuseScan(BOOL enable);

@end

NS_ASSUME_NONNULL_END
