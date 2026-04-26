#import "UtvWebKitTV.h"
#import <objc/message.h>
#import <objc/runtime.h>

#if TARGET_OS_TV
#import <dlfcn.h>
#import "WebKit/WKWebView.h"
#import "WebKit/WKWebViewConfiguration.h"
#import "WebKit/WKPreferences.h"
#import "WebKit/WKUserScript.h"
#import "WebKit/WKUserContentController.h"
#import "WebKit/WKWebsiteDataStore.h"

@interface WKPreferences (UtvPrivate)
- (void)_setMediaSourceEnabled:(BOOL)enabled;
- (void)_setManagedMediaSourceEnabled:(BOOL)enabled;
- (void)_setMediaCapabilityGrantsEnabled:(BOOL)enabled;
@end
#else
#import <WebKit/WebKit.h>
#endif

static NSError *UtvWebKitMakeError(NSInteger code, NSString *message) {
    return [NSError errorWithDomain:@"com.utv.webkit" code:code userInfo:@{
        NSLocalizedDescriptionKey: message,
    }];
}

BOOL UtvWebKitBootstrap(void) {
#if TARGET_OS_TV
    static BOOL bootstrapped = NO;
    if (bootstrapped) return YES;

    BOOL ok = NSClassFromString(@"WKWebView") != Nil;
    if (!ok) {
        static const char * const candidates[] = {
            "/System/Library/Frameworks/WebKit.framework/WebKit",
            "/System/Library/PrivateFrameworks/WebKit.framework/WebKit",
            "/System/Library/StagedFrameworks/Safari/WebKit.framework/WebKit",
        };
        for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
            if (dlopen(candidates[i], RTLD_NOW | RTLD_GLOBAL) != NULL &&
                NSClassFromString(@"WKWebView") != Nil) {
                ok = YES;
                break;
            }
        }
    }
    bootstrapped = ok;
    return ok;
#else
    return NSClassFromString(@"WKWebView") != Nil;
#endif
}

WKUserScript * _Nullable UtvWebKitMakeUserScript(NSString *source,
                                                  NSInteger injectionTime,
                                                  BOOL mainFrameOnly) {
    Class cls = NSClassFromString(@"WKUserScript");
    if (cls == Nil) return nil;
    // Use objc runtime to allocate so Swift/Obj-C don't emit _OBJC_CLASS_$_WKUserScript
    // class refs that dyld kills the process over on tvOS.
    id instance = [cls alloc];
    return [instance initWithSource:source
                       injectionTime:(WKUserScriptInjectionTime)injectionTime
                    forMainFrameOnly:mainFrameOnly];
}

WKWebViewConfiguration * _Nullable UtvWebKitMakeConfiguration(void) {
    Class cls = NSClassFromString(@"WKWebViewConfiguration");
    if (cls == Nil) return nil;
    return [[cls alloc] init];
}

WKWebView * _Nullable UtvWebKitMakeWebView(CGRect frame, WKWebViewConfiguration *configuration) {
    Class cls = NSClassFromString(@"WKWebView");
    if (cls == Nil) return nil;
    id instance = [cls alloc];
    return [instance initWithFrame:frame configuration:configuration];
}

WKWebsiteDataStore * _Nullable UtvWebKitDefaultDataStore(void) {
    Class cls = NSClassFromString(@"WKWebsiteDataStore");
    if (cls == Nil) return nil;
    return [cls defaultDataStore];
}

NSSet<NSString *> * _Nullable UtvWebKitAllWebsiteDataTypes(void) {
    Class cls = NSClassFromString(@"WKWebsiteDataStore");
    if (cls == Nil) return nil;
    return [cls allWebsiteDataTypes];
}

BOOL UtvWebKitIsAvailable(void) {
    Class cls = NSClassFromString(@"WKWebView");
    if (cls == Nil) return NO;
    if (![cls instancesRespondToSelector:@selector(loadRequest:)]) return NO;
    if (![cls instancesRespondToSelector:@selector(evaluateJavaScript:completionHandler:)]) return NO;
    return YES;
}

void UtvWebKitCompileContentRuleList(WKUserContentController *controller,
                                     NSString *identifier,
                                     NSString *encodedJSON,
                                     void (^completion)(NSError * _Nullable error)) {
    Class storeCls = NSClassFromString(@"WKContentRuleListStore");
    if (storeCls == Nil) {
        completion(UtvWebKitMakeError(1, @"WKContentRuleListStore class unavailable at runtime"));
        return;
    }
    // On tvOS, +defaultStore writes under ~/Library/WebKit/ContentRuleListStore which the
    // app sandbox can't create (you'll see "could not create directory ...WebsiteData..."
    // in the device console). Use a custom URL inside Library/Caches so the store has a
    // writable home, then fall back to defaultStore on macOS where the default path works.
    id store = nil;
#if TARGET_OS_TV
    NSURL *cachesURL = [[[NSFileManager defaultManager] URLsForDirectory:NSCachesDirectory inDomains:NSUserDomainMask] firstObject];
    NSURL *storeURL = [cachesURL URLByAppendingPathComponent:@"ContentRuleListStore" isDirectory:YES];
    [[NSFileManager defaultManager] createDirectoryAtURL:storeURL withIntermediateDirectories:YES attributes:nil error:NULL];
    SEL withURLSel = NSSelectorFromString(@"storeWithURL:");
    if ([storeCls respondsToSelector:withURLSel]) {
        store = ((id (*)(id, SEL, NSURL *))objc_msgSend)(storeCls, withURLSel, storeURL);
    }
#endif
    if (store == nil) {
        SEL defaultSel = NSSelectorFromString(@"defaultStore");
        if (![storeCls respondsToSelector:defaultSel]) {
            completion(UtvWebKitMakeError(2, @"+[WKContentRuleListStore defaultStore] unavailable"));
            return;
        }
        store = ((id (*)(id, SEL))objc_msgSend)(storeCls, defaultSel);
    }
    if (store == nil) {
        completion(UtvWebKitMakeError(3, @"WKContentRuleListStore lookup returned nil"));
        return;
    }
    SEL compileSel = NSSelectorFromString(@"compileContentRuleListForIdentifier:encodedContentRuleList:completionHandler:");
    if (![store respondsToSelector:compileSel]) {
        completion(UtvWebKitMakeError(4, @"compileContentRuleListForIdentifier:... unavailable"));
        return;
    }
    void (^handler)(id, NSError *) = ^(id ruleList, NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (error != nil || ruleList == nil) {
                completion(error ?: UtvWebKitMakeError(5, @"compile returned nil rule list"));
                return;
            }
            // controller.addContentRuleList: takes a typed WKContentRuleList; route via
            // objc_msgSend so neither this file nor the Swift caller embeds a class ref
            // to WKContentRuleList in its binary.
            ((void (*)(id, SEL, id))objc_msgSend)(
                controller,
                NSSelectorFromString(@"addContentRuleList:"),
                ruleList);
            completion(nil);
        });
    };
    ((void (*)(id, SEL, NSString *, NSString *, id))objc_msgSend)(
        store, compileSel, identifier, encodedJSON, handler);
}

void UtvWebKitEnableYouTubeMediaPrefs(WKWebViewConfiguration *configuration) {
#if TARGET_OS_TV
    WKPreferences *prefs = configuration.preferences;
    BOOL hasMSE     = [prefs respondsToSelector:@selector(_setMediaSourceEnabled:)];
    BOOL hasMMS     = [prefs respondsToSelector:@selector(_setManagedMediaSourceEnabled:)];
    BOOL hasMedCap  = [prefs respondsToSelector:@selector(_setMediaCapabilityGrantsEnabled:)];
    if (hasMSE)    [prefs _setMediaSourceEnabled:YES];
    if (hasMMS)    [prefs _setManagedMediaSourceEnabled:YES];
    if (hasMedCap) [prefs _setMediaCapabilityGrantsEnabled:YES];

    // Sweep the whole WKPreferences instance for any other private setter
    // whose name contains "Media" or "MSE" — there may be additional gates
    // we need to flip beyond the three documented above. We only enumerate;
    // we don't poke unknown setters here.
    NSMutableArray *allMediaSetters = [NSMutableArray array];
    unsigned int methodCount = 0;
    Method *methods = class_copyMethodList([prefs class], &methodCount);
    for (unsigned int i = 0; i < methodCount; i++) {
        SEL sel = method_getName(methods[i]);
        NSString *name = NSStringFromSelector(sel);
        if (([name containsString:@"Media"] || [name containsString:@"Source"]) &&
            [name hasPrefix:@"_set"]) {
            [allMediaSetters addObject:name];
        }
    }
    free(methods);
    NSLog(@"[UtvBridge] WKPreferences media prefs: MSE=%d MMS=%d MedCap=%d enabled",
          hasMSE, hasMMS, hasMedCap);
    NSLog(@"[UtvBridge] WKPreferences private media-related setters: %@",
          [allMediaSetters componentsJoinedByString:@", "]);
#else
    (void)configuration;
#endif
}
