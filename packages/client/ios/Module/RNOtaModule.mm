// The TurboModule `RNOta`. It only converts between React Native and the Swift side. Kept outside
// ios/RNOta, which the Swift package builds without React Native.
#import <React/RCTInvalidating.h>
#import <React/RCTReloadCommand.h>
#import <RNOtaSpec/RNOtaSpec.h>

// The Swift half's Objective-C header: its path depends on how CocoaPods links the pod.
#if __has_include(<react_native_ota/react_native_ota-Swift.h>)
#import <react_native_ota/react_native_ota-Swift.h>
#else
#import "react_native_ota-Swift.h"
#endif

static NSString *const kRNOtaError = @"OTA_NATIVE";

@interface RNOtaModule : NativeRNOtaSpecBase <NativeRNOtaSpec, RCTInvalidating>
@end

@implementation RNOtaModule {
  RNOtaBridgeFacade *_bridge;
}

+ (NSString *)moduleName
{
  return @"RNOta";
}

+ (BOOL)requiresMainQueueSetup
{
  return NO;
}

- (instancetype)init
{
  if (self = [super init]) {
    __weak RNOtaModule *weakSelf = self;
    _bridge = [[RNOtaBridgeFacade alloc]
        initWithProgress:^(NSDictionary *progress) {
          [weakSelf emitOnInstallProgress:progress];
        }
        reload:^{
          // React Native asks for the bundle URL again, which is what picks the new release.
          dispatch_async(dispatch_get_main_queue(), ^{
            RCTTriggerReloadCommandListeners(@"react-native-ota: apply update");
          });
        }];
  }
  return self;
}

- (void)install:(JS::NativeRNOta::NativeRelease &)release
      requestId:(NSString *)requestId
        resolve:(RCTPromiseResolveBlock)resolve
         reject:(RCTPromiseRejectBlock)reject
{
  [_bridge installReleaseId:release.releaseId()
                   manifest:release.manifest()
                  signature:release.signature()
                 packageUrl:release.packageUrl()
                  requestId:requestId
                 completion:^(NSDictionary *result) {
                   resolve(result);
                 }];
}

- (void)cancelInstall:(NSString *)requestId
{
  [_bridge cancelInstall:requestId];
}

- (void)notifyAppReady:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge notifyAppReady:^(BOOL value, NSError *error) {
    error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(@(value));
  }];
}

- (void)applyUpdate:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge applyUpdate:^(BOOL value, NSError *error) {
    error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(@(value));
  }];
}

- (void)rollbackToEmbedded:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge rollbackToEmbedded:^(BOOL value, NSError *error) {
    error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(@(value));
  }];
}

- (void)rollbackToPrevious:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge rollbackToPrevious:^(BOOL value, NSError *error) {
    error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(@(value));
  }];
}

- (void)getCurrentRelease:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge currentRelease:^(NSDictionary *current) {
    resolve(current);
  }];
}

- (void)readReports:(RCTPromiseResolveBlock)resolve reject:(RCTPromiseRejectBlock)reject
{
  [_bridge readReports:^(NSString *text, NSError *error) {
    error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(text);
  }];
}

- (void)writeReports:(NSString *_Nullable)text
             resolve:(RCTPromiseResolveBlock)resolve
              reject:(RCTPromiseRejectBlock)reject
{
  [_bridge writeReports:text
             completion:^(BOOL value, NSError *error) {
               error ? reject(kRNOtaError, error.localizedDescription, error) : resolve(@(value));
             }];
}

- (void)invalidate
{
  [_bridge invalidate];
}

- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeRNOtaSpecJSI>(params);
}

@end
