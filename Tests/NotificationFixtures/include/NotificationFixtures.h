#import <UserNotifications/UserNotifications.h>

NS_ASSUME_NONNULL_BEGIN

// Drive the public Objective-C delegate callbacks without contacting the notification daemon.
@interface BannerFixture : NSObject
+ (void)presentTo:(id<UNUserNotificationCenterDelegate>)delegate
       completion:(void (NS_SWIFT_SENDABLE ^)(UNNotificationPresentationOptions))completion;
+ (void)respondTo:(id<UNUserNotificationCenterDelegate>)delegate
           action:(NSString *)action
          request:(UNNotificationRequest *)request
       completion:(void (NS_SWIFT_SENDABLE ^)(void))completion;
@end

NS_ASSUME_NONNULL_END
