// SPDX-License-Identifier: MIT
#pragma once

#import <Foundation/Foundation.h>
#import <dlfcn.h>

// Each image resolves its own bootstrap root; never persist this path.
static inline NSString *IWLATPreferencesPath(void) {
#ifdef APELIN_BOOTSTRAP_ROOTHIDE
    static const char anchor = 0;
    Dl_info info;
    if (dladdr(&anchor, &info) == 0 || !info.dli_fname) return nil;
    NSArray<NSString *> *parts = [@(info.dli_fname) componentsSeparatedByString:@"/"];
    NSString *root = nil;
    for (NSUInteger i = 0; i < parts.count; i++) {
        if ([parts[i] hasPrefix:@".jbroot-"]) {
            root = [[parts subarrayWithRange:NSMakeRange(0, i + 1)] componentsJoinedByString:@"/"];
            break;
        }
    }
    if (!root) return nil;
#else
    NSString *root = @"/var/jb";
#endif
    return [root stringByAppendingPathComponent:@"var/mobile/Library/Preferences/" APELIN_PACKAGE_ID ".plist"];
}

#define IWLATChangedNotification APELIN_PACKAGE_ID "/changed"
#define IWLATEnabledKey @"enabled"
#define IWLATStatusBarConfirmKey @"confirmScrollToTop"
#define IWLATLegacyStatusBarModeKey @"statusBarTap"
#define IWLATModeKey @"mode"
#define IWLATWhitelistKey @"whitelist"
#define IWLATBlacklistKey @"blacklist"
#define IWLATAllMode @"all"
#define IWLATSpringBoardID @"com.apple.springboard"

static inline NSDictionary *IWLATReadPreferences(void) {
    NSString *path = IWLATPreferencesPath();
    if (!path) return @{};
    return [NSDictionary dictionaryWithContentsOfFile:path] ?: @{};
}

static inline NSDictionary *IWLATAppList(NSDictionary *prefs, NSString *key) {
    id list = prefs[key];
    return [list isKindOfClass:NSDictionary.class] ? list : @{};
}

static inline BOOL IWLATAppliesToApp(NSDictionary *prefs, NSString *bundleID) {
    id enabled = prefs[IWLATEnabledKey];
    if ([enabled isKindOfClass:NSNumber.class] && ![enabled boolValue]) return NO;

    id mode = prefs[IWLATModeKey];
    BOOL whitelist = [IWLATWhitelistKey isEqual:mode];
    if (!whitelist && ![IWLATBlacklistKey isEqual:mode]) return YES;

    NSDictionary *list = IWLATAppList(prefs, whitelist ? IWLATWhitelistKey : IWLATBlacklistKey);
    id selected = bundleID.length ? list[bundleID] : nil;
    BOOL listed = [selected isKindOfClass:NSNumber.class] && [selected boolValue];
    return whitelist ? listed : !listed;
}

// Preserve an explicit choice from 0.0.6 until the original switch is changed.
static inline BOOL IWLATStatusBarConfirmationEnabled(NSDictionary *prefs) {
    id mode = prefs[IWLATLegacyStatusBarModeKey];
    if ([@"confirm" isEqual:mode]) return YES;
    if ([@"block" isEqual:mode]) return NO;
    id confirm = prefs[IWLATStatusBarConfirmKey];
    return [confirm isKindOfClass:NSNumber.class] && [confirm boolValue];
}

typedef NS_ENUM(NSInteger, IWLATTapPolicy) {
    IWLATTapPolicyAllow,
    IWLATTapPolicyBlock,
    IWLATTapPolicyConfirm,
};

static inline IWLATTapPolicy IWLATPolicyForApp(NSDictionary *prefs, NSString *bundleID) {
    if (!IWLATAppliesToApp(prefs, bundleID)) return IWLATTapPolicyAllow;
    return IWLATStatusBarConfirmationEnabled(prefs) ? IWLATTapPolicyConfirm : IWLATTapPolicyBlock;
}
