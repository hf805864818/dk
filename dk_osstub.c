// Compatibility stub: toolchain clang-11 lacks compiler-rt ___isOSVersionAtLeast.
// Mach-O does not support aliases, so define each variant separately.
int ___isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
int ____isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
int __isOSVersionAtLeast(unsigned int major, unsigned int minor, unsigned int patch) {
    (void)major; (void)minor; (void)patch;
    return 1;
}
