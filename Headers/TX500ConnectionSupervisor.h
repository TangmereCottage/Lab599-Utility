#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@class TX500StationCore;

// Answers one question for the whole app: is the station ready, and if not, what is missing?
// It looks at the serial ports, asks the radio a harmless question through the shared CAT core,
// and looks for the radio's sound device. It only reads: it never transmits and never changes
// a radio setting. When the cable comes back it tells the app, and when the radio stops
// answering on a cable that is present it reopens the serial descriptor once in a while.

typedef NS_ENUM(NSInteger, TX500LinkState) {
    TX500LinkUnknown = 0,     // not checked yet
    TX500LinkNoCable,         // no USB serial adapter present
    TX500LinkWrongPort,       // the selected port is missing, or is not a USB serial adapter
    TX500LinkPaused,          // a tool screen has closed the shared CAT connection on purpose
    TX500LinkNotAnswering,    // cable present, no reply from the radio
    TX500LinkConnected        // the radio answered
};

@interface TX500ConnectionSupervisor : NSObject
- (instancetype)initWithCore:(TX500StationCore *)core;

// Inputs, set by the app.
@property (atomic, copy) NSString *selectedPort;               // "" when none
@property (atomic, copy, nullable) NSString *radioAudioUID;    // the station's radio input; nil: look for a USB audio device

// Results. Read from any thread.
@property (atomic, readonly) TX500LinkState state;
@property (atomic, readonly) uint64_t frequencyHz;             // 0 when unknown
@property (atomic, readonly) NSInteger mode;                   // radio MD number; 0 when unknown
@property (atomic, readonly) BOOL audioPresent;
@property (atomic, readonly, copy) NSString *audioName;        // "" when absent
@property (atomic, readonly, copy) NSString *audioUID;         // "" when absent
// The radio's sound device is identified by an ID that contains its USB location, so the same
// interface in another socket looks like a different device. When the saved device is absent
// and exactly one connected device differs from it only by location, that one is used, and its
// ID is given here so the app can update the station profile ("" otherwise).
@property (atomic, readonly, copy) NSString *relocatedAudioUID;
@property (atomic, readonly) BOOL audioAmbiguous;              // several such devices: the operator must choose
@property (atomic, readonly, copy) NSArray<NSString *> *ports; // as last seen
// The radio's sound chip is on the USB bus beside the serial chip, but macOS never finished
// setting it up, so there is no audio device. The supervisor asks macOS to set it up again, a
// few times, before telling the operator to replug.
typedef NS_ENUM(NSInteger, TX500SoundChipRescue) {
    TX500SoundChipRescueIdle = 0,   // nothing to do
    TX500SoundChipRescueWorking,    // chip seen without audio; waiting, or a restart was just asked for
    TX500SoundChipRescueGaveUp      // restarted several times without result
};
@property (atomic, readonly) TX500SoundChipRescue soundChipRescue;
@property (atomic, readonly) NSUInteger soundChipRestarts;     // asked for since the chip last had audio
@property (nonatomic, readonly) BOOL ready;                    // radio answering and its audio device present
@property (nonatomic, readonly, copy) NSString *summary;       // a few words for the status pill
@property (nonatomic, readonly, copy) NSString *advice;        // what to do about it; "" when ready

// Called on the main queue.
@property (atomic, copy, nullable) void (^portsChanged)(void);              // the list of serial ports changed
@property (atomic, copy, nullable) void (^stateChanged)(void);              // summary or advice changed
@property (atomic, copy, nullable) void (^logHandler)(NSString *message);   // one line per real change of state

- (void)start;   // checks every few seconds on a background queue
- (void)stop;
- (void)evaluate; // one pass, on the calling thread (the timer and the tests use it)

// Replaceable for tests.
@property (atomic, copy) NSArray<NSString *> *(^portLister)(void);
@property (atomic, copy) NSArray<NSDictionary<NSString *, NSString *> *> *(^audioInputLister)(void); // @{@"name", @"uid"}
// Set by the app (TX500USBSoundChip); without them no sound chip is ever restarted.
@property (atomic, copy, nullable) uint32_t (^soundChipLocator)(NSString *port);   // USB location of the sound chip beside this port's serial chip; 0: none
@property (atomic, copy, nullable) BOOL (^soundChipRestarter)(NSString *port);     // ask macOS to set that chip up again
@property (atomic, copy) double (^clock)(void);                                    // seconds, monotonic

+ (NSArray<NSString *> *)systemSerialPorts;
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)systemAudioDevicesWithInput:(BOOL)input;   // @{@"name", @"uid"}
// The connected device a saved ID refers to: the same ID when present, else the single device
// that matches it in everything but the USB location. Nil when none, or when several match.
+ (nullable NSString *)deviceUIDMatchingSavedUID:(nullable NSString *)savedUID
                                       inDevices:(NSArray<NSDictionary<NSString *, NSString *> *> *)devices
                                       ambiguous:(BOOL * _Nullable)ambiguous;
+ (BOOL)portLooksLikeRadioCable:(NSString *)path;
+ (NSString *)nameForMode:(NSInteger)mode;
@end
NS_ASSUME_NONNULL_END
