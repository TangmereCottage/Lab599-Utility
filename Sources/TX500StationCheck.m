#import "TX500StationCheck.h"
#import "TX500AudioInputPrivacy.h"
#import <AudioToolbox/AudioToolbox.h>

static NSString *const kStationCheckAtLaunchKey = @"TX500_StationCheckAtLaunch";

@implementation TX500StationCheckInputs
- (instancetype)init {
    if ((self = [super init])) {
        _linkAdvice = @""; _selectedPort = @""; _audioName = @""; _audioAdvice = @""; _modeName = @"";
        _callsign = @""; _grid = @""; _microphoneStatus = -1;
    }
    return self;
}
@end

@implementation TX500StationCheckItem
@end

@implementation TX500StationCheck

+ (TX500StationCheckItem *)item:(NSString *)title status:(TX500CheckStatus)status detail:(NSString *)detail fix:(NSString *)fix {
    TX500StationCheckItem *item = [TX500StationCheckItem new];
    item.title = title; item.status = status; item.detail = detail ?: @""; item.fix = fix ?: @"";
    return item;
}

+ (NSArray<TX500StationCheckItem *> *)itemsForInputs:(TX500StationCheckInputs *)input {
    NSMutableArray<TX500StationCheckItem *> *items = [NSMutableArray array];
    // Link states, as in TX500ConnectionSupervisor.h: 0 unknown, 1 no cable, 2 wrong port,
    // 3 paused, 4 not answering, 5 connected.
    NSInteger link = input.linkState;
    NSString *port = input.selectedPort.lastPathComponent ?: @"";

    if (link == 1) [items addObject:[self item:@"Radio cable" status:TX500CheckProblem detail:@"No USB serial adapter found" fix:input.linkAdvice]];
    else if (link == 2) [items addObject:[self item:@"Radio cable" status:TX500CheckProblem detail:@"A USB serial adapter is connected, but another port is selected" fix:input.linkAdvice]];
    else if (link == 0) [items addObject:[self item:@"Radio cable" status:TX500CheckNotChecked detail:@"Checking…" fix:@""]];
    else [items addObject:[self item:@"Radio cable" status:TX500CheckOK detail:port fix:@""]];

    if (link == 5) {
        NSString *where = input.frequencyHz ? [NSString stringWithFormat:@"Answering on %.3f MHz%@", input.frequencyHz / 1e6,
                                            input.modeName.length ? [@", " stringByAppendingString:input.modeName] : @""] : @"Answering";
        [items addObject:[self item:@"Radio" status:TX500CheckOK detail:where fix:@""]];
    } else if (link == 4) {
        [items addObject:[self item:@"Radio" status:TX500CheckProblem detail:@"No reply on the cable" fix:input.linkAdvice]];
    } else if (link == 3) {
        [items addObject:[self item:@"Radio" status:TX500CheckNotChecked detail:@"CAT is paused on this screen" fix:input.linkAdvice]];
    } else {
        [items addObject:[self item:@"Radio" status:TX500CheckNotChecked detail:link == 0 ? @"Checking…" : @"Needs the cable first" fix:@""]];
    }

    if (input.audioPresent) [items addObject:[self item:@"Radio sound device" status:TX500CheckOK detail:input.audioName fix:@""]];
    else [items addObject:[self item:@"Radio sound device" status:TX500CheckProblem detail:@"Not present" fix:input.audioAdvice]];

    switch (input.microphoneStatus) {
        case 3: [items addObject:[self item:@"Microphone permission" status:TX500CheckOK detail:@"Granted" fix:@""]]; break;
        case 0: [items addObject:[self item:@"Microphone permission" status:TX500CheckAdvisory detail:@"Not asked yet"
                                        fix:@"macOS files the radio's audio under Microphone. It asks the first time you start listening: choose Allow."]]; break;
        case 1: case 2: [items addObject:[self item:@"Microphone permission" status:TX500CheckProblem detail:@"Denied"
                                                fix:@"Open System Settings, Privacy & Security, Microphone, switch Lab599 Utility on, then quit and reopen the app. Without it the app hears silence."]]; break;
        default: [items addObject:[self item:@"Microphone permission" status:TX500CheckNotChecked detail:@"Could not be read" fix:@""]]; break;
    }

    for (TX500StationCheckItem *item in items) item.connection = YES; // cable, radio, sound device, permission

    if (input.audioProbeError.length) {
        [items addObject:[self item:@"Audio from the radio" status:TX500CheckProblem detail:input.audioProbeError fix:@"Check the sound device above and the microphone permission, then press Check Audio again."]];
    } else if (!input.audioLevelDb) {
        [items addObject:[self item:@"Audio from the radio" status:TX500CheckNotChecked detail:@"Press Check Audio to listen for one second" fix:@""]];
    } else {
        double level = input.audioLevelDb.doubleValue;
        NSString *reading = [NSString stringWithFormat:@"%.0f dB", level];
        if (level < -70) [items addObject:[self item:@"Audio from the radio" status:TX500CheckProblem detail:[@"Silence: " stringByAppendingString:reading]
                                                   fix:@"The sound device is there but nothing is coming from the radio. Is the radio on, is its audio cable seated, and is the microphone permission granted?"]];
        else if (level < -50) [items addObject:[self item:@"Audio from the radio" status:TX500CheckAdvisory detail:[@"Very quiet: " stringByAppendingString:reading]
                                                        fix:@"Decoding works best around -30 to -10 dB. Raise the radio's audio output level."]];
        else if (level > -3) [items addObject:[self item:@"Audio from the radio" status:TX500CheckAdvisory detail:[@"Too loud: " stringByAppendingString:reading]
                                                       fix:@"The input is close to clipping. Lower the radio's audio output level."]];
        else [items addObject:[self item:@"Audio from the radio" status:TX500CheckOK detail:reading fix:@""]];
    }

    NSString *clock = [NSString stringWithFormat:@"offset %+.3f s, within ±%.3f s", input.timeOffsetSeconds, input.timeUncertaintySeconds];
    if (input.timeTrust == 3) [items addObject:[self item:@"Time for FT8" status:TX500CheckOK detail:[@"Internet time, " stringByAppendingString:clock] fix:@""]];
    else if (input.timeTrust == 2) [items addObject:[self item:@"Time for FT8" status:TX500CheckOK detail:[@"Set from received FT8 stations, " stringByAppendingString:clock] fix:@""]];
    else if (input.timeTrust == 1) [items addObject:[self item:@"Time for FT8" status:TX500CheckAdvisory detail:[@"Running on the last calibration, " stringByAppendingString:clock]
                                                    fix:input.networkTimeEnabled ? @"Internet time has not been reached yet. FT8 still works while the clock holds." :
                                                        @"For a fresh time, tick \"Allow internet time synchronization (NTP)\" on the Time Sync screen, or let FT8 decode for a few cycles."]];
    else [items addObject:[self item:@"Time for FT8" status:TX500CheckProblem detail:@"No trusted time"
                                 fix:input.networkTimeEnabled ? @"Internet time could not be reached. Check the network, or let FT8 decode for a few cycles to set the clock from other stations." :
                                     @"Tick \"Allow internet time synchronization (NTP)\" on the Time Sync screen, or let FT8 decode for a few cycles."]];

    if (input.callsign.length && input.grid.length) [items addObject:[self item:@"Callsign and grid" status:TX500CheckOK detail:[NSString stringWithFormat:@"%@, %@", input.callsign, input.grid] fix:@""]];
    else if (!input.callsign.length) [items addObject:[self item:@"Callsign and grid" status:TX500CheckAdvisory detail:input.grid.length ? [@"No callsign; grid " stringByAppendingString:input.grid] : @"Neither is set"
                                                      fix:@"Receiving works without them. To transmit, enter them on the FT8 page or in Settings."]];
    else [items addObject:[self item:@"Callsign and grid" status:TX500CheckAdvisory detail:[input.callsign stringByAppendingString:@"; no grid"]
                                 fix:@"Enter your grid locator on the FT8 page or in Settings; it goes into your CQ and the logbook."]];

    if (input.modemAvailable) {
        [items addObject:[self item:@"VARA modem (Winlink)" status:input.modemAvailable.boolValue ? TX500CheckOK : TX500CheckAdvisory
                             detail:input.modemAvailable.boolValue ? (input.modemDetail ?: @"Built in") : @"Not built in"
                                fix:input.modemAvailable.boolValue ? @"" : (input.modemDetail ?: @"")]];
        [items addObject:[self item:@"Mail program (Winlink)" status:input.mailProgramPath.length ? TX500CheckOK : TX500CheckAdvisory
                             detail:input.mailProgramPath.length ? input.mailProgramPath : @"Pat is not installed"
                                fix:input.mailProgramPath.length ? @"" : @"Only needed for Winlink email. Get Pat from getpat.io."]];
    }
    return items;
}

+ (BOOL)hasProblem:(NSArray<TX500StationCheckItem *> *)items {
    for (TX500StationCheckItem *item in items) if (item.status == TX500CheckProblem) return YES;
    return NO;
}
+ (BOOL)hasConnectionProblem:(NSArray<TX500StationCheckItem *> *)items {
    for (TX500StationCheckItem *item in items) if (item.connection && item.status == TX500CheckProblem) return YES;
    return NO;
}
+ (NSInteger)microphoneStatus {
    // Looked up at run time, as elsewhere in the app, so tests need not link AVFoundation.
    Class capture = NSClassFromString(@"AVCaptureDevice");
    if (!capture || ![capture respondsToSelector:@selector(authorizationStatusForMediaType:)]) return -1;
    return [capture authorizationStatusForMediaType:@"soun"]; // AVMediaTypeAudio
}
@end

#pragma mark - Audio level probe

typedef struct { double sum; uint64_t count; } TX500ProbeTotals;

static void TX500ProbeInput(void *userData, AudioQueueRef queue, AudioQueueBufferRef buffer, const AudioTimeStamp *startTime,
                            UInt32 packetCount, const AudioStreamPacketDescription *packets) {
    (void)startTime; (void)packetCount; (void)packets;
    TX500ProbeTotals *totals = userData;
    const SInt16 *samples = buffer->mAudioData;
    UInt32 count = buffer->mAudioDataByteSize / (UInt32)sizeof(SInt16);
    double sum = 0;
    for (UInt32 i = 0; i < count; i++) { double v = samples[i]; sum += v * v; }
    totals->sum += sum; totals->count += count;
    AudioQueueEnqueueBuffer(queue, buffer, 0, NULL); // fails harmlessly once the queue is stopping
}

@implementation TX500AudioLevelProbe
+ (double)levelDbForSumOfSquares:(double)sum sampleCount:(uint64_t)count {
    if (!count || sum <= 0) return -120.0;
    double rms = sqrt(sum / (double)count) / 32768.0;
    return MAX(-120.0, 20.0 * log10(rms));
}
+ (void)measureDeviceUID:(NSString *)uid duration:(NSTimeInterval)seconds
              completion:(void (^)(NSNumber *, NSString *))completion {
    void (^finish)(NSNumber *, NSString *) = ^(NSNumber *level, NSString *error) {
        dispatch_async(dispatch_get_main_queue(), ^{ completion(level, error); });
    };
    if (!uid.length) { finish(nil, @"The radio's sound device is not present"); return; }
    AudioStreamBasicDescription format = {0};
    format.mSampleRate = 48000; format.mFormatID = kAudioFormatLinearPCM;
    format.mFormatFlags = kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked;
    format.mBitsPerChannel = 16; format.mChannelsPerFrame = 1; format.mBytesPerFrame = 2; format.mBytesPerPacket = 2; format.mFramesPerPacket = 1;
    TX500ProbeTotals *totals = calloc(1, sizeof(TX500ProbeTotals));
    AudioQueueRef queue = NULL;
    OSStatus status = AudioQueueNewInput(&format, TX500ProbeInput, totals, NULL, NULL, 0, &queue);
    if (status == noErr) {
        CFStringRef device = (__bridge CFStringRef)uid;
        status = AudioQueueSetProperty(queue, kAudioQueueProperty_CurrentDevice, &device, sizeof(device));
    }
    for (int i = 0; status == noErr && i < 3; i++) {
        AudioQueueBufferRef buffer = NULL;
        status = AudioQueueAllocateBuffer(queue, 9600, &buffer); // a tenth of a second each
        if (status == noErr) status = AudioQueueEnqueueBuffer(queue, buffer, 0, NULL);
    }
    if (status == noErr) status = AudioQueueStart(queue, NULL);
    if (status != noErr) {
        if (queue) AudioQueueDispose(queue, true);
        free(totals);
        finish(nil, [NSString stringWithFormat:@"The sound device could not be opened (%@)", TX500AudioStatusDescription(status)]);
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(MAX(0.2, seconds) * NSEC_PER_SEC)), dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        AudioQueueStop(queue, true);     // returns after the last callback
        AudioQueueDispose(queue, true);
        double level = [self levelDbForSumOfSquares:totals->sum sampleCount:totals->count];
        BOOL heardNothing = totals->count == 0;
        free(totals);
        if (heardNothing) finish(nil, @"The sound device delivered no audio at all");
        else finish(@(level), nil);
    });
}
@end

#pragma mark - Window

@implementation TX500StationCheckWindowController {
    NSStackView *_rows;
    NSTextField *_headline;
    NSButton *_audioButton, *_launchCheckbox;
    NSNumber *_audioLevel;
    NSString *_audioError;
    BOOL _probing;
}
- (instancetype)init {
    NSWindow *window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 600, 520)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable
        backing:NSBackingStoreBuffered defer:YES];
    if ((self = [self initWithWindow:window])) {
        window.title = @"Station Check";
        window.releasedWhenClosed = NO;
        window.minSize = NSMakeSize(480, 360);
        [window center];
        [window setFrameAutosaveName:@"TX500.StationCheckWindow"];

        _headline = [NSTextField wrappingLabelWithString:@""];
        _headline.font = [NSFont systemFontOfSize:15 weight:NSFontWeightSemibold];
        _rows = [NSStackView new];
        _rows.orientation = NSUserInterfaceLayoutOrientationVertical;
        _rows.alignment = NSLayoutAttributeLeading;
        _rows.spacing = 12;

        NSButton *again = [NSButton buttonWithTitle:@"Check Again" target:self action:@selector(checkAgain:)];
        _audioButton = [NSButton buttonWithTitle:@"Check Audio" target:self action:@selector(checkAudio:)];
        _audioButton.toolTip = @"Listens to the radio's sound device for one second and reports the level. Nothing is recorded or sent.";
        _launchCheckbox = [NSButton checkboxWithTitle:@"Open this window at launch when something is wrong" target:self action:@selector(launchChoiceChanged:)];
        _launchCheckbox.state = self.opensAtLaunchWhenNeeded ? NSControlStateValueOn : NSControlStateValueOff;
        NSView *spacer = [NSView new];
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView *buttons = [NSStackView stackViewWithViews:@[_launchCheckbox, spacer, _audioButton, again]];
        buttons.orientation = NSUserInterfaceLayoutOrientationHorizontal;
        buttons.spacing = 10;

        NSStackView *column = [NSStackView stackViewWithViews:@[_headline, _rows]];
        column.orientation = NSUserInterfaceLayoutOrientationVertical;
        column.alignment = NSLayoutAttributeLeading;
        column.spacing = 16;
        column.translatesAutoresizingMaskIntoConstraints = NO;
        buttons.translatesAutoresizingMaskIntoConstraints = NO;

        NSView *content = [NSView new];
        [content addSubview:column];
        [content addSubview:buttons];
        [NSLayoutConstraint activateConstraints:@[
            [column.topAnchor constraintEqualToAnchor:content.topAnchor constant:18],
            [column.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
            [column.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
            [_rows.widthAnchor constraintEqualToAnchor:column.widthAnchor],
            [buttons.topAnchor constraintGreaterThanOrEqualToAnchor:column.bottomAnchor constant:16],
            [buttons.leadingAnchor constraintEqualToAnchor:content.leadingAnchor constant:20],
            [buttons.trailingAnchor constraintEqualToAnchor:content.trailingAnchor constant:-20],
            [buttons.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-16]]];
        window.contentView = content;
    }
    return self;
}
- (BOOL)opensAtLaunchWhenNeeded {
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    return [defaults objectForKey:kStationCheckAtLaunchKey] ? [defaults boolForKey:kStationCheckAtLaunchKey] : YES;
}
- (void)launchChoiceChanged:(id)sender {
    (void)sender;
    [NSUserDefaults.standardUserDefaults setBool:_launchCheckbox.state == NSControlStateValueOn forKey:kStationCheckAtLaunchKey];
}
- (NSColor *)colorForStatus:(TX500CheckStatus)status {
    switch (status) {
        case TX500CheckOK: return NSColor.systemGreenColor;
        case TX500CheckAdvisory: return NSColor.systemOrangeColor;
        case TX500CheckProblem: return NSColor.systemRedColor;
        case TX500CheckNotChecked: break;
    }
    return NSColor.tertiaryLabelColor;
}
- (NSView *)rowForItem:(TX500StationCheckItem *)item {
    NSTextField *dot = [NSTextField labelWithString:@"●"];
    dot.textColor = [self colorForStatus:item.status];
    dot.font = [NSFont systemFontOfSize:13];
    [dot setContentHuggingPriority:NSLayoutPriorityRequired forOrientation:NSLayoutConstraintOrientationHorizontal];
    NSMutableAttributedString *line = [[NSMutableAttributedString alloc] initWithString:item.title
        attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13 weight:NSFontWeightSemibold], NSForegroundColorAttributeName: NSColor.labelColor}];
    if (item.detail.length) [line appendAttributedString:[[NSAttributedString alloc] initWithString:[@"   " stringByAppendingString:item.detail]
        attributes:@{NSFontAttributeName: [NSFont systemFontOfSize:13], NSForegroundColorAttributeName: NSColor.secondaryLabelColor}]];
    NSTextField *title = [NSTextField wrappingLabelWithString:@""];
    title.attributedStringValue = line;
    NSMutableArray<NSView *> *lines = [NSMutableArray arrayWithObject:title];
    if (item.fix.length) {
        NSTextField *fix = [NSTextField wrappingLabelWithString:item.fix];
        fix.font = [NSFont systemFontOfSize:12];
        fix.textColor = NSColor.labelColor;
        [lines addObject:fix];
    }
    NSStackView *text = [NSStackView stackViewWithViews:lines];
    text.orientation = NSUserInterfaceLayoutOrientationVertical;
    text.alignment = NSLayoutAttributeLeading;
    text.spacing = 3;
    NSStackView *row = [NSStackView stackViewWithViews:@[dot, text]];
    row.orientation = NSUserInterfaceLayoutOrientationHorizontal;
    row.alignment = NSLayoutAttributeTop;
    row.spacing = 8;
    return row;
}
- (void)refresh {
    if (!self.window.visible || !self.inputsProvider) return;
    TX500StationCheckInputs *inputs = self.inputsProvider();
    inputs.audioLevelDb = _audioLevel; inputs.audioProbeError = _audioError;
    NSArray<TX500StationCheckItem *> *items = [TX500StationCheck itemsForInputs:inputs];
    for (NSView *old in [_rows.arrangedSubviews copy]) { [_rows removeArrangedSubview:old]; [old removeFromSuperview]; }
    NSUInteger problems = 0, advisories = 0;
    for (TX500StationCheckItem *item in items) {
        if (item.status == TX500CheckProblem) problems++;
        if (item.status == TX500CheckAdvisory) advisories++;
        NSView *row = [self rowForItem:item];
        [_rows addArrangedSubview:row];
        [row.widthAnchor constraintEqualToAnchor:_rows.widthAnchor].active = YES;
    }
    _headline.stringValue = problems ? [NSString stringWithFormat:@"%lu thing%@ to fix before the station will work", (unsigned long)problems, problems == 1 ? @"" : @"s"] :
        advisories ? @"The station works. A few things are worth knowing." : @"The station is ready.";
    _audioButton.enabled = !_probing;
    _audioButton.title = _probing ? @"Listening…" : @"Check Audio";
}
- (void)showCheck {
    [self.window makeKeyAndOrderFront:nil];
    [self refresh];
}
- (void)checkAgain:(id)sender { (void)sender; [self refresh]; }
- (void)checkAudio:(id)sender {
    (void)sender;
    if (_probing) return;
    __weak typeof(self) weakSelf = self;
    // An undecided permission is asked for first; the listen then runs with the answer.
    if (TX500RequestMicrophoneAccessIfUndecided(^(BOOL granted) { (void)granted; [weakSelf runAudioProbe]; })) return;
    [self runAudioProbe];
}
- (void)runAudioProbe {
    NSString *uid = self.radioAudioUIDProvider ? self.radioAudioUIDProvider() : nil;
    _probing = YES; _audioLevel = nil; _audioError = nil;
    [self refresh];
    __weak typeof(self) weakSelf = self;
    [TX500AudioLevelProbe measureDeviceUID:uid ?: @"" duration:1.0 completion:^(NSNumber *level, NSString *error) {
        typeof(self) self = weakSelf; if (!self) return;
        self->_probing = NO; self->_audioLevel = level; self->_audioError = error;
        [self refresh];
    }];
}
@end
