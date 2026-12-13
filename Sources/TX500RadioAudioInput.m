#import "TX500RadioAudioInput.h"
#import "TX500AudioInputPrivacy.h"
#import <AudioToolbox/AudioToolbox.h>

static const double kSilenceBeforeReopen = 2.0;      // seconds without a buffer on a stream that had audio
static const double kGraceAfterOpen = 3.0;           // a USB codec can take a moment to deliver its first buffer
static const NSUInteger kReopensPerMinute = 3;
static const NSUInteger kPresentChecksBeforeReopen = 2;   // about a second for a returned device to settle

static NSError *TX500RadioAudioError(NSString *text) {
    return [NSError errorWithDomain:@"TX500RadioAudioInput" code:1 userInfo:@{NSLocalizedDescriptionKey: text}];
}

#pragma mark - Audio queue backend

@interface TX500AudioQueueCapture : NSObject {
@public
    AudioQueueRef _queue;
}
@property (atomic, copy, nullable) TX500RadioAudioHandler handler;
@end
@implementation TX500AudioQueueCapture
@end

static void TX500AudioQueueCaptureInput(void *userData, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp *startTime,
                                        UInt32 packetCount, const AudioStreamPacketDescription *packets) {
    (void)packetCount; (void)packets;
    TX500AudioQueueCapture *capture = (__bridge TX500AudioQueueCapture *)userData;
    UInt32 count = buffer->mAudioDataByteSize / (UInt32)sizeof(float);
    TX500RadioAudioHandler handler = capture.handler;
    if (count && handler) handler((const float *)buffer->mAudioData, count, startTime);
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL); // fails harmlessly once the queue is stopping
}

@interface TX500AudioQueueCaptureBackend : NSObject <TX500AudioCaptureBackend>
@end
@implementation TX500AudioQueueCaptureBackend
- (id)openDeviceUID:(NSString *)uid sampleRate:(double)sampleRate framesPerBuffer:(UInt32)frames
            handler:(TX500RadioAudioHandler)handler error:(NSError **)error {
    AudioStreamBasicDescription format = {0};
    format.mSampleRate = sampleRate; format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked;
    format.mBitsPerChannel = 32; format.mChannelsPerFrame = 1;
    format.mBytesPerFrame = sizeof(float); format.mBytesPerPacket = sizeof(float); format.mFramesPerPacket = 1;
    TX500AudioQueueCapture *capture = [TX500AudioQueueCapture new];
    capture.handler = handler;
    NSString *step = @"create the input queue";
    OSStatus status = AudioQueueNewInput(&format, TX500AudioQueueCaptureInput, (__bridge void *)capture, NULL, NULL, 0, &capture->_queue);
    if (status == noErr && ![uid isEqualToString:@"default"]) {
        step = @"select the device";
        CFStringRef device = (__bridge CFStringRef)uid;
        status = AudioQueueSetProperty(capture->_queue, kAudioQueueProperty_CurrentDevice, &device, sizeof(device));
    }
    for (int i = 0; status == noErr && i < 3; i++) {
        step = @"allocate buffers";
        AudioQueueBufferRef buffer = NULL;
        status = AudioQueueAllocateBuffer(capture->_queue, MAX(64u, frames) * (UInt32)sizeof(float), &buffer);
        if (status == noErr) status = AudioQueueEnqueueBuffer(capture->_queue, buffer, 0, NULL);
    }
    if (status == noErr) { step = @"start the input queue"; status = AudioQueueStart(capture->_queue, NULL); }
    if (status != noErr) {
        capture.handler = nil;
        if (capture->_queue) AudioQueueDispose(capture->_queue, true);
        if (error) *error = TX500RadioAudioError([NSString stringWithFormat:@"Could not %@ (%@).", step, TX500AudioStatusDescription(status)]);
        return nil;
    }
    return capture;
}
- (void)close:(id)token {
    TX500AudioQueueCapture *capture = token;
    if (![capture isKindOfClass:TX500AudioQueueCapture.class] || !capture->_queue) return;
    AudioQueueStop(capture->_queue, true);      // returns after the last callback
    capture.handler = nil;
    AudioQueueDispose(capture->_queue, true);
    capture->_queue = NULL;
}
- (BOOL)deviceIsPresent:(NSString *)uid {
    if ([uid isEqualToString:@"default"]) return YES;
    CFStringRef uidRef = (__bridge CFStringRef)uid;
    AudioDeviceID device = kAudioObjectUnknown;
    AudioValueTranslation translation = {&uidRef, sizeof(uidRef), &device, sizeof(device)};
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDeviceForUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = sizeof(translation);
    return AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, &translation) == noErr && device != kAudioObjectUnknown;
}
@end

#pragma mark - Model

@interface TX500RadioAudioSubscription ()
@property (nonatomic, readwrite, copy) NSString *deviceUID;
@property (nonatomic, readwrite) double sampleRate;
@property (nonatomic, copy) TX500RadioAudioHandler handler;
@end
@implementation TX500RadioAudioSubscription
@end

@implementation TX500RadioAudioStreamStatus
- (BOOL)audioIsArriving { return self.state == TX500AudioStreamRunning && self.secondsSinceAudio < 1.0; }
@end

// One device at one rate. Fields are guarded by @synchronized(the stream) where the audio thread
// touches them (generation, subscribers, lastAudioAt, anyAudio, levelDb), else by the owner's lock.
@interface TX500AudioStream : NSObject {
@public
    NSString *_uid;
    double _rate;
    UInt32 _frames;
    NSArray<TX500RadioAudioSubscription *> *_subscribers;
    id _token;
    NSUInteger _generation;
    TX500AudioStreamState _state;
    NSString *_detail;
    double _openedAt, _lastAudioAt, _levelDb, _power;
    BOOL _anyAudio, _sawAbsent;
    NSUInteger _restartCount, _presentChecks;
    NSMutableArray<NSNumber *> *_recentReopens;
}
@end
@implementation TX500AudioStream
@end

#pragma mark - Service

@implementation TX500RadioAudioInput {
    id<TX500AudioCaptureBackend> _backend;
    NSMutableDictionary<NSString *, TX500AudioStream *> *_streams;
    dispatch_queue_t _watchQueue;
    dispatch_source_t _timer;
}

+ (instancetype)sharedInput {
    static TX500RadioAudioInput *shared; static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [[TX500RadioAudioInput alloc] initWithBackend:[TX500AudioQueueCaptureBackend new]]; });
    return shared;
}
- (instancetype)initWithBackend:(id<TX500AudioCaptureBackend>)backend {
    if ((self = [super init])) {
        _backend = backend;
        _streams = [NSMutableDictionary dictionary];
        _watchQueue = dispatch_queue_create("com.lab599.radio-audio.watch", DISPATCH_QUEUE_SERIAL);
        _automaticChecks = YES;
        _clock = ^double { return NSProcessInfo.processInfo.systemUptime; };
        _permissionCheck = ^BOOL(NSError **error) { return TX500EnsureMicrophoneAccess(error); };
    }
    return self;
}
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }

static NSString *StreamKey(NSString *uid, double rate) { return [NSString stringWithFormat:@"%@|%.0f", uid, rate]; }
static NSString *StreamName(TX500AudioStream *stream) { return [NSString stringWithFormat:@"%.0f kHz from %@", stream->_rate / 1000.0, stream->_uid]; }

- (void)post:(NSArray<NSString *> *)lines changed:(BOOL)changed {
    void (^log)(NSString *) = self.logHandler;
    void (^statusChanged)(void) = self.statusChanged;
    if ((!lines.count || !log) && (!changed || !statusChanged)) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (log) for (NSString *line in lines) log([@"Radio audio: " stringByAppendingString:line]);
        if (changed && statusChanged) statusChanged();
    });
}

#pragma mark Audio thread

- (void)stream:(TX500AudioStream *)stream generation:(NSUInteger)generation
     delivered:(const float *)samples count:(UInt32)count timestamp:(const AudioTimeStamp *)timestamp {
    double sum = 0;
    for (UInt32 i = 0; i < count; i++) sum += (double)samples[i] * (double)samples[i];
    double power = count ? sum / (double)count : 0.0;
    double now = self.clock();
    NSArray<TX500RadioAudioSubscription *> *subscribers;
    @synchronized (stream) {
        if (generation != stream->_generation) return; // a buffer from a queue that has been replaced
        // The level is averaged over about a fifth of a second, so it reads the same whether the
        // buffers are 5 ms or 100 ms long.
        double weight = stream->_anyAudio ? MIN(1.0, ((double)count / stream->_rate) / 0.2) : 1.0;
        stream->_power += weight * (power - stream->_power);
        stream->_levelDb = stream->_power > 0 ? MAX(-120.0, 10.0 * log10(stream->_power)) : -120.0;
        stream->_lastAudioAt = now; stream->_anyAudio = YES;
        subscribers = stream->_subscribers;
    }
    for (TX500RadioAudioSubscription *subscription in subscribers) subscription.handler(samples, count, timestamp);
}

#pragma mark Opening

// Call with the lock held. A failed open leaves the stream "running" without a queue, so the
// watchdog tries again within its budget.
- (void)open:(TX500AudioStream *)stream now:(double)now {
    NSUInteger generation;
    @synchronized (stream) { generation = ++stream->_generation; stream->_anyAudio = NO; stream->_levelDb = -120.0; stream->_power = 0; }
    stream->_openedAt = now;
    stream->_state = TX500AudioStreamRunning;
    __weak typeof(self) weakSelf = self;
    NSError *failure = nil;
    stream->_token = [_backend openDeviceUID:stream->_uid sampleRate:stream->_rate framesPerBuffer:stream->_frames
        handler:^(const float *samples, UInt32 count, const AudioTimeStamp *timestamp) {
            [weakSelf stream:stream generation:generation delivered:samples count:count timestamp:timestamp];
        } error:&failure];
    stream->_detail = stream->_token ? @"" : (failure.localizedDescription ?: @"The sound device could not be opened.");
}
// Call with the lock held. NO when the budget for this minute is spent: the stream is then failed.
- (BOOL)reopen:(TX500AudioStream *)stream now:(double)now counted:(BOOL)counted {
    if (counted) {
        while (stream->_recentReopens.count && now - stream->_recentReopens.firstObject.doubleValue > 60.0) [stream->_recentReopens removeObjectAtIndex:0];
        if (stream->_recentReopens.count >= kReopensPerMinute) {
            stream->_state = TX500AudioStreamFailed; stream->_sawAbsent = NO;
            stream->_detail = @"Stopped after repeated failures. Unplug and replug the sound device, or stop and start listening.";
            return NO;
        }
        [stream->_recentReopens addObject:@(now)];
        stream->_restartCount++;
    } else {
        [stream->_recentReopens removeAllObjects];
    }
    [self open:stream now:now];
    return YES;
}

#pragma mark Subscribing

- (TX500RadioAudioSubscription *)subscribeToDeviceUID:(NSString *)uid sampleRate:(double)sampleRate
                                      framesPerBuffer:(UInt32)frames handler:(TX500RadioAudioHandler)handler error:(NSError **)error {
    if (!uid.length || sampleRate < 8000 || !handler) {
        if (error) *error = TX500RadioAudioError(@"No sound device is selected.");
        return nil;
    }
    BOOL (^permission)(NSError **) = self.permissionCheck;
    if (permission && !permission(error)) return nil;
    TX500RadioAudioSubscription *subscription = [TX500RadioAudioSubscription new];
    subscription.deviceUID = uid; subscription.sampleRate = sampleRate; subscription.handler = handler;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    id tokenToClose = nil;
    @synchronized (self) {
        NSString *key = StreamKey(uid, sampleRate);
        TX500AudioStream *stream = _streams[key];
        if (!stream) {
            stream = [TX500AudioStream new];
            stream->_uid = [uid copy]; stream->_rate = sampleRate; stream->_frames = frames;
            stream->_subscribers = @[]; stream->_detail = @""; stream->_levelDb = -120.0;
            stream->_recentReopens = [NSMutableArray array];
            _streams[key] = stream;
            double now = self.clock();
            if ([_backend deviceIsPresent:uid]) {
                [self open:stream now:now];
                if (!stream->_token) [lines addObject:[NSString stringWithFormat:@"%@ did not open: %@ Trying again.", StreamName(stream), stream->_detail]];
            } else {
                stream->_state = TX500AudioStreamWaitingForDevice;
                stream->_detail = @"The sound device is not present.";
                [lines addObject:[NSString stringWithFormat:@"%@ is not present; waiting for it.", uid]];
            }
        }
        else if (frames && frames < stream->_frames && stream->_state == TX500AudioStreamRunning) {
            // A consumer that needs shorter buffers (lower delay) than the stream delivers: reopen
            // it with those. Everyone gets the shorter buffers; no consumer depends on long ones.
            stream->_frames = frames;
            @synchronized (stream) { stream->_generation++; }
            tokenToClose = stream->_token; stream->_token = nil;
            [self reopen:stream now:self.clock() counted:NO];
        }
        @synchronized (stream) { stream->_subscribers = [stream->_subscribers arrayByAddingObject:subscription]; }
        [self startTimerIfNeeded];
    }
    if (tokenToClose) [_backend close:tokenToClose];
    [self post:lines changed:YES];
    return subscription;
}

- (void)unsubscribe:(TX500RadioAudioSubscription *)subscription {
    if (!subscription) return;
    id tokenToClose = nil;
    @synchronized (self) {
        NSString *key = StreamKey(subscription.deviceUID, subscription.sampleRate);
        TX500AudioStream *stream = _streams[key];
        if (!stream) return;
        BOOL empty;
        @synchronized (stream) {
            NSMutableArray *remaining = [stream->_subscribers mutableCopy];
            [remaining removeObjectIdenticalTo:subscription];
            stream->_subscribers = [remaining copy];
            empty = remaining.count == 0;
            if (empty) stream->_generation++; // late buffers go nowhere
        }
        if (empty) {
            tokenToClose = stream->_token; stream->_token = nil;
            [_streams removeObjectForKey:key];
            if (!_streams.count && _timer) { dispatch_source_cancel(_timer); _timer = nil; }
        }
    }
    // Closing waits for the audio thread, which must never be waited for under the lock.
    if (tokenToClose) [_backend close:tokenToClose];
    [self post:@[] changed:YES];
}

- (void)deviceUID:(NSString *)oldUID isNowUID:(NSString *)newUID {
    if (!oldUID.length || !newUID.length || [oldUID isEqualToString:newUID]) return;
    double now = self.clock();
    NSMutableArray *tokensToClose = [NSMutableArray array];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    @synchronized (self) {
        for (TX500AudioStream *stream in _streams.allValues) {
            if (![stream->_uid isEqualToString:oldUID]) continue;
            NSArray<TX500RadioAudioSubscription *> *subscribers;
            @synchronized (stream) { stream->_generation++; subscribers = stream->_subscribers; }
            if (stream->_token) { [tokensToClose addObject:stream->_token]; stream->_token = nil; }
            [_streams removeObjectForKey:StreamKey(oldUID, stream->_rate)];
            for (TX500RadioAudioSubscription *subscription in subscribers) subscription.deviceUID = newUID;
            TX500AudioStream *already = _streams[StreamKey(newUID, stream->_rate)];
            if (already) {
                // Someone already listens to the new ID at this rate: join them.
                @synchronized (already) { already->_subscribers = [already->_subscribers arrayByAddingObjectsFromArray:subscribers]; }
                @synchronized (stream) { stream->_subscribers = @[]; }
            } else {
                stream->_uid = [newUID copy];
                stream->_presentChecks = 0; stream->_sawAbsent = NO;
                _streams[StreamKey(newUID, stream->_rate)] = stream;
                if ([_backend deviceIsPresent:newUID]) {
                    [self reopen:stream now:now counted:NO];
                } else {
                    stream->_state = TX500AudioStreamWaitingForDevice;
                    stream->_detail = @"The sound device is not present.";
                }
            }
            [lines addObject:[NSString stringWithFormat:@"the sound device has a new ID; %.0f kHz listening continues on %@.", stream->_rate / 1000.0, newUID]];
        }
    }
    for (id token in tokensToClose) [_backend close:token];
    if (lines.count) [self post:lines changed:YES];
}

#pragma mark Status

- (TX500RadioAudioStreamStatus *)statusOf:(TX500AudioStream *)stream now:(double)now {
    TX500RadioAudioStreamStatus *status = [TX500RadioAudioStreamStatus new];
    status.deviceUID = stream->_uid; status.sampleRate = stream->_rate;
    status.state = stream->_state; status.restartCount = stream->_restartCount; status.detail = stream->_detail ?: @"";
    status.isOpen = stream->_token != nil;
    @synchronized (stream) {
        status.subscriberCount = stream->_subscribers.count;
        status.levelDb = stream->_anyAudio ? stream->_levelDb : -120.0;
        status.secondsSinceAudio = stream->_anyAudio ? MAX(0.0, now - stream->_lastAudioAt) : 1e9;
    }
    return status;
}
- (NSArray<TX500RadioAudioStreamStatus *> *)streamStatuses {
    double now = self.clock();
    NSMutableArray *statuses = [NSMutableArray array];
    @synchronized (self) { for (TX500AudioStream *stream in _streams.allValues) [statuses addObject:[self statusOf:stream now:now]]; }
    return statuses;
}
- (TX500RadioAudioStreamStatus *)statusForDeviceUID:(NSString *)uid sampleRate:(double)sampleRate {
    double now = self.clock();
    @synchronized (self) {
        TX500AudioStream *stream = _streams[StreamKey(uid, sampleRate)];
        return stream ? [self statusOf:stream now:now] : nil;
    }
}

#pragma mark Watchdog

- (void)startTimerIfNeeded {
    if (_timer || !self.automaticChecks) return;
    dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _watchQueue);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(timer, ^{ [weakSelf checkStreams]; });
    dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC), NSEC_PER_SEC, NSEC_PER_SEC / 10);
    _timer = timer;
    dispatch_resume(timer);
}

- (void)checkStreams {
    double now = self.clock();
    NSMutableArray *tokensToClose = [NSMutableArray array];
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    BOOL changed = NO;
    @synchronized (self) {
        for (TX500AudioStream *stream in _streams.allValues) {
            BOOL present = [_backend deviceIsPresent:stream->_uid];
            if (stream->_state == TX500AudioStreamRunning) {
                BOOL anyAudio; double lastAudio;
                @synchronized (stream) { anyAudio = stream->_anyAudio; lastAudio = stream->_lastAudioAt; }
                double quiet = anyAudio ? now - lastAudio : now - stream->_openedAt;
                if (quiet <= (anyAudio ? kSilenceBeforeReopen : kGraceAfterOpen)) continue;
                // Nothing is arriving. Retire the queue first; its late buffers are ignored.
                @synchronized (stream) { stream->_generation++; }
                if (stream->_token) { [tokensToClose addObject:stream->_token]; stream->_token = nil; }
                changed = YES;
                if (!present) {
                    stream->_state = TX500AudioStreamWaitingForDevice; stream->_presentChecks = 0;
                    stream->_detail = @"The sound device is not present.";
                    [lines addObject:[NSString stringWithFormat:@"%@ has gone; listening resumes by itself when it returns.", stream->_uid]];
                } else if ([self reopen:stream now:now counted:YES]) {
                    [lines addObject:[NSString stringWithFormat:@"no audio for %.0f s on %@; reopened it (%lu this minute).%@", quiet, StreamName(stream),
                                      (unsigned long)stream->_recentReopens.count, stream->_token ? @"" : [@" " stringByAppendingString:stream->_detail]]];
                } else {
                    [lines addObject:[NSString stringWithFormat:@"%@ keeps going silent. %@", StreamName(stream), stream->_detail]];
                }
            } else if (stream->_state == TX500AudioStreamWaitingForDevice) {
                if (!present) { stream->_presentChecks = 0; continue; }
                if (++stream->_presentChecks < kPresentChecksBeforeReopen) continue;
                stream->_presentChecks = 0; changed = YES;
                [self reopen:stream now:now counted:NO];
                [lines addObject:[NSString stringWithFormat:@"%@ is back; listening again.", stream->_uid]];
            } else { // failed: a replug is the operator's way of asking for another try
                if (!present) { stream->_sawAbsent = YES; continue; }
                if (!stream->_sawAbsent) continue;
                stream->_sawAbsent = NO; changed = YES;
                [self reopen:stream now:now counted:NO];
                [lines addObject:[NSString stringWithFormat:@"%@ was replugged; listening again.", stream->_uid]];
            }
        }
    }
    for (id token in tokensToClose) [_backend close:token];
    [self post:lines changed:changed];
}
@end
