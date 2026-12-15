#import "CredentialStore.h"

NSString *const kCredentialKeyUsername = @"username";
NSString *const kCredentialKeyPassword = @"password";
NSString *const kCredentialKeyAPIKey = @"apiKey";
NSString *const kCredentialKeyAPISecret = @"apiSecret";
NSString *const kCredentialKeyToken = @"token";
NSString *const kCredentialKeyEnabled = @"enabled";
NSString *const kCredentialKeyScrobbleAfter = @"scrobbleAfter";
NSString *const kCredentialKeyEnabledApps = @"enabledApplications";
NSString *const kCredentialKeyNotificationsEnabled = @"notificationsEnabled";
NSString *const kCredentialKeyMetadataFilterEnabled = @"metadataFilterEnabled";
NSString *const kCredentialKeyScrobbleOnStartup = @"scrobbleOnStartup";

@implementation CredentialStore {
    NSUserDefaults *_cachedDefaults;
}

+ (instancetype)sharedStore {
    static CredentialStore *sharedStore = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        sharedStore = [[CredentialStore alloc] init];
    });
    return sharedStore;
}

- (BOOL)setKeychainValue:(NSString *)value forKey:(NSString *)key {
    if (!value || !key) return NO;
    [self deleteKeychainValueForKey:key];

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: key,
        (__bridge id)kSecAttrService: BUNDLE_ID,
        (__bridge id)kSecValueData: [value dataUsingEncoding:NSUTF8StringEncoding],
#if TARGET_OS_OSX
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleWhenUnlocked,
#else
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlock,
#endif
    };

    OSStatus status = SecItemAdd((__bridge CFDictionaryRef)query, NULL);
    if (status != errSecSuccess) {
        NSLog(@"[Scrubble] Failed to save %@ to keychain: %d", key, (int)status);
        return NO;
    }
    return YES;
}

- (NSString *)keychainValueForKey:(NSString *)key {
    if (!key) return nil;

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: key,
        (__bridge id)kSecAttrService: BUNDLE_ID,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };

    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);

    if (status == errSecSuccess && result != NULL) {
        return [[NSString alloc] initWithData:(__bridge_transfer NSData *)result encoding:NSUTF8StringEncoding];
    }

    if (status != errSecItemNotFound) {
        NSLog(@"[Scrubble] Keychain read failed for %@: %d", key, (int)status);
    }

    return nil;
}

- (BOOL)deleteKeychainValueForKey:(NSString *)key {
    if (!key) return NO;

    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: key,
        (__bridge id)kSecAttrService: BUNDLE_ID,
    };

    OSStatus status = SecItemDelete((__bridge CFDictionaryRef)query);
    return (status == errSecSuccess || status == errSecItemNotFound);
}

- (NSUserDefaults *)preferencesStore {
    if (!_cachedDefaults) {
        _cachedDefaults = [[NSUserDefaults alloc] initWithSuiteName:PREFS_BUNDLE_ID];
    }
    return _cachedDefaults;
}

- (void)setPreferenceValue:(id)value forKey:(NSString *)key {
    [[self preferencesStore] setObject:value forKey:key];
    [[self preferencesStore] synchronize];
}

- (id)preferenceValueForKey:(NSString *)key {
    return [[self preferencesStore] objectForKey:key];
}

#if TARGET_OS_OSX
- (NSString *)migratedPreferenceForKey:(NSString *)key {
    NSString *value = [self preferenceValueForKey:key];
    if (value) return value;

    static NSMutableSet *tried;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ tried = [NSMutableSet new]; });
    @synchronized (tried) {
        if ([tried containsObject:key]) return nil;
        [tried addObject:key];
    }

    value = [self keychainValueForKey:key];
    if (value) {
        [self setPreferenceValue:value forKey:key];
        [self deleteKeychainValueForKey:key];
    }
    return value;
}
#endif

- (void)setUsername:(NSString *)username {
    [self setPreferenceValue:username forKey:kCredentialKeyUsername];
}

- (NSString *)username {
#if TARGET_OS_OSX
    return [self migratedPreferenceForKey:kCredentialKeyUsername];
#else
    return [self preferenceValueForKey:kCredentialKeyUsername];
#endif
}

- (BOOL)hasPassword {
#if TARGET_OS_OSX
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrAccount: kCredentialKeyPassword,
        (__bridge id)kSecAttrService: BUNDLE_ID,
        (__bridge id)kSecReturnAttributes: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus status = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (result) CFRelease(result);
    return status == errSecSuccess;
#else
    return [[self preferenceValueForKey:kCredentialKeyPassword] length] > 0;
#endif
}

- (void)setPassword:(NSString *)password {
#if TARGET_OS_OSX
    if (password.length == 0) {
        [self deleteKeychainValueForKey:kCredentialKeyPassword];
    } else {
        [self setKeychainValue:password forKey:kCredentialKeyPassword];
    }
#else
    [self setPreferenceValue:password forKey:kCredentialKeyPassword];
#endif
}

- (NSString *)password {
#if TARGET_OS_OSX
    return [self keychainValueForKey:kCredentialKeyPassword];
#else
    return [self preferenceValueForKey:kCredentialKeyPassword];
#endif
}

- (void)setAPIKey:(NSString *)apiKey {
    [self setPreferenceValue:apiKey forKey:kCredentialKeyAPIKey];
}

- (NSString *)apiKey {
#if TARGET_OS_OSX
    return [self migratedPreferenceForKey:kCredentialKeyAPIKey];
#else
    return [self preferenceValueForKey:kCredentialKeyAPIKey];
#endif
}

- (void)setAPISecret:(NSString *)apiSecret {
    [self setPreferenceValue:apiSecret forKey:kCredentialKeyAPISecret];
}

- (NSString *)apiSecret {
#if TARGET_OS_OSX
    return [self migratedPreferenceForKey:kCredentialKeyAPISecret];
#else
    return [self preferenceValueForKey:kCredentialKeyAPISecret];
#endif
}

- (void)setToken:(NSString *)token {
#if TARGET_OS_OSX
    [self setPreferenceValue:token forKey:kCredentialKeyToken];
#else
    [self setKeychainValue:token forKey:kCredentialKeyToken];
#endif
}

- (NSString *)token {
#if TARGET_OS_OSX
    return [self migratedPreferenceForKey:kCredentialKeyToken];
#else
    return [self keychainValueForKey:kCredentialKeyToken];
#endif
}

- (void)deleteToken {
#if TARGET_OS_OSX
    [self setPreferenceValue:nil forKey:kCredentialKeyToken];
#endif
    [self deleteKeychainValueForKey:kCredentialKeyToken];
}

- (void)setEnabled:(BOOL)enabled {
    [self setPreferenceValue:@(enabled) forKey:kCredentialKeyEnabled];
}

- (BOOL)isEnabled {
    id value = [self preferenceValueForKey:kCredentialKeyEnabled];
    return value ? [value boolValue] : YES;
}

- (void)setScrobbleAfter:(float)percentage {
    [self setPreferenceValue:@(percentage) forKey:kCredentialKeyScrobbleAfter];
}

- (float)scrobbleAfter {
    id value = [self preferenceValueForKey:kCredentialKeyScrobbleAfter];
    return value ? [value floatValue] : 0.7f;
}

- (void)setEnabledApps:(NSArray<NSString *> *)apps {
    [self setPreferenceValue:apps forKey:kCredentialKeyEnabledApps];
}

- (NSArray<NSString *> *)enabledApps {
    return [self preferenceValueForKey:kCredentialKeyEnabledApps];
}

- (void)setNotificationsEnabled:(BOOL)enabled {
    [self setPreferenceValue:@(enabled) forKey:kCredentialKeyNotificationsEnabled];
}

- (BOOL)isNotificationsEnabled {
    id value = [self preferenceValueForKey:kCredentialKeyNotificationsEnabled];
    return value ? [value boolValue] : YES;
}

- (void)setMetadataFilterEnabled:(BOOL)enabled {
    [self setPreferenceValue:@(enabled) forKey:kCredentialKeyMetadataFilterEnabled];
}

- (BOOL)isMetadataFilterEnabled {
    id value = [self preferenceValueForKey:kCredentialKeyMetadataFilterEnabled];
    return value ? [value boolValue] : YES;
}

- (void)setScrobbleOnStartup:(BOOL)enabled {
    [self setPreferenceValue:@(enabled) forKey:kCredentialKeyScrobbleOnStartup];
}

- (BOOL)isScrobbleOnStartup {
    id value = [self preferenceValueForKey:kCredentialKeyScrobbleOnStartup];
    return value ? [value boolValue] : NO;
}

@end
