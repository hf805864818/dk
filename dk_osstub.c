// Compatibility stub: older toolchains (clang-11) lack compiler-rt ___isOSVersionAtLeast.
// Mach-O does not support aliases, so define each variant separately.
// Mark them weak: Xcode 26 / clang 21 ships a strong definition of
// ___isOSVersionAtLeast in libclang_rt.ios.a, and a non-weak stub causes
// "duplicate symbol '___isOSVersionAtLeast'" at link time (v1.0.121 CI failure).
__attribute__((weak)) int ___isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
__attribute__((weak)) int ____isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
__attribute__((weak)) int __isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
