#import "TX500ConnectionSupervisor.h"
#import "TX500StationCore.h"
#import <CoreAudio/CoreAudio.h>

static const NSTimeInterval kCheckInterval = 3.0;
static const NSUInteger kFailuresBeforeNotAnswering = 2;
// A sound chip on the bus without an audio device: how long to give macOS before asking for a
// restart, how long to wait for each restart to show, and how many to ask for.
static const double kSoundChipPatience = 5.0;
static const double kSoundChipRestartWait = 8.0;
static const NSUInteger kSoundChipRestartLimit = 3;

static NSArray<NSDictionary<NSString *, NSString *> *> *TX500SystemAudioDevices(BOOL input) {
    NSMutableArray *found = [NSMutableArray array];
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr || size < sizeof(AudioObjectID)) return found;
    NSMutableData *storage = [NSMutableData dataWithLength:size];
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, storage.mutableBytes) != noErr) return found;
    const AudioObjectID *devices = storage.bytes;
    NSUInteger count = size / sizeof(AudioObjectID);
    for (NSUInteger i = 0; i < count; i++) {
        AudioObjectPropertyAddress streams = {kAudioDevicePropertyStreams, input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput, kAudioObjectPropertyElementMain};
        UInt32 streamBytes = 0;
        if (AudioObjectGetPropertyDataSize(devices[i], &streams, 0, NULL, &streamBytes) != noErr || streamBytes == 0) continue;
        CFStringRef name = NULL, uid = NULL;
        UInt32 stringSize = sizeof(CFStringRef);
        AudioObjectPropertyAddress nameAddress = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        AudioObjectPropertyAddress uidAddress = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(devices[i], &nameAddress, 0, NULL, &stringSize, &name) != noErr) name = NULL;
        stringSize = sizeof(CFStringRef);
        if (AudioObjectGetPropertyData(devices[i], &uidAddress, 0, NULL, &stringSize, &uid) != noErr) uid = NULL;
        NSString *deviceName = name ? CFBridgingRelease(name) : nil;
        NSString *deviceUID = uid ? CFBridgingRelease(uid) : nil;
        if (deviceName.length && deviceUID.length) [found addObject:@{@"name": deviceName, @"uid": deviceUID}];
    }
    return found;
}

@interface TX500ConnectionSupervisor ()
@property (atomic, readwrite) TX500LinkState state;
@property (atomic, readwrite) uint64_t frequencyHz;
@property (atomic, readwrite) NSInteger mode;
@property (atomic, readwrite) BOOL audioPresent;
@property (atomic, readwrite, copy) NSString *audioName;
@property (atomic, readwrite, copy) NSString *audioUID;
@property (atomic, readwrite, copy) NSString *relocatedAudioUID;
@property (atomic, readwrite) BOOL audioAmbiguous;
@property (atomic, readwrite, copy) NSArray<NSString *> *ports;
@property (atomic, readwrite) TX500SoundChipRescue soundChipRescue;
@property (atomic, readwrite) NSUInteger soundChipRestarts;
@end

@implementation TX500ConnectionSupervisor {
    TX500StationCore *_core;
    dispatch_queue_t _queue;
    dispatch_source_t _timer;
    NSUInteger _failures;
    BOOL _havePorts;
    NSString *_lastSummary, *_lastAdvice, *_lastLogged, *_audioDiagnosis;
    double _soundChipWithoutAudioSince, _soundChipLastRestart; // < 0: not applicable
}

- (instancetype)initWithCore:(TX500StationCore *)core {
    if ((self = [super init])) {
        _core = core;
        _queue = dispatch_queue_create("com.lab599.connection-supervisor", DISPATCH_QUEUE_SERIAL);
        _selectedPort = @""; _audioName = @""; _audioUID = @""; _relocatedAudioUID = @""; _ports = @[];
        _lastSummary = @""; _lastAdvice = @""; _lastLogged = @""; _audioDiagnosis = @"";
        _portLister = ^NSArray<NSString *> * { return [TX500ConnectionSupervisor systemSerialPorts]; };
        _audioInputLister = ^NSArray<NSDictionary<NSString *, NSString *> *> * { return TX500SystemAudioDevices(YES); };
        _clock = ^double { return NSProcessInfo.processInfo.systemUptime; };
        _soundChipWithoutAudioSince = -1; _soundChipLastRestart = -1;
    }
    return self;
}
- (void)dealloc { if (_timer) dispatch_source_cancel(_timer); }

+ (NSArray<NSString *> *)systemSerialPorts {
    NSMutableArray<NSString *> *ports = [NSMutableArray array];
    for (NSString *name in [NSFileManager.defaultManager contentsOfDirectoryAtPath:@"/dev" error:NULL] ?: @[]) {
        NSString *lower = name.lowercaseString;
        if (![name hasPrefix:@"cu."] || [lower containsString:@"bluetooth"] || [lower containsString:@"debug"] || [lower containsString:@"wlan"]) continue;
        [ports addObject:[@"/dev/" stringByAppendingString:name]];
    }
    return [ports sortedArrayUsingSelector:@selector(localizedStandardCompare:)];
}
+ (NSArray<NSDictionary<NSString *, NSString *> *> *)systemAudioDevicesWithInput:(BOOL)input { return TX500SystemAudioDevices(input); }
// The parts of AppleUSBAudioEngine:<maker>:<product>:<location>:<streams>, or nil for any other form.
+ (NSDictionary<NSString *, NSString *> *)partsOfUSBAudioUID:(NSString *)uid {
    NSArray<NSString *> *parts = [uid componentsSeparatedByString:@":"];
    if (parts.count < 5 || ![parts.firstObject isEqualToString:@"AppleUSBAudioEngine"]) return nil;
    NSArray<NSString *> *identity = [parts subarrayWithRange:NSMakeRange(1, parts.count - 3)];
    return @{@"identity": [identity componentsJoinedByString:@":"], @"location": parts[parts.count - 2], @"streams": parts.lastObject};
}
+ (NSString *)deviceUIDMatchingSavedUID:(NSString *)savedUID inDevices:(NSArray<NSDictionary<NSString *, NSString *> *> *)devices ambiguous:(BOOL *)ambiguous {
    if (ambiguous) *ambiguous = NO;
    if (!savedUID.length) return nil;
    for (NSDictionary<NSString *, NSString *> *device in devices) if ([device[@"uid"] isEqual:savedUID]) return savedUID;
    NSDictionary<NSString *, NSString *> *saved = [self partsOfUSBAudioUID:savedUID];
    if (!saved) return nil;
    // The same physical interface can come back under another ID in two ways:
    //  - in another USB socket: same maker and product, another location;
    //  - in the same socket with its name unread ("Unknown USB Audio Device"), which a marginal
    //    USB connection produces: same location, another maker and product.
    // Failing both, a lone generic USB sound device is taken to be it. More than one candidate
    // at any step is never guessed between.
    NSMutableArray<NSString *> *sameIdentity = [NSMutableArray array], *sameSocket = [NSMutableArray array], *generic = [NSMutableArray array];
    for (NSDictionary<NSString *, NSString *> *device in devices) {
        NSString *uid = device[@"uid"];
        NSDictionary<NSString *, NSString *> *parts = uid.length ? [self partsOfUSBAudioUID:uid] : nil;
        if (!parts) continue;
        BOOL sameStreams = [parts[@"streams"] isEqual:saved[@"streams"]];
        if (sameStreams && [parts[@"identity"] isEqual:saved[@"identity"]]) [sameIdentity addObject:uid];
        if (sameStreams && [parts[@"location"] isEqual:saved[@"location"]]) [sameSocket addObject:uid];
        if ([parts[@"identity"] rangeOfString:@"USB Audio" options:NSCaseInsensitiveSearch].location != NSNotFound) [generic addObject:uid];
    }
    for (NSArray<NSString *> *candidates in @[sameIdentity, sameSocket, generic]) {
        if (candidates.count == 1) return candidates.firstObject;
        if (candidates.count > 1) { if (ambiguous) *ambiguous = YES; return nil; }
    }
    return nil;
}
+ (BOOL)portLooksLikeRadioCable:(NSString *)path {
    // USB serial adapters carry "usb" in their device name (usbserial, usbmodem, SLAB_USBtoUART,
    // wchusbserial); a paired headset's serial port does not.
    return [path.lastPathComponent.lowercaseString containsString:@"usb"];
}
+ (NSString *)nameForMode:(NSInteger)mode {
    NSDictionary<NSNumber *, NSString *> *names = @{@1: @"LSB", @2: @"USB", @3: @"CW", @4: @"FM", @5: @"AM", @6: @"DIG", @7: @"CW-R", @9: @"DIG-R"};
    return names[@(mode)] ?: @"";
}

#pragma mark Timer

- (void)start {
    @synchronized (self) {
        if (_timer) return;
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, _queue);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(timer, ^{ [weakSelf evaluate]; });
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                  (uint64_t)(kCheckInterval * NSEC_PER_SEC), (uint64_t)(0.3 * NSEC_PER_SEC));
        _timer = timer;
        dispatch_resume(timer);
    }
}
- (void)stop {
    @synchronized (self) {
        if (_timer) dispatch_source_cancel(_timer);
        _timer = nil;
    }
}

#pragma mark One pass

// The number inside a reply such as FA00007074000; or MD6; (nil without a usable reply).
- (NSNumber *)radioValue:(NSString *)command {
    NSString *reply = [_core query:command timeout:0.3 error:nil];
    if (reply.length < 4 || ![reply hasPrefix:[command substringToIndex:2]] || ![reply hasSuffix:@";"]) return nil;
    return @([[reply substringWithRange:NSMakeRange(2, reply.length - 3)] longLongValue]);
}

- (void)evaluate {
    // Serial ports.
    NSArray<NSString *> *ports = self.portLister ? self.portLister() : @[];
    BOOL portsDiffer = _havePorts && ![ports isEqual:self.ports];
    self.ports = ports; _havePorts = YES;
    if (portsDiffer) {
        void (^changed)(void) = self.portsChanged;
        if (changed) dispatch_async(dispatch_get_main_queue(), changed);
    }

    // The radio's sound device.
    NSString *wantedUID = self.radioAudioUID;
    NSString *audioName = @"", *audioUID = @"", *relocated = @"";
    BOOL ambiguous = NO;
    NSArray<NSDictionary<NSString *, NSString *> *> *inputs = self.audioInputLister ? self.audioInputLister() : @[];
    NSString *resolved = wantedUID.length ? [TX500ConnectionSupervisor deviceUIDMatchingSavedUID:wantedUID inDevices:inputs ambiguous:&ambiguous] : nil;
    for (NSDictionary<NSString *, NSString *> *device in inputs) {
        BOOL match = wantedUID.length ? [device[@"uid"] isEqual:resolved] :
            [device[@"name"] rangeOfString:@"USB Audio" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (match) { audioName = device[@"name"] ?: @""; audioUID = device[@"uid"] ?: @""; break; }
    }
    if (audioUID.length && wantedUID.length && ![audioUID isEqual:wantedUID]) relocated = audioUID;
    self.audioName = audioName; self.audioUID = audioUID;
    self.relocatedAudioUID = relocated; self.audioAmbiguous = ambiguous;
    if (audioUID.length) {
        _audioDiagnosis = @"";
    } else {
        NSMutableArray<NSString *> *seen = [NSMutableArray array];
        for (NSDictionary<NSString *, NSString *> *device in inputs) [seen addObject:[NSString stringWithFormat:@"%@ [%@]", device[@"name"], device[@"uid"]]];
        _audioDiagnosis = [NSString stringWithFormat:@" Looking for %@. Connected inputs: %@.", wantedUID.length ? wantedUID : @"a USB sound device",
                           seen.count ? [seen componentsJoinedByString:@"; "] : @"none"];
    }
    self.audioPresent = audioName.length > 0;

    // The radio itself.
    NSString *selected = self.selectedPort ?: @"";
    BOOL anyCable = NO;
    for (NSString *port in ports) if ([TX500ConnectionSupervisor portLooksLikeRadioCable:port]) { anyCable = YES; break; }
    TX500LinkState state = self.state;
    if (!anyCable) {
        state = TX500LinkNoCable;
    } else if (!selected.length || ![ports containsObject:selected] || ![TX500ConnectionSupervisor portLooksLikeRadioCable:selected]) {
        state = TX500LinkWrongPort;
    } else if (!_core.owner.length) {
        state = TX500LinkPaused;
    } else if (_core.ownsTX) {
        // Transmitting: leave the serial line to the station that is keyed. A radio that is
        // being keyed through CAT is plainly connected.
        state = TX500LinkConnected; _failures = 0;
    } else {
        NSNumber *frequency = [self radioValue:@"FA;"];
        if (frequency) {
            NSNumber *mode = [self radioValue:@"MD;"];
            self.frequencyHz = frequency.unsignedLongLongValue;
            if (mode) self.mode = mode.integerValue;
            state = TX500LinkConnected; _failures = 0;
        } else {
            _failures++;
            if (_failures >= kFailuresBeforeNotAnswering || state != TX500LinkConnected) state = TX500LinkNotAnswering;
            // A descriptor left over from before a replug or sleep never answers again: open a
            // new one after about ten seconds of silence, then once a minute.
            if (_failures == 3 || (_failures > 3 && _failures % 20 == 0)) [_core reopenTransportIfIdle];
        }
    }
    if (state != TX500LinkConnected) { self.frequencyHz = 0; self.mode = 0; }
    if (state != TX500LinkNotAnswering && state != TX500LinkConnected) _failures = 0;
    self.state = state;
    [self rescueSoundChipWithInputs:inputs];
    [self announceIfChanged];
}

#pragma mark A sound chip that did not start

- (void)say:(NSString *)line {
    void (^log)(NSString *) = self.logHandler;
    if (log) dispatch_async(dispatch_get_main_queue(), ^{ log(line); });
}

- (void)rescueSoundChipWithInputs:(NSArray<NSDictionary<NSString *, NSString *> *> *)inputs {
    uint32_t (^locate)(NSString *) = self.soundChipLocator;
    BOOL (^restart)(NSString *) = self.soundChipRestarter;
    NSString *port = self.selectedPort ?: @"";
    // Only with the radio's own cable selected and present, never on a tool screen (a firmware
    // or settings transfer may be running there) and never while transmitting.
    BOOL cable = self.state == TX500LinkConnected || self.state == TX500LinkNotAnswering;
    uint32_t location = 0;
    if (locate && restart && cable && !_core.ownsTX && !self.audioPresent && !self.audioAmbiguous) location = locate(port);
    if (location) {
        // The chip may be working under an ID the station profile does not name (the operator
        // chose another input). Then there is nothing to rescue.
        NSString *wanted = [NSString stringWithFormat:@"%x", location];
        for (NSDictionary<NSString *, NSString *> *device in inputs)
            if ([[device[@"uid"] componentsSeparatedByString:@":"] containsObject:wanted]) { location = 0; break; }
    }
    if (!location) {
        // Audio is there, or the chip left the bus (unplugged), or it is not our business.
        if (self.audioPresent && self.soundChipRestarts)
            [self say:[NSString stringWithFormat:@"The radio's sound chip started after %lu restart%@ by the app.",
                       (unsigned long)self.soundChipRestarts, self.soundChipRestarts == 1 ? @"" : @"s"]];
        _soundChipWithoutAudioSince = -1; _soundChipLastRestart = -1;
        self.soundChipRestarts = 0; self.soundChipRescue = TX500SoundChipRescueIdle;
        return;
    }
    double now = self.clock();
    if (_soundChipWithoutAudioSince < 0) _soundChipWithoutAudioSince = now;
    if (self.soundChipRescue == TX500SoundChipRescueGaveUp) return; // until it is replugged or starts
    self.soundChipRescue = TX500SoundChipRescueWorking;
    double waited = _soundChipLastRestart < 0 ? now - _soundChipWithoutAudioSince : now - _soundChipLastRestart;
    if (waited < (_soundChipLastRestart < 0 ? kSoundChipPatience : kSoundChipRestartWait)) return;
    if (self.soundChipRestarts >= kSoundChipRestartLimit) {
        self.soundChipRescue = TX500SoundChipRescueGaveUp;
        [self say:[NSString stringWithFormat:@"The radio's sound chip is on USB but did not start after %lu restarts by the app. Unplug and replug the USB cable.",
                   (unsigned long)kSoundChipRestartLimit]];
        return;
    }
    BOOL asked = restart(port);
    self.soundChipRestarts = self.soundChipRestarts + 1;
    _soundChipLastRestart = now;
    [self say:[NSString stringWithFormat:asked ?
        @"The radio's sound chip is on USB but macOS did not finish starting it. Asked macOS to set it up again (attempt %lu of %lu); no need to replug." :
        @"The radio's sound chip is on USB but did not start, and macOS refused the request to set it up again (attempt %lu of %lu).",
        (unsigned long)self.soundChipRestarts, (unsigned long)kSoundChipRestartLimit]];
}

- (void)announceIfChanged {
    NSString *summary = self.summary, *advice = self.advice;
    BOOL changed;
    NSString *logLine = nil;
    @synchronized (self) {
        // A sound device found in another socket changes nothing the operator reads, but the app
        // has to hear about it to update the station profile.
        NSString *shown = [summary stringByAppendingFormat:@"|%@", self.relocatedAudioUID ?: @""];
        changed = ![shown isEqual:_lastSummary] || ![advice isEqual:_lastAdvice];
        _lastSummary = shown; _lastAdvice = advice;
        // The log gets a line when the situation changes, not on every retune.
        NSString *situation = [NSString stringWithFormat:@"%ld/%d/%@/%@", (long)self.state, self.audioPresent ? 1 : 0, advice, _audioDiagnosis];
        if (![situation isEqual:_lastLogged]) {
            _lastLogged = situation;
            logLine = advice.length ? [NSString stringWithFormat:@"Station: %@. %@", summary, advice] : [NSString stringWithFormat:@"Station: %@.", summary];
            // With the sound device missing, say exactly what was looked for and what is there.
            if (self.state == TX500LinkConnected && _audioDiagnosis.length) logLine = [logLine stringByAppendingString:_audioDiagnosis];
        }
    }
    void (^stateChanged)(void) = self.stateChanged;
    void (^log)(NSString *) = self.logHandler;
    if ((changed && stateChanged) || (logLine && log)) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (logLine && log) log(logLine);
            if (changed && stateChanged) stateChanged();
        });
    }
}

#pragma mark Wording

- (BOOL)ready { return self.state == TX500LinkConnected && self.audioPresent; }
- (NSString *)summary {
    switch (self.state) {
        case TX500LinkUnknown: return @"Checking radio…";
        case TX500LinkNoCable: return @"No radio cable";
        case TX500LinkWrongPort: return @"Check CAT port";
        case TX500LinkPaused: return @"CAT paused on this screen";
        case TX500LinkNotAnswering: return @"Cable found, radio not answering";
        case TX500LinkConnected: break;
    }
    if (!self.audioPresent && self.soundChipRescue == TX500SoundChipRescueWorking) return @"Radio connected, starting its sound chip";
    if (!self.audioPresent) return self.audioAmbiguous ? @"Radio connected, choose its audio" : @"Radio connected, audio missing";
    uint64_t hz = self.frequencyHz;
    NSString *mode = [TX500ConnectionSupervisor nameForMode:self.mode];
    if (!hz) return @"Radio connected";
    return mode.length ? [NSString stringWithFormat:@"Radio connected · %.3f MHz %@", hz / 1e6, mode] :
        [NSString stringWithFormat:@"Radio connected · %.3f MHz", hz / 1e6];
}
- (NSString *)advice {
    NSString *selected = self.selectedPort ?: @"";
    switch (self.state) {
        case TX500LinkUnknown: return @"";
        case TX500LinkNoCable: return @"Connect the radio's CAT-USB cable. It is found by itself; there is no need to press Refresh.";
        case TX500LinkWrongPort:
            return selected.length && [self.ports containsObject:selected] ?
                [NSString stringWithFormat:@"The selected port (%@) is not a USB serial adapter. Choose the radio's port in the port menu.", selected.lastPathComponent] :
                @"A USB serial adapter is connected but not selected. Choose it in the port menu.";
        case TX500LinkPaused: return @"Firmware Update, Time Sync, Radio Screen, CAT Studio, Settings and Memory use the port by themselves. Open Station, FT8 or another operating screen to reconnect.";
        case TX500LinkNotAnswering:
            return [NSString stringWithFormat:@"Switch the radio on and set its CAT protocol menu to LAB599 at 9600 baud. Close other programs that use %@.", selected.lastPathComponent];
        case TX500LinkConnected: break;
    }
    if (self.audioPresent) return @"";
    if (self.audioAmbiguous) return @"More than one connected sound device looks like the radio's. Choose the radio's input in the station profile on the Station page.";
    if (self.soundChipRescue == TX500SoundChipRescueWorking) return @"The radio's sound chip is on USB but macOS has not finished starting it. The app is asking macOS to set it up again; this takes a few seconds and needs no replugging.";
    if (self.soundChipRescue == TX500SoundChipRescueGaveUp) return @"The radio's sound chip is on USB but did not start, even after the app asked macOS to set it up again. Unplug and replug the USB cable.";
    return @"The radio's sound device is not present. Unplug and replug the USB audio cable; if it still does not appear, try another USB port.";
}
@end
