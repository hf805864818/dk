#import "DKKeychainHook.h"
#import "DKAccountManager.h"
#import "DKDataIsolation.h"
#import <Security/Security.h>
#import <objc/runtime.h>

// ============================================================
// Keychain Hook
// 为每个账号维护独立的 Keychain 命名空间
// 通过给 service/account 添加前缀实现隔离
// ============================================================

@implementation DKKeychainHook

+ (instancetype)sharedInstance {
    static DKKeychainHook *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[DKKeychainHook alloc] init];
    });
    return instance;
}

- (void)install {
    NSLog(@"[DK] Keychain Hook 已安装");
}

- (void)uninstall {
    NSLog(@"[DK] Keychain Hook 已卸载");
}

@end

// ============================================================
// Keychain 查询参数映射
// ============================================================

NSDictionary* DKRemapKeychainQuery(NSDictionary *query) {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return query;
    }
    NSString *designatedDefault = [manager designatedDefaultAccountName];
    if (designatedDefault && [currentAccount isEqualToString:designatedDefault]) {
        return query;
    }
    
    NSString *prefix = [[DKDataIsolation sharedInstance] keychainServicePrefix];
    if (prefix.length == 0) return query;
    
    NSMutableDictionary *mappedQuery = [query mutableCopy];
    
    // 给 kSecAttrService 添加前缀
    id service = query[(__bridge id)kSecAttrService];
    if (service && [service isKindOfClass:[NSString class]] && ![service hasPrefix:prefix]) {
        mappedQuery[(__bridge id)kSecAttrService] = [prefix stringByAppendingString:service];
    }
    
    // 给 kSecAttrAccount 添加前缀
    id account = query[(__bridge id)kSecAttrAccount];
    if (account && [account isKindOfClass:[NSString class]] && ![account hasPrefix:prefix]) {
        mappedQuery[(__bridge id)kSecAttrAccount] = [prefix stringByAppendingString:account];
    }
    
    // 不修改 kSecAttrAccessGroup。
    // access group 必须匹配应用 entitlement，随意加账号前缀会导致 SecItemAdd/Update 失败，
    // 进而出现 B/C 账号登录态无法持久化的问题。
    
    // 给 kSecAttrLabel 添加前缀（某些 app 使用 label 而非 service）
    id label = query[(__bridge id)kSecAttrLabel];
    if (label && [label isKindOfClass:[NSString class]] && ![label hasPrefix:prefix]) {
        mappedQuery[(__bridge id)kSecAttrLabel] = [prefix stringByAppendingString:label];
    }
    
    // 给 kSecAttrGeneric 添加前缀（某些 app 使用 generic 属性）
    id generic = query[(__bridge id)kSecAttrGeneric];
    if (generic) {
        // kSecAttrGeneric 是 CFDataRef，但这里我们只处理 NSString 和 NSData
        if ([generic isKindOfClass:[NSString class]] && ![generic hasPrefix:prefix]) {
            mappedQuery[(__bridge id)kSecAttrGeneric] = [prefix stringByAppendingString:generic];
        } else if ([generic isKindOfClass:[NSData class]]) {
            NSString *dataStr = [[NSString alloc] initWithData:generic encoding:NSUTF8StringEncoding];
            if (dataStr && ![dataStr hasPrefix:prefix]) {
                NSString *prefixed = [prefix stringByAppendingString:dataStr];
                mappedQuery[(__bridge id)kSecAttrGeneric] = [prefixed dataUsingEncoding:NSUTF8StringEncoding];
            }
        }
    }
    
    return [mappedQuery copy];
}

NSDictionary* DKRemapKeychainAttributes(NSDictionary *attributes) {
    if (!attributes) return attributes;

    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return attributes;
    }
    NSString *designatedDefault = [manager designatedDefaultAccountName];
    if (designatedDefault && [currentAccount isEqualToString:designatedDefault]) {
        return attributes;
    }

    NSString *prefix = [[DKDataIsolation sharedInstance] keychainServicePrefix];
    if (prefix.length == 0) return attributes;

    NSMutableDictionary *mappedAttributes = [attributes mutableCopy];

    id service = attributes[(__bridge id)kSecAttrService];
    if (service && [service isKindOfClass:[NSString class]] && ![service hasPrefix:prefix]) {
        mappedAttributes[(__bridge id)kSecAttrService] = [prefix stringByAppendingString:service];
    }

    id account = attributes[(__bridge id)kSecAttrAccount];
    if (account && [account isKindOfClass:[NSString class]] && ![account hasPrefix:prefix]) {
        mappedAttributes[(__bridge id)kSecAttrAccount] = [prefix stringByAppendingString:account];
    }

    id label = attributes[(__bridge id)kSecAttrLabel];
    if (label && [label isKindOfClass:[NSString class]] && ![label hasPrefix:prefix]) {
        mappedAttributes[(__bridge id)kSecAttrLabel] = [prefix stringByAppendingString:label];
    }

    id generic = attributes[(__bridge id)kSecAttrGeneric];
    if ([generic isKindOfClass:[NSString class]] && ![generic hasPrefix:prefix]) {
        mappedAttributes[(__bridge id)kSecAttrGeneric] = [prefix stringByAppendingString:generic];
    } else if ([generic isKindOfClass:[NSData class]]) {
        NSString *dataStr = [[NSString alloc] initWithData:generic encoding:NSUTF8StringEncoding];
        if (dataStr && ![dataStr hasPrefix:prefix]) {
            NSString *prefixed = [prefix stringByAppendingString:dataStr];
            mappedAttributes[(__bridge id)kSecAttrGeneric] = [prefixed dataUsingEncoding:NSUTF8StringEncoding];
        }
    }

    return [mappedAttributes copy];
}

// 反向映射：去除前缀
NSDictionary* DKUnmapKeychainResult(NSDictionary *result) {
    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];
    
    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        return result;
    }
    NSString *designatedDefault = [manager designatedDefaultAccountName];
    if (designatedDefault && [currentAccount isEqualToString:designatedDefault]) {
        return result;
    }
    
    NSString *prefix = [[DKDataIsolation sharedInstance] keychainServicePrefix];
    if (prefix.length == 0) return result;
    
    NSMutableDictionary *unmappedResult = [result mutableCopy];
    
    id service = result[(__bridge id)kSecAttrService];
    if (service && [service isKindOfClass:[NSString class]] && [service hasPrefix:prefix]) {
        unmappedResult[(__bridge id)kSecAttrService] = [service substringFromIndex:prefix.length];
    }
    
    id account = result[(__bridge id)kSecAttrAccount];
    if (account && [account isKindOfClass:[NSString class]] && [account hasPrefix:prefix]) {
        unmappedResult[(__bridge id)kSecAttrAccount] = [account substringFromIndex:prefix.length];
    }

    // label / generic 在查询和写入时也被加了前缀（用于覆盖只用 label/generic
    // 标识凭证的 SDK），读取时必须对称去掉，否则 FBKeychainItem 等的
    // genericData 会变成 DK_<account>_<原值>，反序列化/校验失败导致登录态丢失。
    id label = result[(__bridge id)kSecAttrLabel];
    if (label && [label isKindOfClass:[NSString class]] && [label hasPrefix:prefix]) {
        unmappedResult[(__bridge id)kSecAttrLabel] = [label substringFromIndex:prefix.length];
    }

    id generic = result[(__bridge id)kSecAttrGeneric];
    if (generic && [generic isKindOfClass:[NSString class]] && [generic hasPrefix:prefix]) {
        unmappedResult[(__bridge id)kSecAttrGeneric] = [generic substringFromIndex:prefix.length];
    } else if (generic && [generic isKindOfClass:[NSData class]]) {
        NSString *genericString = [[NSString alloc] initWithData:generic encoding:NSUTF8StringEncoding];
        if (genericString && [genericString hasPrefix:prefix]) {
            NSString *stripped = [genericString substringFromIndex:prefix.length];
            NSData *strippedData = [stripped dataUsingEncoding:NSUTF8StringEncoding];
            if (strippedData) unmappedResult[(__bridge id)kSecAttrGeneric] = strippedData;
        }
    }

    return [unmappedResult copy];
}

BOOL DKKeychainResultMatchesCurrentAccount(NSDictionary *result) {
    if (![result isKindOfClass:[NSDictionary class]]) return YES;

    DKAccountManager *manager = [DKAccountManager sharedManager];
    NSString *currentAccount = [manager currentAccountName];

    NSArray *keysToCheck = @[
        (__bridge id)kSecAttrService,
        (__bridge id)kSecAttrAccount,
        (__bridge id)kSecAttrLabel
    ];

    NSMutableArray<NSString *> *stringValues = [NSMutableArray array];
    for (id key in keysToCheck) {
        id value = result[key];
        if ([value isKindOfClass:[NSString class]]) {
            [stringValues addObject:value];
        }
    }

    id generic = result[(__bridge id)kSecAttrGeneric];
    if ([generic isKindOfClass:[NSString class]]) {
        [stringValues addObject:generic];
    } else if ([generic isKindOfClass:[NSData class]]) {
        NSString *genericString = [[NSString alloc] initWithData:generic encoding:NSUTF8StringEncoding];
        if (genericString.length > 0) {
            [stringValues addObject:genericString];
        }
    }

    if ([currentAccount isEqualToString:[manager defaultAccountName]]) {
        for (NSString *value in stringValues) {
            if ([value hasPrefix:@"DK_"]) {
                return NO;
            }
        }
        return YES;
    }
    NSString *designatedDefault = [manager designatedDefaultAccountName];
    if (designatedDefault && [currentAccount isEqualToString:designatedDefault]) {
        for (NSString *value in stringValues) {
            if ([value hasPrefix:@"DK_"]) {
                return NO;
            }
        }
        return YES;
    }

    NSString *prefix = [[DKDataIsolation sharedInstance] keychainServicePrefix];
    if (prefix.length == 0) return YES;

    // 非默认账号下，如果结果没有任何可识别归属的字段，不能放行。
    // 否则 SecItemCopyMatching 的宽查询会把默认账号 A 的纯数据凭证返回给 B，
    // 造成“菜单显示 B，但应用仍进入 A 登录态”的问题。
    if (stringValues.count == 0) return NO;

    for (NSString *value in stringValues) {
        if ([value hasPrefix:prefix]) {
            return YES;
        }
    }

    return NO;
}
