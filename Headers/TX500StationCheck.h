#import <Cocoa/Cocoa.h>
NS_ASSUME_NONNULL_BEGIN

// "Station Check": one line per thing the station needs, each with what was found and, when it
// is not right, what to do. The findings are worked out from plain inputs so they can be tested
// without a radio; the window only displays them. Nothing here transmits or changes a setting.

typedef NS_ENUM(NSInteger, TX500CheckStatus) {
    TX500CheckOK = 0,
    TX500CheckAdvisory,     // works, but worth knowing
    TX500CheckProblem,      // will stop the station from working
    TX500CheckNotChecked    // cannot be told yet
};

@interface TX500StationCheckInputs : NSObject
// From the connection supervisor (TX500LinkState as an integer).
@property (nonatomic) NSInteger linkState;
@property (nonatomic, copy) NSString *linkAdvice, *selectedPort, *audioName, *audioAdvice;
@property (nonatomic) uint64_t frequencyHz;
@property (nonatomic, copy) NSString *modeName;
@property (nonatomic) BOOL audioPresent;
// macOS microphone permission: 0 not asked, 1 restricted, 2 denied, 3 granted, -1 unknown.
@property (nonatomic) NSInteger microphoneStatus;
// One-second listen to the radio's sound device; nil until it has been run.
@property (nonatomic, strong, nullable) NSNumber *audioLevelDb;
@property (nonatomic, copy, nullable) NSString *audioProbeError;
// The FT8 clock: 0 untrusted, 1 holdover, 2 radio, 3 network.
@property (nonatomic) NSInteger timeTrust;
@property (nonatomic) double timeOffsetSeconds, timeUncertaintySeconds;
@property (nonatomic) BOOL networkTimeEnabled;
@property (nonatomic, copy) NSString *callsign, *grid;
// Winlink page helpers; left nil where that page does not exist.
@property (nonatomic, strong, nullable) NSNumber *modemAvailable;
@property (nonatomic, copy, nullable) NSString *modemDetail, *mailProgramPath;
@end

@interface TX500StationCheckItem : NSObject
@property (nonatomic, copy) NSString *title, *detail, *fix;   // fix is "" when nothing needs doing
@property (nonatomic) TX500CheckStatus status;
@property (nonatomic) BOOL connection;   // cable, radio, sound device or permission: what "plug in and go" needs
@end

@interface TX500StationCheck : NSObject
+ (NSArray<TX500StationCheckItem *> *)itemsForInputs:(TX500StationCheckInputs *)inputs;
+ (BOOL)hasProblem:(NSArray<TX500StationCheckItem *> *)items;
+ (BOOL)hasConnectionProblem:(NSArray<TX500StationCheckItem *> *)items;   // decides whether the window opens at launch
+ (NSInteger)microphoneStatus;   // as TX500StationCheckInputs.microphoneStatus
@end

// Listens to one input device for a moment and reports its level. Needs microphone permission.
@interface TX500AudioLevelProbe : NSObject
+ (void)measureDeviceUID:(NSString *)uid duration:(NSTimeInterval)seconds
              completion:(void (^)(NSNumber * _Nullable levelDb, NSString * _Nullable error))completion; // main queue
+ (double)levelDbForSumOfSquares:(double)sum sampleCount:(uint64_t)count; // 16-bit samples; -120 for none or silence
@end

@interface TX500StationCheckWindowController : NSWindowController
@property (nonatomic, copy, nullable) TX500StationCheckInputs * (^inputsProvider)(void);
@property (nonatomic, copy, nullable) NSString * _Nullable (^radioAudioUIDProvider)(void);
@property (nonatomic, readonly) BOOL opensAtLaunchWhenNeeded;   // the operator's choice, on by default
- (void)showCheck;
- (void)refresh;   // call when the connection state changes
@end
NS_ASSUME_NONNULL_END
