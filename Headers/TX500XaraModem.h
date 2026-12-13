#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// The xara VARA-compatible modem (MIT licence, https://github.com/x0rro/xara), loaded at run
// time from libxara_ffi.dylib in the app's Frameworks folder. The app builds and runs without
// the library; `available` is then NO and `unavailableReason` says what is missing.
// One modem per process (the library's own rule).
@interface TX500XaraModem : NSObject
+ (instancetype)sharedModem;
@property(nonatomic, readonly) BOOL available;
@property(nonatomic, readonly, copy) NSString *version;            // "" when unavailable
@property(nonatomic, readonly, copy) NSString *unavailableReason;  // "" when available
@property(nonatomic, readonly) BOOL started;  // start succeeded and stop has not been called
@property(nonatomic, readonly) BOOL running;  // the modem thread is alive (it ends by itself on a fatal error)
// `arguments` are xara's command-line options, without a program name.
- (BOOL)startWithArguments:(NSArray<NSString *> *)arguments error:(NSError **)error;
// Releases PTT, waits for the modem thread and returns its exit status (0 clean, 2 bad options, else 1).
// May take a moment: call it off the main thread.
- (NSInteger)stop;
- (NSArray<NSString *> *)drainLog;   // lines xara logged since the last call
- (NSString *)drainReceived;         // readable text of what was received since the last call
@end
NS_ASSUME_NONNULL_END
