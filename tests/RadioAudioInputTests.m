#import <Cocoa/Cocoa.h>
#import "TX500RadioAudioInput.h"
static NSUInteger checks;
static void Check(BOOL ok, NSString *why) { checks++; if (!ok) { fprintf(stderr, "FAIL: %s\n", why.UTF8String); exit(1); } }
static void Spin(void) { [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.03]]; }

// A simulated sound system: devices can be unplugged, refuse to open, or go silent on command.
@interface FakeCapture : NSObject
@property (copy) NSString *uid;
@property double rate;
@property (copy) TX500RadioAudioHandler handler;
@property BOOL closed;
@end
@implementation FakeCapture
@end
@interface FakeBackend : NSObject <TX500AudioCaptureBackend>
@property NSMutableSet<NSString *> *present;
@property NSMutableArray<FakeCapture *> *captures;   // every queue ever opened
@property BOOL refuseToOpen;
@property NSUInteger opens, closes;
@end
@implementation FakeBackend
- (instancetype)init { if ((self = [super init])) { _present = [NSMutableSet set]; _captures = [NSMutableArray array]; } return self; }
- (id)openDeviceUID:(NSString *)uid sampleRate:(double)sampleRate framesPerBuffer:(UInt32)frames handler:(TX500RadioAudioHandler)handler error:(NSError **)error {
    (void)frames;
    self.opens++;
    if (self.refuseToOpen) { if (error) *error = [NSError errorWithDomain:@"Fake" code:1 userInfo:@{NSLocalizedDescriptionKey: @"Busy."}]; return nil; }
    FakeCapture *capture = [FakeCapture new];
    capture.uid = uid; capture.rate = sampleRate; capture.handler = handler;
    [self.captures addObject:capture];
    return capture;
}
- (void)close:(id)token { self.closes++; ((FakeCapture *)token).closed = YES; }
- (BOOL)deviceIsPresent:(NSString *)uid { return [self.present containsObject:uid]; }
// The newest open queue for a device and rate delivers one buffer of a constant value.
- (BOOL)deliver:(float)value uid:(NSString *)uid rate:(double)rate {
    for (FakeCapture *capture in self.captures.reverseObjectEnumerator) {
        if (capture.closed || ![capture.uid isEqual:uid] || capture.rate != rate) continue;
        float samples[480]; for (int i = 0; i < 480; i++) samples[i] = value;
        capture.handler(samples, 480, NULL);
        return YES;
    }
    return NO;
}
@end

int main(void) {
    @autoreleasepool {
        NSString *radio = @"usb-radio";
        FakeBackend *backend = [FakeBackend new];
        [backend.present addObject:radio];
        TX500RadioAudioInput *input = [[TX500RadioAudioInput alloc] initWithBackend:backend];
        input.automaticChecks = NO;
        __block double now = 100.0;
        input.clock = ^double { return now; };
        __block BOOL permitted = YES;
        input.permissionCheck = ^BOOL(NSError **error) {
            if (!permitted && error) *error = [NSError errorWithDomain:@"Fake" code:2 userInfo:@{NSLocalizedDescriptionKey: @"Microphone access is off."}];
            return permitted;
        };
        NSMutableArray<NSString *> *log = [NSMutableArray array];
        __block NSUInteger changes = 0;
        input.logHandler = ^(NSString *line) { [log addObject:line]; };
        input.statusChanged = ^{ changes++; };

        // Permission and bad requests.
        NSError *error = nil;
        permitted = NO;
        Check(![input subscribeToDeviceUID:radio sampleRate:48000 framesPerBuffer:480 handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)n; (void)t; } error:&error]
              && [error.localizedDescription containsString:@"Microphone"] && backend.opens == 0, @"Without the microphone permission nothing is opened");
        permitted = YES;
        Check(![input subscribeToDeviceUID:@"" sampleRate:48000 framesPerBuffer:480 handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)n; (void)t; } error:&error], @"A subscription needs a device");

        // Sharing.
        __block NSUInteger a = 0, b = 0, c = 0; __block float lastA = 0;
        TX500RadioAudioSubscription *subA = [input subscribeToDeviceUID:radio sampleRate:48000 framesPerBuffer:480
            handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)t; a += n; lastA = s[0]; } error:&error];
        Check(subA != nil && backend.opens == 1, @"The first subscriber opens the device");
        TX500RadioAudioSubscription *subB = [input subscribeToDeviceUID:radio sampleRate:48000 framesPerBuffer:480
            handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)t; b += n; } error:&error];
        Check(subB != nil && backend.opens == 1, @"A second subscriber at the same rate shares the stream");
        TX500RadioAudioSubscription *subC = [input subscribeToDeviceUID:radio sampleRate:12000 framesPerBuffer:1200
            handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)t; c += n; } error:&error];
        Check(subC != nil && backend.opens == 2 && input.streamStatuses.count == 2, @"Another rate gets a stream of its own");
        [backend deliver:0.1f uid:radio rate:48000];
        Check(a == 480 && b == 480 && c == 0 && fabsf(lastA - 0.1f) < 1e-6f, @"A buffer reaches every subscriber of its stream, and only them");
        TX500RadioAudioStreamStatus *status = [input statusForDeviceUID:radio sampleRate:48000];
        Check(status.audioIsArriving && status.subscriberCount == 2 && fabs(status.levelDb + 20.0) < 0.01, @"Status shows audio arriving at -20 dB for two subscribers");
        Check(![input statusForDeviceUID:radio sampleRate:12000].audioIsArriving, @"The quiet stream does not claim audio");
        [input unsubscribe:subB];
        Check(backend.closes == 0, @"The stream stays open while someone still listens");
        [backend deliver:0.1f uid:radio rate:48000];
        Check(a == 960 && b == 480, @"An unsubscribed consumer hears nothing more");

        // A consumer that needs shorter buffers gets them for the whole stream.
        NSUInteger opensForBuffers = backend.opens, closesForBuffers = backend.closes;
        TX500RadioAudioSubscription *subFast = [input subscribeToDeviceUID:radio sampleRate:48000 framesPerBuffer:256
            handler:^(const float *s2, UInt32 n, const AudioTimeStamp *t) { (void)s2; (void)n; (void)t; } error:&error];
        Check(subFast != nil && backend.opens == opensForBuffers + 1 && backend.closes == closesForBuffers + 1, @"Asking for shorter buffers reopens the stream once");
        [backend deliver:0.1f uid:radio rate:48000];
        Check(a == 1440, @"and the earlier subscriber keeps receiving audio");
        TX500RadioAudioSubscription *subSlow = [input subscribeToDeviceUID:radio sampleRate:48000 framesPerBuffer:4800
            handler:^(const float *s2, UInt32 n, const AudioTimeStamp *t) { (void)s2; (void)n; (void)t; } error:&error];
        Check(subSlow != nil && backend.opens == opensForBuffers + 1, @"Asking for longer buffers changes nothing");
        [input unsubscribe:subFast]; [input unsubscribe:subSlow];
        Check([input statusForDeviceUID:radio sampleRate:48000].restartCount == 0, @"A reopen for buffer size is not a failure");
        Spin(); [log removeAllObjects];

        // A stall: no audio for more than two seconds on a stream that had audio.
        [backend deliver:0.1f uid:radio rate:12000];
        now += 1.5; [input checkStreams];
        Check(backend.opens == 3, @"A second and a half of quiet is not a stall");
        now += 1.0; [backend deliver:0.1f uid:radio rate:12000]; // the 12 kHz stream keeps going
        [input checkStreams]; Spin();
        Check(backend.opens == 4 && backend.closes == 2, @"After two seconds of silence only the silent stream is reopened");
        Check([input statusForDeviceUID:radio sampleRate:48000].restartCount == 1 && [log.lastObject containsString:@"reopened"], @"The reopen is counted and logged");
        FakeCapture *retired = backend.captures[0];
        NSUInteger before = a;
        retired.handler((float[480]){0}, 480, NULL);
        Check(a == before, @"A late buffer from the replaced queue is ignored");
        [backend deliver:0.2f uid:radio rate:48000];
        Check(a == before + 480 && fabsf(lastA - 0.2f) < 1e-6f, @"The subscriber hears the new queue without subscribing again");

        // It keeps stalling: three reopens a minute, then it stops and says so.
        for (int i = 0; i < 2; i++) { now += 3.5; [backend deliver:0.1f uid:radio rate:12000]; [input checkStreams]; }
        Check(backend.opens == 6 && [input statusForDeviceUID:radio sampleRate:48000].state == TX500AudioStreamRunning, @"The second and third reopen are still tried");
        now += 3.5; [backend deliver:0.1f uid:radio rate:12000]; [input checkStreams]; Spin();
        status = [input statusForDeviceUID:radio sampleRate:48000];
        Check(backend.opens == 6 && status.state == TX500AudioStreamFailed && [status.detail containsString:@"repeated failures"], @"The fourth stall in a minute stops the stream with a reason");
        now += 10; [backend deliver:0.1f uid:radio rate:12000]; [input checkStreams];
        Check(backend.opens == 6, @"A stopped stream is left alone");
        // A replug is the operator asking for another try.
        [backend.present removeObject:radio]; [input checkStreams];
        [backend.present addObject:radio]; [input checkStreams]; Spin();
        Check(backend.opens >= 7 && [input statusForDeviceUID:radio sampleRate:48000].state == TX500AudioStreamRunning, @"Unplugging and replugging starts it again");
        [backend deliver:0.3f uid:radio rate:48000];
        Check(fabsf(lastA - 0.3f) < 1e-6f, @"and the subscriber hears it");

        // The device is unplugged while everything is running.
        NSUInteger opensBefore = backend.opens;
        [backend deliver:0.1f uid:radio rate:12000];
        [backend.present removeObject:radio];
        now += 2.5; [input checkStreams]; Spin();
        Check([input statusForDeviceUID:radio sampleRate:48000].state == TX500AudioStreamWaitingForDevice &&
              [input statusForDeviceUID:radio sampleRate:12000].state == TX500AudioStreamWaitingForDevice && backend.opens == opensBefore, @"Unplugged: both streams wait, nothing is reopened");
        now += 30; [input checkStreams]; [input checkStreams];
        Check(backend.opens == opensBefore, @"While it is gone, nothing is tried");
        [backend.present addObject:radio];
        now += 1; [input checkStreams];
        Check(backend.opens == opensBefore, @"A returned device is given a moment to settle");
        now += 1; [input checkStreams]; Spin();
        Check(backend.opens == opensBefore + 2 && [log.lastObject containsString:@"back"], @"Then both streams reopen and the log says so");
        NSUInteger cBefore = c;
        [backend deliver:0.1f uid:radio rate:12000]; [backend deliver:0.4f uid:radio rate:48000];
        Check(c == cBefore + 480 && fabsf(lastA - 0.4f) < 1e-6f, @"Both subscribers hear audio again, still on their original subscriptions");
        Check([input statusForDeviceUID:radio sampleRate:12000].restartCount == 0, @"Waiting for a replug does not count as a failure");

        // Subscribing before the device exists.
        __block NSUInteger d = 0;
        TX500RadioAudioSubscription *subD = [input subscribeToDeviceUID:@"not-yet" sampleRate:48000 framesPerBuffer:480
            handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)t; d += n; } error:&error];
        Check(subD != nil && [input statusForDeviceUID:@"not-yet" sampleRate:48000].state == TX500AudioStreamWaitingForDevice, @"A device that is not there yet is waited for");
        [backend.present addObject:@"not-yet"];
        [input checkStreams]; [input checkStreams];
        Check([backend deliver:0.1f uid:@"not-yet" rate:48000] && d == 480, @"When it appears, audio flows");

        // The same interface under a new ID (another USB socket): listening follows it.
        __block NSUInteger f = 0;
        [backend.present addObject:@"socket-1"];
        TX500RadioAudioSubscription *subF = [input subscribeToDeviceUID:@"socket-1" sampleRate:48000 framesPerBuffer:480
            handler:^(const float *s2, UInt32 n, const AudioTimeStamp *t) { (void)s2; (void)t; f += n; } error:&error];
        [backend deliver:0.1f uid:@"socket-1" rate:48000];
        [backend.present removeObject:@"socket-1"]; [backend.present addObject:@"socket-2"];
        NSUInteger opensBeforeMove = backend.opens;
        [input deviceUID:@"socket-1" isNowUID:@"socket-2"]; Spin();
        Check(backend.opens == opensBeforeMove + 1 && [input statusForDeviceUID:@"socket-1" sampleRate:48000] == nil &&
              [input statusForDeviceUID:@"socket-2" sampleRate:48000].state == TX500AudioStreamRunning, @"The stream moves to the new ID and reopens there");
        Check([backend deliver:0.1f uid:@"socket-2" rate:48000] && f == 960 && [subF.deviceUID isEqual:@"socket-2"], @"The subscriber hears the device at its new ID without subscribing again");
        Check([log.lastObject containsString:@"new ID"], @"The move is logged");
        [input deviceUID:@"socket-2" isNowUID:@"socket-2"]; [input deviceUID:@"nobody" isNowUID:@"socket-3"];
        Check([input statusForDeviceUID:@"socket-2" sampleRate:48000].subscriberCount == 1, @"A move that changes nothing, or concerns no stream, does nothing");
        NSUInteger closesBeforeF = backend.closes;
        [input unsubscribe:subF];
        Check(backend.closes == closesBeforeF + 1 && [input statusForDeviceUID:@"socket-2" sampleRate:48000] == nil, @"Unsubscribing after a move closes the moved stream");

        // A device that is present but will not open.
        backend.refuseToOpen = YES;
        [backend.present addObject:@"stubborn"];
        TX500RadioAudioSubscription *subE = [input subscribeToDeviceUID:@"stubborn" sampleRate:48000 framesPerBuffer:480
            handler:^(const float *s, UInt32 n, const AudioTimeStamp *t) { (void)s; (void)n; (void)t; } error:&error];
        Check(subE != nil && [[input statusForDeviceUID:@"stubborn" sampleRate:48000].detail containsString:@"Busy"], @"A device that will not open is reported with the reason");
        for (int i = 0; i < 6; i++) {
            now += 3.5;
            // The healthy streams keep delivering meanwhile.
            [backend deliver:0.1f uid:radio rate:48000]; [backend deliver:0.1f uid:radio rate:12000]; [backend deliver:0.1f uid:@"not-yet" rate:48000];
            [input checkStreams];
        }
        Check([input statusForDeviceUID:@"stubborn" sampleRate:48000].state == TX500AudioStreamFailed, @"and given up on after a few tries");
        backend.refuseToOpen = NO;

        // Closing.
        NSUInteger closesBefore = backend.closes;
        [input unsubscribe:subA]; [input unsubscribe:subC]; [input unsubscribe:subD]; [input unsubscribe:subE]; [input unsubscribe:subE];
        Spin();
        Check(input.streamStatuses.count == 0 && backend.closes == closesBefore + 3, @"The last unsubscribe closes each stream, once");
        Check(changes > 0 && log.count >= 6, @"State changes and log lines reached the main queue");
        for (NSString *line in log) Check([line hasPrefix:@"Radio audio: "], @"Every log line says where it comes from");

        printf("PASS: shared radio audio input (%lu checks)\n", (unsigned long)checks);
    }
    return 0;
}
