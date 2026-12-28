// DKPlatformCompat.m — 兼容条目
//
// clang 18 会把 @available(...) 降级成对 ___isPlatformVersionAtLeast 的调用，
// 该符号在 Xcode 工具链里由 compiler-rt 提供；用 Linux clang-18 + ld64.lld
// 交叉编译时没有对应的 compiler-rt，这里补一个语义等价的实现，
// 参数与 clang 生成的调用一致：(platform, major, minor, subminor)，platform 2 = iOS。

#import <Foundation/Foundation.h>

int __isPlatformVersionAtLeast(unsigned platform, unsigned major, unsigned minor, unsigned subminor) {
    (void)platform;
    NSOperatingSystemVersion v = [[NSProcessInfo processInfo] operatingSystemVersion];
    unsigned vmaj = (unsigned)v.majorVersion;
    unsigned vmin = (unsigned)v.minorVersion;
    unsigned vpat = (unsigned)v.patchVersion;
    if (vmaj != major) return vmaj > major;
    if (vmin != minor) return vmin > minor;
    return vpat >= subminor;
}
