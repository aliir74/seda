#import "NotificationFixtures.h"
#import <dispatch/dispatch.h>

// Apple makes the notification and response initializers unavailable. These
// doubles implement only the properties that the delegate reads.
@interface FixtureNotification : NSObject
@property(nonatomic, strong) UNNotificationRequest *request;
@end
@implementation FixtureNotification
@end

@interface FixtureResponse : NSObject
@property(nonatomic, copy) NSString *actionIdentifier;
@property(nonatomic, strong) FixtureNotification *notification;
@end
@implementation FixtureResponse
@end

@implementation BannerFixture
+ (void)presentTo:(id<UNUserNotificationCenterDelegate>)delegate
       completion:(void (NS_SWIFT_SENDABLE ^)(UNNotificationPresentationOptions))completion {
    id center = [NSObject new];
    id notification = [FixtureNotification new];
    // Exercise the off-main completion contract even when the SDK calls back inline.
    [delegate userNotificationCenter:center
             willPresentNotification:notification
               withCompletionHandler:^(UNNotificationPresentationOptions options) {
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            completion(options);
        });
    }];
}

+ (void)respondTo:(id<UNUserNotificationCenterDelegate>)delegate
           action:(NSString *)action
          request:(UNNotificationRequest *)request
       completion:(void (NS_SWIFT_SENDABLE ^)(void))completion {
    id center = [NSObject new];
    FixtureNotification *notification = [FixtureNotification new];
    notification.request = request;
    FixtureResponse *response = [FixtureResponse new];
    response.actionIdentifier = action;
    response.notification = notification;
    id answer = response;
    [delegate userNotificationCenter:center
      didReceiveNotificationResponse:answer
               withCompletionHandler:^{
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), completion);
    }];
}
@end
