// DKTokenCapture.h — 登录后自动捕获 Access/Refresh Token
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface DKTokenCapture : NSObject

+ (instancetype)sharedInstance;

/// 在 %ctor 中调用；根据 dk.plist 的 EnableTokenCapture 决定是否启用
- (void)setup;

/// 最近一次捕获到的 token 字典（access_token / refresh_token / 其他命中键）
+ (NSDictionary<NSString *, NSString *> *)latestTokens;

/// 手动把 latestTokens 写入 UIPasteboard（格式：key=value 换行分隔）
+ (void)copyLatestTokensToPasteboard;

/// 立即重扫 UserDefaults / WebView（菜单“刷新”用）
+ (void)rescanNow;

/// 外部（Keychain / Defaults hook 等）命中 token 时调用
/// source: "network-header" / "network-body" / "defaults" / "keychain" / "webview"
+ (void)reportTokens:(NSDictionary<NSString *, NSString *> *)tokens
              source:(NSString *)source;

@end

NS_ASSUME_NONNULL_END
