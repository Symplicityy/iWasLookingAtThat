// SPDX-License-Identifier: MIT
// Copyright (c) 2026 OwnGoal Studio
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <os/log.h>
#import <stdlib.h>
#import <substrate.h>
#import <notify.h>
#import <os/lock.h>
#import "IWLATPreferences.h"

static os_unfair_lock configurationLock = OS_UNFAIR_LOCK_INIT;
static NSDictionary *configuration;
static void (*OriginalScrollToTopAtXPosition)(id, SEL, CGFloat);
static void (*OriginalLegacyScrollToTop)(id, SEL, id, id, id);
static BOOL (*OriginalScrollsToTop)(id, SEL);

static NSString *ProcessBundleID(void) {
    static NSString *bundleID;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        bundleID = [NSBundle mainBundle].bundleIdentifier;
    });
    return bundleID;
}

static NSDictionary *CurrentPreferences(void) {
    os_unfair_lock_lock(&configurationLock);
    if (!configuration) configuration = IWLATReadPreferences();
    NSDictionary *prefs = configuration;
    os_unfair_lock_unlock(&configurationLock);
    return prefs;
}

static IWLATTapPolicy CurrentTapPolicy(void) {
    return IWLATPolicyForApp(CurrentPreferences(), ProcessBundleID());
}

static os_log_t TweakLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create(APELIN_PACKAGE_ID, "tweak");
    });
    return log;
}

static void LogBlockedTap(void) {
#if APELIN_CONFIGURATION_DEBUG
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        os_log(TweakLog(), "Blocked status bar scroll-to-top (%{public}s)", APELIN_BUILD_ID);
    });
#endif
}

// The alert and replay guard are used only on the main thread.
static __weak UIAlertController *confirmationAlert;
static BOOL replayingConfirmedTap;

static UIWindow *WindowForStatusBarManager(id manager) {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindowScene *windowScene = (UIWindowScene *)scene;
        if (windowScene.statusBarManager == manager) return windowScene.keyWindow;
    }
    return nil;
}

static BOOL WindowCanConfirm(UIWindow *window) {
    return window.isKeyWindow && !window.hidden &&
        window.windowScene.activationState == UISceneActivationStateForegroundActive;
}

static void RunAfterConfirmationDismisses(UIAlertController *alert, UIWindow *window,
                                          dispatch_block_t action, NSUInteger retries) {
    if (!WindowCanConfirm(window)) return;
    if (alert.presentingViewController || alert.viewIfLoaded.window) {
        if (retries) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 50 * NSEC_PER_MSEC),
                           dispatch_get_main_queue(), ^{
                RunAfterConfirmationDismisses(alert, window, action, retries - 1);
            });
        }
        return;
    }
    action();
}

static BOOL ScrollViewIsBelowTop(UIScrollView *view, CGFloat pixel) {
    return view.contentOffset.y + view.adjustedContentInset.top > pixel;
}

// Look only at visible, vertically scrollable content. For the explicit action,
// match UIKit's opt-in rule: do not guess if multiple scroll views are eligible.
static BOOL FindScrollView(UIView *view, UIWindow *window, CGRect visibleBounds, CGFloat pixel,
                           BOOL requireUnique, UIScrollView *__strong *match) {
    if (!view || view.hidden || view.alpha <= 0.01) return NO;
    CGRect visibleFrame = CGRectIntersection(visibleBounds, [view convertRect:view.bounds toView:window]);
    if ([view isKindOfClass:UIScrollView.class] && !CGRectIsEmpty(visibleFrame)) {
        UIScrollView *scrollView = (UIScrollView *)view;
        UIEdgeInsets inset = scrollView.adjustedContentInset;
        CGFloat range = scrollView.contentSize.height + inset.top + inset.bottom - scrollView.bounds.size.height;
        // The fallback hook masks the gesture property, not the app's actual opt-in.
        BOOL optsIn = OriginalScrollsToTop ? OriginalScrollsToTop(scrollView, @selector(scrollsToTop))
                                          : scrollView.scrollsToTop;
        if (optsIn && scrollView.scrollEnabled && range > pixel &&
            (requireUnique || ScrollViewIsBelowTop(scrollView, pixel))) {
            if (*match) {
                *match = nil;
                return YES;
            }
            *match = scrollView;
            if (!requireUnique) return YES;
        }
    }

    CGRect childBounds = view.clipsToBounds ? visibleFrame : visibleBounds;
    if (CGRectIsEmpty(childBounds)) return NO;
    for (UIView *child in view.subviews) {
        if (FindScrollView(child, window, childBounds, pixel, requireUnique, match)) return YES;
    }
    return NO;
}

static UIViewController *ScrollPresenter(UIWindow *window) {
    if (!WindowCanConfirm(window)) return nil;
    UIViewController *presenter = window.rootViewController;
    while (presenter.presentedViewController) presenter = presenter.presentedViewController;
    if (presenter.viewIfLoaded.window != window || presenter.isBeingDismissed ||
        presenter.isBeingPresented || [presenter isKindOfClass:UIAlertController.class]) return nil;
    return presenter;
}

static UIScrollView *ScrollTarget(UIViewController *presenter, UIWindow *window, BOOL requireUnique) {
    if (!presenter) return nil;
    // The resting top is -adjustedContentInset.top, not necessarily zero.
    // Ignore subpixel offsets and rubber-banding above that edge.
    CGFloat pixel = 1.0 / MAX(window.traitCollection.displayScale, 1.0);
    UIScrollView *match = nil;
    FindScrollView(presenter.viewIfLoaded, window, window.bounds, pixel, requireUnique, &match);
    return match && ScrollViewIsBelowTop(match, pixel) ? match : nil;
}

static void PresentScrollConfirmation(UIWindow *window, UIViewController *presenter, dispatch_block_t action) {
    if (confirmationAlert) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Scroll to Top?"
        message:nil preferredStyle:UIAlertControllerStyleAlert];
    __weak UIAlertController *weakAlert = alert;
    __weak UIWindow *weakWindow = window;
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    [alert addAction:[UIAlertAction actionWithTitle:@"Confirm" style:UIAlertActionStyleDefault
        handler:^(__unused UIAlertAction *selectedAction) {
            dispatch_async(dispatch_get_main_queue(), ^{
                RunAfterConfirmationDismisses(weakAlert, weakWindow, action, 20);
            });
        }]];
    confirmationAlert = alert;
    [presenter presentViewController:alert animated:YES completion:nil];
}

static void AskBeforeScrolling(UIWindow *window, dispatch_block_t replay) {
    if (confirmationAlert) return;
    UIViewController *presenter = ScrollPresenter(window);
    if (!ScrollTarget(presenter, window, NO)) return;
    PresentScrollConfirmation(window, presenter, ^{
        if (CurrentTapPolicy() == IWLATTapPolicyBlock) return;
        // Re-enter the original UIKit path only after the alert stops covering it.
        replayingConfirmedTap = YES;
        @try {
            replay();
        } @finally {
            replayingConfirmedTap = NO;
        }
    });
}

static void HandleScrollToTopAtXPosition(id self, SEL _cmd, CGFloat xPosition) {
    BOOL onMainThread = NSThread.isMainThread;
    IWLATTapPolicy policy = onMainThread && replayingConfirmedTap ? IWLATTapPolicyAllow : CurrentTapPolicy();
    if (policy == IWLATTapPolicyAllow) {
        OriginalScrollToTopAtXPosition(self, _cmd, xPosition);
    } else if (policy == IWLATTapPolicyConfirm && onMainThread) {
        UIWindow *window = WindowForStatusBarManager(self);
        AskBeforeScrolling(window, ^{ OriginalScrollToTopAtXPosition(self, _cmd, xPosition); });
    } else {
        LogBlockedTap();
    }
}

static void HandleLegacyScrollToTop(id self, SEL _cmd, id view, id touches, id event) {
    BOOL onMainThread = NSThread.isMainThread;
    IWLATTapPolicy policy = onMainThread && replayingConfirmedTap ? IWLATTapPolicyAllow : CurrentTapPolicy();
    if (policy == IWLATTapPolicyAllow) {
        OriginalLegacyScrollToTop(self, _cmd, view, touches, event);
    } else if (policy == IWLATTapPolicyConfirm && onMainThread && [view isKindOfClass:UIView.class]) {
        UIWindow *window = ((UIView *)view).window;
        AskBeforeScrolling(window, ^{ OriginalLegacyScrollToTop(self, _cmd, view, touches, event); });
    } else {
        LogBlockedTap();
    }
}

#define IWLATScrollActionNotification APELIN_PACKAGE_ID "/scroll-to-top"

// Register only while an app is active. A suspended app must not receive an
// old trigger when it next opens. All lifecycle and action state is main-thread only.
static int scrollActionToken = NOTIFY_TOKEN_INVALID;
static NSUInteger scrollActionGeneration;

static UIWindow *ActiveAppWindow(void) {
    UIApplication *app = UIApplication.sharedApplication;
    if (!app || app.applicationState != UIApplicationStateActive) return nil;

    UIWindow *window = nil;
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:UIWindowScene.class]) continue;
        UIWindow *candidate = ((UIWindowScene *)scene).keyWindow;
        if (!WindowCanConfirm(candidate)) continue;
        if (window) return nil; // Do not act on an ambiguous scene.
        window = candidate;
    }
    return window;
}

static void ScrollToTop(UIScrollView *view) {
    id<UIScrollViewDelegate> delegate = view.delegate;
    if ([delegate respondsToSelector:@selector(scrollViewShouldScrollToTop:)] &&
        ![delegate scrollViewShouldScrollToTop:view]) return;
    CGPoint offset = view.contentOffset;
    offset.y = -view.adjustedContentInset.top;
    [view setContentOffset:offset animated:YES];
}

static void HandleScrollAction(void) {
    if (!IWLATAppliesToApp(CurrentPreferences(), ProcessBundleID())) return;

    UIWindow *window = ActiveAppWindow();
    UIScrollView *target = ScrollTarget(ScrollPresenter(window), window, YES);
    if (target) ScrollToTop(target);
}

static void StartObservingScrollAction(void) {
    if (scrollActionToken != NOTIFY_TOKEN_INVALID) return;
    NSUInteger generation = ++scrollActionGeneration;
    int token = NOTIFY_TOKEN_INVALID;
    uint32_t status = notify_register_dispatch(IWLATScrollActionNotification, &token,
                                               dispatch_get_main_queue(), ^(int deliveredToken) {
        if (generation == scrollActionGeneration && deliveredToken == scrollActionToken) {
            HandleScrollAction();
        }
    });
    if (status == NOTIFY_STATUS_OK) {
        scrollActionToken = token;
    } else {
        os_log_error(TweakLog(), "Couldn’t observe Scroll to Top action (%u)", status);
    }
}

static void ObserveScrollActionInApps(void) {
    NSBundle *bundle = NSBundle.mainBundle;
    if (![bundle.bundlePath.pathExtension isEqualToString:@"app"] ||
        [bundle.bundleIdentifier isEqualToString:IWLATSpringBoardID]) return;

    NSNotificationCenter *center = NSNotificationCenter.defaultCenter;
    [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:nil
                    usingBlock:^(__unused NSNotification *note) {
        StartObservingScrollAction();
    }];
    [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:nil
                    usingBlock:^(__unused NSNotification *note) {
        ++scrollActionGeneration;
        if (scrollActionToken != NOTIFY_TOKEN_INVALID) {
            notify_cancel(scrollActionToken);
            scrollActionToken = NOTIFY_TOKEN_INVALID;
        }
    }];
    dispatch_async(dispatch_get_main_queue(), ^{
        UIApplication *app = UIApplication.sharedApplication;
        if (app && app.applicationState == UIApplicationStateActive) StartObservingScrollAction();
    });
}

// This fallback can only report gesture eligibility; it cannot replay a tap.
static BOOL FilterScrollsToTop(id self, SEL _cmd) {
    return CurrentTapPolicy() == IWLATTapPolicyAllow && OriginalScrollsToTop(self, _cmd);
}

// Check the private ABI before replacing a dispatcher on another iOS version.
static BOOL HookDispatcher(const char *className, const char *selectorName,
                           const char *argumentTypes, unsigned int argumentCount,
                           IMP replacement, IMP *original) {
    Class cls = objc_lookUpClass(className);
    SEL selector = sel_registerName(selectorName);
    Method method = cls ? class_getInstanceMethod(cls, selector) : NULL;
    if (!method || method_getNumberOfArguments(method) != argumentCount + 2) {
        return NO;
    }

    char type[8] = {0};
    method_getReturnType(method, type, sizeof(type));
    if (type[0] != 'v') {
        return NO;
    }
    for (unsigned int i = 0; i < argumentCount; i++) {
        method_getArgumentType(method, i + 2, type, sizeof(type));
        if (type[0] != argumentTypes[i]) {
            return NO;
        }
    }

    MSHookMessageEx(cls, selector, replacement, original);
    return YES;
}

__attribute__((constructor)) static void TweakInitialize(void) {
    os_log(TweakLog(), "ApelinLoaded %{public}s in %{public}s", APELIN_BUILD_ID, getprogname());

    int notificationToken = 0;
    uint32_t status = notify_register_dispatch(IWLATChangedNotification, &notificationToken,
                                               dispatch_get_main_queue(), ^(__unused int token) {
        os_unfair_lock_lock(&configurationLock);
        configuration = nil;
        os_unfair_lock_unlock(&configurationLock);
    });
    if (status != NOTIFY_STATUS_OK) {
        os_log_error(TweakLog(), "Couldn’t observe preferences changes (%u)", status);
    }

    ObserveScrollActionInApps();

    // Stop UIKit before it sends the status bar tap to a window or remote view.
    // This leaves ordinary touches and programmatic scrolling alone.
    BOOL managerHooked = HookDispatcher("UIStatusBarManager", "_handleScrollToTopAtXPosition:",
                                        @encode(CGFloat), 1, (IMP)HandleScrollToTopAtXPosition,
                                        (IMP *)&OriginalScrollToTopAtXPosition);
    BOOL legacyHooked = HookDispatcher("UIApplication", "_scrollsToTopInitiatorView:touchesEnded:withEvent:",
                                       "@@@", 3, (IMP)HandleLegacyScrollToTop,
                                       (IMP *)&OriginalLegacyScrollToTop);
    if (managerHooked || legacyHooked) {
        return;
    }

    // Fall back to the public status bar gesture opt-out if UIKit has moved
    // both dispatchers. This does not change drag or content-offset APIs.
    Class scrollView = objc_lookUpClass("UIScrollView");
    if (scrollView && class_getInstanceMethod(scrollView, @selector(scrollsToTop))) {
        MSHookMessageEx(scrollView, @selector(scrollsToTop), (IMP)FilterScrollsToTop,
                        (IMP *)&OriginalScrollsToTop);
    }
}
