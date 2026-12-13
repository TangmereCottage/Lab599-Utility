#import <Cocoa/Cocoa.h>
NS_ASSUME_NONNULL_BEGIN

// Runs the separately installed Pat mail program (getpat.io) as a helper, with settings and a
// mailbox of its own under Application Support/Lab599 Utility/pat. Nothing of Pat is in the app.
@interface TX500PatHelper : NSObject
@property(nonatomic, readonly) BOOL running;
@property(nonatomic, copy, nullable) void (^outputHandler)(NSString *line); // main queue
@property(nonatomic, copy, nullable) void (^exitHandler)(int status);       // main queue
// The operator's chosen path, else the usual install locations; nil when Pat is not installed.
+ (nullable NSString *)executablePathWithDefaults:(NSUserDefaults *)defaults;
// Pat's settings with this app's keys set (callsign, local web address, VARA modem, rig) and
// every other key of `existing` kept.
+ (NSDictionary *)configurationByUpdating:(nullable NSDictionary *)existing call:(NSString *)call grid:(NSString *)grid
                                 httpPort:(uint16_t)httpPort rigControlPort:(uint16_t)rigControlPort bandwidth:(NSString *)bandwidth;
- (BOOL)startWithExecutable:(NSString *)executable directory:(NSString *)directory call:(NSString *)call grid:(NSString *)grid
                   httpPort:(uint16_t)httpPort rigControlPort:(uint16_t)rigControlPort bandwidth:(NSString *)bandwidth error:(NSError **)error;
- (void)stop;
@end

// The "Winlink / VARA" page: runs the xara VARA-compatible modem inside the app, with the
// radio's audio device for sound and the app's own rig-control endpoint for tuning and PTT.
// A mail program (Pat) then connects to the modem's usual VARA ports on this Mac.
@interface TX500WinlinkController : NSObject
@property(nonatomic, readonly) NSView *view;
@property(nonatomic, strong) NSUserDefaults *defaults;   // standard by default
@property(nonatomic, readonly) BOOL modemRunning;
@property(nonatomic, readonly) BOOL mailRunning;
@property(nonatomic, copy, nullable) NSString * _Nullable (^myGridProvider)(void);
@property(nonatomic, copy, nullable) void (^logHandler)(NSString *message);
// The station profile's callsign, offered when the page has none saved.
@property(nonatomic, copy, nullable) NSString * _Nullable (^myCallsignProvider)(void);
// Makes sure the app's rig-control endpoint is listening and returns its port (0: it could not start).
@property(nonatomic, copy, nullable) uint16_t (^rigControlPortProvider)(void);
- (void)activate;               // the page came on screen
- (void)stopModem;              // leaving the page, or quitting: stops the modem (PTT released first) and the mail program
// The xara options for these settings (no program name). Separate so it can be tested.
+ (NSArray<NSString *> *)modemArgumentsForCall:(NSString *)call bandwidth:(NSString *)bandwidth
                                    captureUID:(NSString *)captureUID playbackUID:(NSString *)playbackUID
                                rigControlPort:(uint16_t)port stateDirectory:(NSString *)stateDirectory;
// A callsign xara will accept: 3-7 letters and digits with an optional -SSID, and not a placeholder.
+ (BOOL)callsignLooksValid:(NSString *)call;
@end
NS_ASSUME_NONNULL_END
