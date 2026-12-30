# Changelog

## [﻿1.0.128] - 2026-12-30

- 2bbcab7 v1.0.127: 关闭 Token 捕获横幅通知与剪贴板自动覆盖（默认全关），新增 plist 开关
- 292cf44 v1.0.127: 关闭 Token 捕获横幅通知与剪贴板自动覆盖（默认全关），新增 plist 开关
- c46f9b3 v1.0.127: 关闭 Token 捕获横幅通知与剪贴板自动覆盖（默认全关），新增 plist 开关
- 817a66f v1.0.127: 关闭 Token 捕获横幅通知与剪贴板自动覆盖（默认全关），新增 plist 开关


## [1.0.124] - 2026-12-28

- 18c19bd fix(muse): add readiness gate and main-thread UI marshaling to token capture
- 6d26c6f fix(muse): scope fallback key to Hatch process and move rescan scan off main thread
- 15b417a fix(muse): remove duplicated CFPreferences guard introduced during crash fix
- baedf0a fix(muse): prevent startup crash in token capture by adding exception guards and reducing scan frequency


## [1.0.123] - 2026-12-28

- 77944c0 fix(muse): only scan keychain items belonging to current account
- e502208 feat(muse): capture Muse/Hatch API key and add copy button in Token viewer


## [1.0.122] - 2026-12-27

- dada7ee ci: use Intel macOS runner to avoid arm64 queue
- 1302027 fix(muse): isolate App Group/suite/keychain and preserve login state on account switch; fix weak osstub
- d571ef0 v1.0.121: Token auto-capture (Cookie/localStorage/network/defaults) + dual copy buttons + com.xiaohuanxiong.office injection


## [1.0.116] - 2026-08-14

- a631498 fix: 修复编译错误
- e0b54d1 fix: 修复启动闪退问题


## [1.0.115] - 2026-08-14

- bad8465 fix: 修复编译错误，移除未定义的常量引用
- b4668a7 fix: 修复类名探测失败问题，增加运行时枚举能力


## [1.0.114] - 2026-08-14

- 61b845a feat: 添加清空Work/Code任务功能


## [1.0.113] - 2026-08-10

- 7907883 fix: 修复 MonkeyCode OAuth 登录后 cookie 被延迟清理覆盖


## [1.0.112] - 2026-08-10

- fix: 修复 MonkeyCode 子账号 OAuth 登录后「登录失败」— WKWebView cookie 清理被三重延迟（双重 dispatch_async），导致清理在 OAuth 流程设置 cookie 后才执行，把 OAuth cookie 清掉
- fix: 将 WKWebView 数据清理从第四步的 dispatch_async 移至 %ctor 第 3.5 步，确保清理在应用 UI 加载前触发
- fix: 移除初始化代码中冗余的 WKWebView 清理，避免二次清理覆盖 OAuth cookie


## [1.0.111] - 2026-08-10

- 7f0d99c fix: 修复 MonkeyCode 多开子账号登录失败


## [1.0.110] - 2026-08-10

- fix: 修复 MonkeyCode 多开子账号登录失败 — NSURLSessionConfiguration Hook 注入了 __DK_ 前缀内部元数据键作为非法 HTTP 头，导致请求损坏
- feat: 新增 DKFilterAuthHeadersForHTTP 过滤函数，移除内部元数据键和非 NSString/NSData 值
- fix: MonkeyCode (React Native) 完全跳过 HTTPAdditionalHeaders 注入，RN 在 JS 层管理 auth token


## [1.0.109] - 2026-08-07

- b7c7f3e fix: 修复编译错误 - 合并重复的 UIApplication hook
- 9e156ac fix: 限制 WKWebView 和 APNs Hook 仅对 MonkeyCode 生效
- 2d1c0ee fix: 添加 WKWebView cookie 隔离和 APNs deviceToken 隔离


## [1.0.108] - 2026-08-07

- 2702819 feat: 适配 MonkeyCode 多开账号支持


## [1.0.107] - 2026-08-01

- f9fb9e8 feat: 新增账号置顶功能 — 长按账号后可置顶到默认账号下方


## [1.0.106] - 2026-07-26

- 58775d5 fix: 重命名后立即刷新菜单，避免显示过期列表


## [1.0.105] - 2026-07-26

- cf84364 fix: 修复重命名账号后菜单同时显示新旧名称 — 交叉校验持久化列表自动清理残留目录


## [1.0.104] - 2026-07-26

- fix: 修复重命名账号后菜单同时显示新旧名称 — refreshAccountList 交叉校验持久化列表，自动清理残留目录

## [1.0.103] - 2026-07-26

- fix: dyld_get_image_name 在新版SDK已移除，改用 dlsym 动态获取

## [1.0.102] - 2026-07-26

- feat: 新增 5 个防封号关键 Hook — HasInstallJailbreakPlugin: / getJailbreakSuspiciousModules / BypassFileCheckB: / CheckAllVersion / _bypassWCFace
- docs: 修正 DKWeChatAntiDetect.h 注释（fishhook → MSHookFunction）

## [1.0.100] - 2026-07-25

- 6864a54 fix: 修复切换默认账号无响应问题 (v1.0.99)