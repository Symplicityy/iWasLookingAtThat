// SPDX-License-Identifier: MIT
#import <Preferences/PSListController.h>
#import <notify.h>
#import <objc/runtime.h>
#import "IWLATPreferences.h"

@protocol IWLATApplicationWorkspace <NSObject>
+ (id<IWLATApplicationWorkspace>)defaultWorkspace;
- (NSArray *)allApplications;
@end

@protocol IWLATApplicationProxy <NSObject>
- (NSString *)applicationIdentifier;
- (NSString *)localizedName;
- (NSString *)applicationType;
- (NSArray *)appTags;
@end

@interface IWLATPreferencesController : PSListController
- (BOOL)iwlat_savePreferences:(NSDictionary *)prefs;
@end

@implementation IWLATPreferencesController
- (BOOL)iwlat_savePreferences:(NSDictionary *)prefs {
    NSString *path = IWLATPreferencesPath();
    NSError *error = nil;
    NSData *data = [NSPropertyListSerialization dataWithPropertyList:prefs
                                                               format:NSPropertyListBinaryFormat_v1_0
                                                              options:0 error:&error];
    if (path && data && [data writeToFile:path options:NSDataWritingAtomic error:&error]) {
        notify_post(IWLATChangedNotification);
        return YES;
    }
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Couldn’t Save Settings"
        message:error.localizedDescription ?: @"The jailbreak preferences file is unavailable."
        preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
    return NO;
}
@end

@interface IWLATRootListController : IWLATPreferencesController
@end

@implementation IWLATRootListController
- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

- (id)readPreferenceValue:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) return [super readPreferenceValue:specifier];
    NSDictionary *prefs = IWLATReadPreferences();
    if ([IWLATStatusBarConfirmKey isEqual:key]) {
        return @(IWLATStatusBarConfirmationEnabled(prefs));
    }
    return prefs[key] ?: [specifier propertyForKey:@"default"];
}

- (void)setPreferenceValue:(id)value specifier:(PSSpecifier *)specifier {
    NSString *key = [specifier propertyForKey:@"key"];
    if (!key) {
        [super setPreferenceValue:value specifier:specifier];
        return;
    }
    NSMutableDictionary *prefs = [IWLATReadPreferences() mutableCopy];
    prefs[key] = value;
    if ([IWLATStatusBarConfirmKey isEqual:key]) [prefs removeObjectForKey:IWLATLegacyStatusBarModeKey];
    if (![self iwlat_savePreferences:prefs]) [self reloadSpecifier:specifier];
}
@end

@interface IWLATAppListController : IWLATPreferencesController
- (NSString *)iwlat_listKey;
- (NSString *)iwlat_listTitle;
@end

@implementation IWLATAppListController
- (NSString *)iwlat_listKey { return IWLATWhitelistKey; }
- (NSString *)iwlat_listTitle { return @"Whitelist Apps"; }

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = [self iwlat_listTitle];
}

- (PSSpecifier *)iwlat_appRowWithName:(NSString *)name bundleID:(NSString *)bundleID {
    PSSpecifier *row = [PSSpecifier preferenceSpecifierNamed:name target:self
        set:@selector(iwlat_setSelection:specifier:) get:@selector(iwlat_readSelection:)
        detail:Nil cell:PSSwitchCell edit:Nil];
    [row setProperty:bundleID forKey:@"iwlatBundleID"];
    row.identifier = bundleID;
    return row;
}

- (NSArray *)specifiers {
    if (_specifiers) return _specifiers;
    NSString *listKey = [self iwlat_listKey];
    BOOL whitelist = [listKey isEqualToString:IWLATWhitelistKey];
    NSMutableArray *rows = [NSMutableArray array];
    PSSpecifier *systemGroup = [PSSpecifier groupSpecifierWithName:@"System UI"];
    [systemGroup setProperty:(whitelist ? @"Only selected items use the tweak in Whitelist mode." :
        @"Selected items keep the standard scroll-to-top gesture in Blacklist mode.") forKey:@"footerText"];
    [rows addObject:systemGroup];
    [rows addObject:[self iwlat_appRowWithName:@"SpringBoard" bundleID:IWLATSpringBoardID]];

    Class<IWLATApplicationWorkspace> workspaceClass = objc_lookUpClass("LSApplicationWorkspace");
    id<IWLATApplicationWorkspace> workspace = [workspaceClass respondsToSelector:@selector(defaultWorkspace)]
        ? [workspaceClass defaultWorkspace] : nil;
    NSArray *apps = [workspace respondsToSelector:@selector(allApplications)] ? [workspace allApplications] : nil;
    NSMutableDictionary<NSString *, NSString *> *appNames = [NSMutableDictionary dictionary];
    for (id<IWLATApplicationProxy> app in apps) {
        if (![app respondsToSelector:@selector(applicationIdentifier)] ||
            ![app respondsToSelector:@selector(applicationType)]) continue;
        NSString *type = app.applicationType;
        if (![type isEqualToString:@"User"] && ![type isEqualToString:@"System"]) continue;
        if ([app respondsToSelector:@selector(appTags)] && [app.appTags containsObject:@"hidden"]) continue;
        NSString *bundleID = app.applicationIdentifier;
        if (!bundleID.length || [bundleID isEqualToString:IWLATSpringBoardID]) continue;
        NSString *name = [app respondsToSelector:@selector(localizedName)] ? app.localizedName : nil;
        appNames[bundleID] = name.length ? name : bundleID;
    }

    // Keep previously selected apps removable even after they are uninstalled.
    for (NSString *bundleID in IWLATAppList(IWLATReadPreferences(), listKey)) {
        if (!appNames[bundleID] && ![bundleID isEqualToString:IWLATSpringBoardID]) {
            appNames[bundleID] = bundleID;
        }
    }
    PSSpecifier *appGroup = [PSSpecifier groupSpecifierWithName:@"Apps"];
    if (!apps.count) [appGroup setProperty:@"The installed app list is unavailable." forKey:@"footerText"];
    [rows addObject:appGroup];
    NSArray *bundleIDs = [appNames keysSortedByValueUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        return [a localizedStandardCompare:b];
    }];
    for (NSString *bundleID in bundleIDs) {
        [rows addObject:[self iwlat_appRowWithName:appNames[bundleID] bundleID:bundleID]];
    }
    _specifiers = rows;
    return _specifiers;
}

- (id)iwlat_readSelection:(PSSpecifier *)specifier {
    NSDictionary *list = IWLATAppList(IWLATReadPreferences(), [self iwlat_listKey]);
    return list[[specifier propertyForKey:@"iwlatBundleID"]] ?: @NO;
}

- (void)iwlat_setSelection:(id)value specifier:(PSSpecifier *)specifier {
    NSString *bundleID = [specifier propertyForKey:@"iwlatBundleID"];
    NSString *listKey = [self iwlat_listKey];
    NSMutableDictionary *prefs = [IWLATReadPreferences() mutableCopy];
    NSMutableDictionary *list = [IWLATAppList(prefs, listKey) mutableCopy];
    if ([value boolValue]) list[bundleID] = @YES;
    else [list removeObjectForKey:bundleID];
    prefs[listKey] = list;
    if (![self iwlat_savePreferences:prefs]) [self reloadSpecifier:specifier];
}
@end

@interface IWLATWhitelistController : IWLATAppListController
@end
@implementation IWLATWhitelistController
@end

@interface IWLATBlacklistController : IWLATAppListController
@end
@implementation IWLATBlacklistController
- (NSString *)iwlat_listKey { return IWLATBlacklistKey; }
- (NSString *)iwlat_listTitle { return @"Blacklist Apps"; }
@end
