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
@property (atomic, readonly, copy) NSArray<NSString *> *ports; // as last seen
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

+ (NSArray<NSString *> *)systemSerialPorts;
+ (BOOL)portLooksLikeRadioCable:(NSString *)path;
+ (NSString *)nameForMode:(NSInteger)mode;
@end
NS_ASSUME_NONNULL_END
