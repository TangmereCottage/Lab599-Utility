#import <Foundation/Foundation.h>
#import <CoreAudio/CoreAudio.h>
NS_ASSUME_NONNULL_BEGIN

// One owner for audio coming from the radio (or any other input device).
//
// A consumer subscribes to a device at a sample rate and receives mono float samples with the
// system's timestamps. Everyone who asks for the same device and rate shares one stream, which
// opens with the first subscriber and closes with the last. macOS does the sample-rate
// conversion, exactly as when an engine opens its own audio queue.
//
// What subscribers no longer have to do themselves:
//  - notice that audio has stopped arriving (the stream is reopened, a few times a minute at most);
//  - notice that the device was unplugged, and pick it up again when it returns;
//  - ask for the microphone permission.
// A subscription stays valid through all of that: audio simply resumes.

typedef void (^TX500RadioAudioHandler)(const float *samples, UInt32 count, const AudioTimeStamp * _Nullable timestamp);

typedef NS_ENUM(NSInteger, TX500AudioStreamState) {
    TX500AudioStreamRunning = 0,        // open; audio is arriving or has only just been asked for
    TX500AudioStreamWaitingForDevice,   // the device is not present; reopens by itself when it returns
    TX500AudioStreamFailed              // gave up after repeated failures; retried when the device reappears
};

// The part that talks to the sound system. The app uses audio queues; tests use a simulated device.
@protocol TX500AudioCaptureBackend <NSObject>
- (nullable id)openDeviceUID:(NSString *)uid sampleRate:(double)sampleRate framesPerBuffer:(UInt32)frames
                     handler:(TX500RadioAudioHandler)handler error:(NSError **)error;   // returns a token
- (void)close:(id)token;                 // returns after the last handler call for that token
- (BOOL)deviceIsPresent:(NSString *)uid;
@end

@interface TX500RadioAudioSubscription : NSObject
@property (nonatomic, readonly, copy) NSString *deviceUID;
@property (nonatomic, readonly) double sampleRate;
@end

@interface TX500RadioAudioStreamStatus : NSObject
@property (nonatomic, copy) NSString *deviceUID;
@property (nonatomic) double sampleRate;
@property (nonatomic) TX500AudioStreamState state;
@property (nonatomic) NSUInteger subscriberCount, restartCount;
@property (nonatomic) double levelDb;              // of the latest buffer; -120 when none
@property (nonatomic) double secondsSinceAudio;    // large when none has arrived since opening
@property (nonatomic, copy) NSString *detail;      // "" or the reason for the current state
@property (nonatomic) BOOL isOpen;                 // a queue is open on the device right now
@property (nonatomic, readonly) BOOL audioIsArriving;   // running, with a buffer in the last second
@end

@interface TX500RadioAudioInput : NSObject
+ (instancetype)sharedInput;                                    // audio queues
- (instancetype)initWithBackend:(id<TX500AudioCaptureBackend>)backend;

// Never nil for a named device once the microphone permission is granted: a device that is not
// present yet is waited for. The handler runs on an audio thread; do not unsubscribe from inside it.
- (nullable TX500RadioAudioSubscription *)subscribeToDeviceUID:(NSString *)uid sampleRate:(double)sampleRate
                                               framesPerBuffer:(UInt32)frames handler:(TX500RadioAudioHandler)handler
                                                         error:(NSError **)error;
- (void)unsubscribe:(TX500RadioAudioSubscription *)subscription;

// The same physical device is now known under another ID (the radio's interface moved to
// another USB socket, or came back under another name). Every stream on the old ID carries on
// with the new one, subscribers included; they do not subscribe again. The caller decides that
// the two IDs are the same device; this class never guesses.
- (void)deviceUID:(NSString *)oldUID isNowUID:(NSString *)newUID;

- (NSArray<TX500RadioAudioStreamStatus *> *)streamStatuses;
- (nullable TX500RadioAudioStreamStatus *)statusForDeviceUID:(NSString *)uid sampleRate:(double)sampleRate;

@property (atomic, copy, nullable) void (^logHandler)(NSString *message);   // main queue; one line per event
@property (atomic, copy, nullable) void (^statusChanged)(void);             // main queue; a stream changed state

// The watchdog pass. A timer runs it every second while anything is subscribed; tests call it.
- (void)checkStreams;
@property (atomic, copy) double (^clock)(void);   // seconds, monotonic; replaceable for tests
@property (atomic, copy) BOOL (^permissionCheck)(NSError **error);   // replaceable for tests
@property (atomic) BOOL automaticChecks;         // YES by default; tests turn the timer off and call checkStreams
@end
NS_ASSUME_NONNULL_END
