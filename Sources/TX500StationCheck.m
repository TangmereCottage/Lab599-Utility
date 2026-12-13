#import "TX500StationCheck.h"
#import "TX500RadioAudioInput.h"
#import "TX500AudioInputPrivacy.h"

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
        [items addObject:[self item:@"Audio from the radio" status:TX500CheckProblem detail:input.audioProbeError fix:@"Check the sound device and the microphone permission above. Listening resumes by itself once they are right."]];
    } else if (!input.audioLevelDb) {
        [items addObject:[self item:@"Audio from the radio" status:TX500CheckNotChecked detail:@"Listening…" fix:@""]];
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

#pragma mark - Window

@implementation TX500StationCheckWindowController {
    NSStackView *_rows;
    NSTextField *_headline;
    NSButton *_launchCheckbox;
    TX500RadioAudioSubscription *_listening;
    NSString *_listeningUID, *_listenError;
    NSTimer *_liveTimer;
    NSString *_shownSignature;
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
        _launchCheckbox = [NSButton checkboxWithTitle:@"Open this window at launch when something is wrong" target:self action:@selector(launchChoiceChanged:)];
        _launchCheckbox.state = self.opensAtLaunchWhenNeeded ? NSControlStateValueOn : NSControlStateValueOff;
        NSView *spacer = [NSView new];
        [spacer setContentHuggingPriority:1 forOrientation:NSLayoutConstraintOrientationHorizontal];
        NSStackView *buttons = [NSStackView stackViewWithViews:@[_launchCheckbox, spacer, again]];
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
        [NSNotificationCenter.defaultCenter addObserver:self selector:@selector(checkWindowWillClose:) name:NSWindowWillCloseNotification object:window];
    }
    return self;
}
- (void)dealloc {
    [NSNotificationCenter.defaultCenter removeObserver:self];
    [_liveTimer invalidate];
    if (_listening) [TX500RadioAudioInput.sharedInput unsubscribe:_listening];
}

#pragma mark Live audio

// Listens only while the window is open. Nothing is recorded: the samples are measured for
// their level by the shared input and otherwise dropped.
- (void)updateListening {
    NSString *uid = self.window.visible && self.radioAudioUIDProvider ? self.radioAudioUIDProvider() : nil;
    TX500RadioAudioInput *audio = TX500RadioAudioInput.sharedInput;
    if (_listening && ![_listeningUID isEqual:uid ?: @""]) {
        [audio unsubscribe:_listening];
        _listening = nil; _listeningUID = nil;
    }
    if (!uid.length) { _listenError = self.window.visible ? @"The radio's sound device is not present" : nil; return; }
    if (_listening) { _listenError = nil; return; }
    // An undecided microphone permission is asked for by this call; the next pass picks up the answer.
    NSError *failure = nil;
    _listening = [audio subscribeToDeviceUID:uid sampleRate:48000 framesPerBuffer:4800
                                     handler:^(const float *samples, UInt32 count, const AudioTimeStamp *timestamp) { (void)samples; (void)count; (void)timestamp; }
                                       error:&failure];
    _listeningUID = _listening ? [uid copy] : nil;
    _listenError = _listening ? nil : (failure.localizedDescription ?: @"The sound device could not be opened");
}
- (void)stopListening {
    [_liveTimer invalidate]; _liveTimer = nil;
    if (_listening) [TX500RadioAudioInput.sharedInput unsubscribe:_listening];
    _listening = nil; _listeningUID = nil; _listenError = nil;
}
- (void)checkWindowWillClose:(NSNotification *)notification { (void)notification; [self stopListening]; }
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
    [self updateListening];
    TX500StationCheckInputs *inputs = self.inputsProvider();
    TX500RadioAudioStreamStatus *stream = _listening ? [TX500RadioAudioInput.sharedInput statusForDeviceUID:_listeningUID sampleRate:48000] : nil;
    if (_listenError.length) inputs.audioProbeError = _listenError;
    else if (stream.audioIsArriving) inputs.audioLevelDb = @(stream.levelDb);
    else if (stream && stream.state == TX500AudioStreamWaitingForDevice) inputs.audioProbeError = @"The sound device has gone; listening resumes when it returns";
    else if (stream && stream.state == TX500AudioStreamFailed) inputs.audioProbeError = @"No audio is arriving from the sound device";
    else if (stream && stream.secondsSinceAudio > 4.0 && stream.detail.length) inputs.audioProbeError = stream.detail;
    NSArray<TX500StationCheckItem *> *items = [TX500StationCheck itemsForInputs:inputs];
    // The live timer calls this twice a second: rebuild the rows only when something changed.
    NSMutableString *signature = [NSMutableString string];
    for (TX500StationCheckItem *item in items) [signature appendFormat:@"%ld|%@|%@\n", (long)item.status, item.detail, item.fix];
    if ([signature isEqualToString:_shownSignature ?: @""]) return;
    _shownSignature = [signature copy];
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
}
- (void)showCheck {
    [self.window makeKeyAndOrderFront:nil];
    _shownSignature = nil;
    [self refresh];
    if (!_liveTimer) {
        __weak typeof(self) weakSelf = self;
        _liveTimer = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer *timer) { (void)timer; [weakSelf refresh]; }];
    }
}
- (void)checkAgain:(id)sender { (void)sender; _shownSignature = nil; [self refresh]; }
@end
