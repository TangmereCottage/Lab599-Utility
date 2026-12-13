#import "TX500WinlinkController.h"
#import "TX500XaraModem.h"
#import "TX500AudioInputPrivacy.h"
#import <CoreAudio/CoreAudio.h>
#import <WebKit/WebKit.h>

static NSString *const kWinlinkCallKey=@"TX500_WinlinkCallsign";
static NSString *const kWinlinkBandwidthKey=@"TX500_WinlinkBandwidth";
static NSString *const kWinlinkCaptureKey=@"TX500_WinlinkCaptureUID";
static NSString *const kWinlinkPlaybackKey=@"TX500_WinlinkPlaybackUID";
static NSString *const kWinlinkPatPathKey=@"TX500_WinlinkPatPath";
static const uint16_t kWinlinkWebPort=8073; // xara's own display; 8080 is left for a separately run monitor
static const uint16_t kWinlinkMailPort=8075; // Pat's mailbox pages, for this app only
static NSString *const kWinlinkRigName=@"lab599";

// CoreAudio devices with streams in the wanted direction, as @{@"name":…, @"uid":…}.
static NSArray<NSDictionary<NSString *,NSString *> *> *TX500WinlinkAudioDevices(BOOL input) {
    NSMutableArray *found=[NSMutableArray array];
    AudioObjectPropertyAddress address={kAudioHardwarePropertyDevices,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
    UInt32 size=0;
    if(AudioObjectGetPropertyDataSize(kAudioObjectSystemObject,&address,0,NULL,&size)!=noErr || size<sizeof(AudioObjectID)) return found;
    NSMutableData *storage=[NSMutableData dataWithLength:size];
    if(AudioObjectGetPropertyData(kAudioObjectSystemObject,&address,0,NULL,&size,storage.mutableBytes)!=noErr) return found;
    const AudioObjectID *devices=storage.bytes; NSUInteger count=size/sizeof(AudioObjectID);
    for(NSUInteger i=0; i<count; i++) {
        AudioObjectPropertyAddress streams={kAudioDevicePropertyStreams,input ? kAudioObjectPropertyScopeInput : kAudioObjectPropertyScopeOutput,kAudioObjectPropertyElementMain};
        UInt32 streamBytes=0;
        if(AudioObjectGetPropertyDataSize(devices[i],&streams,0,NULL,&streamBytes)!=noErr || streamBytes==0) continue;
        CFStringRef name=NULL, uid=NULL; UInt32 stringSize=sizeof(CFStringRef);
        AudioObjectPropertyAddress nameAddress={kAudioObjectPropertyName,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        AudioObjectPropertyAddress uidAddress={kAudioDevicePropertyDeviceUID,kAudioObjectPropertyScopeGlobal,kAudioObjectPropertyElementMain};
        if(AudioObjectGetPropertyData(devices[i],&nameAddress,0,NULL,&stringSize,&name)!=noErr) name=NULL;
        stringSize=sizeof(CFStringRef);
        if(AudioObjectGetPropertyData(devices[i],&uidAddress,0,NULL,&stringSize,&uid)!=noErr) uid=NULL;
        NSString *deviceName=name ? CFBridgingRelease(name) : nil;
        NSString *deviceUID=uid ? CFBridgingRelease(uid) : nil;
        if(deviceName.length && deviceUID.length) [found addObject:@{@"name":deviceName,@"uid":deviceUID}];
    }
    return found;
}

#pragma mark - Pat helper

@implementation TX500PatHelper {
    NSTask *_task;
}
+ (NSString *)executablePathWithDefaults:(NSUserDefaults *)defaults {
    NSMutableArray<NSString *> *candidates=[NSMutableArray array];
    NSString *chosen=[defaults stringForKey:kWinlinkPatPathKey];
    if(chosen.length) [candidates addObject:chosen];
    [candidates addObjectsFromArray:@[@"/usr/local/bin/pat",@"/opt/homebrew/bin/pat"]];
    for(NSString *path in candidates) if([NSFileManager.defaultManager isExecutableFileAtPath:path]) return path;
    return nil;
}
+ (NSDictionary *)configurationByUpdating:(NSDictionary *)existing call:(NSString *)call grid:(NSString *)grid
                                 httpPort:(uint16_t)httpPort rigControlPort:(uint16_t)rigControlPort bandwidth:(NSString *)bandwidth {
    // Only the keys this app is responsible for are touched; a password or anything else the
    // operator set in Pat's own settings stays as it is.
    NSMutableDictionary *config=[existing isKindOfClass:NSDictionary.class] ? [existing mutableCopy] : [NSMutableDictionary dictionary];
    config[@"mycall"]=call.uppercaseString ?: @"";
    NSString *locator=[config[@"locator"] isKindOfClass:NSString.class] ? config[@"locator"] : @"";
    if(!locator.length && grid.length) config[@"locator"]=grid;
    config[@"http_addr"]=[NSString stringWithFormat:@"127.0.0.1:%u",(unsigned)httpPort]; // this Mac only
    NSMutableDictionary *rigs=[config[@"hamlib_rigs"] isKindOfClass:NSDictionary.class] ? [config[@"hamlib_rigs"] mutableCopy] : [NSMutableDictionary dictionary];
    rigs[kWinlinkRigName]=@{@"address":[NSString stringWithFormat:@"127.0.0.1:%u",(unsigned)rigControlPort],@"network":@"tcp"};
    config[@"hamlib_rigs"]=rigs;
    NSMutableDictionary *vara=[config[@"varahf"] isKindOfClass:NSDictionary.class] ? [config[@"varahf"] mutableCopy] : [NSMutableDictionary dictionary];
    vara[@"addr"]=@"127.0.0.1:8300";
    vara[@"bandwidth"]=@(bandwidth.integerValue ?: 2300);
    vara[@"rig"]=kWinlinkRigName;   // lets Pat tune to a gateway's frequency through this app
    vara[@"ptt_ctrl"]=@NO;          // the modem keys the radio itself
    config[@"varahf"]=vara;
    return config;
}
- (BOOL)running { return _task!=nil; }
- (BOOL)startWithExecutable:(NSString *)executable directory:(NSString *)directory call:(NSString *)call grid:(NSString *)grid
                   httpPort:(uint16_t)httpPort rigControlPort:(uint16_t)rigControlPort bandwidth:(NSString *)bandwidth error:(NSError **)error {
    if(_task) return YES;
    NSFileManager *files=NSFileManager.defaultManager;
    if(![files createDirectoryAtPath:directory withIntermediateDirectories:YES attributes:nil error:error]) return NO;
    NSString *configPath=[directory stringByAppendingPathComponent:@"config.json"];
    NSDictionary *existing=nil;
    NSData *saved=[NSData dataWithContentsOfFile:configPath];
    if(saved) {
        existing=[NSJSONSerialization JSONObjectWithData:saved options:0 error:nil];
        if(![existing isKindOfClass:NSDictionary.class]) {
            // Never overwrite settings that cannot be read: they may hold the operator's own edits.
            if(error) *error=[NSError errorWithDomain:@"TX500PatHelper" code:2 userInfo:@{NSLocalizedDescriptionKey:[NSString stringWithFormat:@"Pat's settings file could not be read (%@). Fix or remove it, then start again.",configPath]}];
            return NO;
        }
    }
    NSDictionary *config=[TX500PatHelper configurationByUpdating:existing call:call grid:grid httpPort:httpPort rigControlPort:rigControlPort bandwidth:bandwidth];
    NSData *json=[NSJSONSerialization dataWithJSONObject:config options:NSJSONWritingPrettyPrinted error:error];
    if(!json || ![json writeToFile:configPath options:NSDataWritingAtomic error:error]) return NO;
    [files setAttributes:@{NSFilePosixPermissions:@0600} ofItemAtPath:configPath error:nil]; // it may come to hold a password

    NSTask *task=[NSTask new];
    task.executableURL=[NSURL fileURLWithPath:executable];
    task.arguments=@[@"--config",configPath,
                     @"--mbox",[directory stringByAppendingPathComponent:@"mailbox"],
                     @"--event-log",[directory stringByAppendingPathComponent:@"eventlog.json"],
                     @"--log",[directory stringByAppendingPathComponent:@"pat.log"],
                     @"http"];
    NSPipe *pipe=[NSPipe pipe];
    task.standardOutput=pipe; task.standardError=pipe; task.standardInput=NSFileHandle.fileHandleWithNullDevice;
    __weak typeof(self) weakSelf=self;
    pipe.fileHandleForReading.readabilityHandler=^(NSFileHandle *handle) {
        NSData *data=handle.availableData;
        if(!data.length) { handle.readabilityHandler=nil; return; }
        NSString *text=[[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
        if(!text.length) return;
        dispatch_async(dispatch_get_main_queue(), ^{
            void (^handler)(NSString *)=weakSelf.outputHandler;
            if(handler) for(NSString *line in [text componentsSeparatedByCharactersInSet:NSCharacterSet.newlineCharacterSet]) if(line.length) handler(line);
        });
    };
    task.terminationHandler=^(NSTask *finished) {
        int status=finished.terminationStatus;
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self=weakSelf; if(!self) return;
            if(self->_task==finished) self->_task=nil;
            if(self.exitHandler) self.exitHandler(status);
        });
    };
    if(![task launchAndReturnError:error]) return NO;
    _task=task;
    return YES;
}
- (void)stop {
    NSTask *task=_task;
    if(task.running) [task terminate]; // the termination handler clears _task and reports
    else _task=nil;
}
@end

#pragma mark - Page

@interface TX500WinlinkController () <NSTextFieldDelegate, WKNavigationDelegate>
@end

@implementation TX500WinlinkController {
    NSView *_view;
    NSTextField *_statusLabel, *_callField, *_noteLabel;
    NSPopUpButton *_bandwidthPopup, *_capturePopup, *_playbackPopup;
    NSButton *_licensedCheckbox, *_startButton, *_mailOnlyButton, *_displayButton;
    NSSegmentedControl *_tabs;
    WKWebView *_mailView, *_waterfallView;
    NSScrollView *_logScroll;
    NSTextView *_logView;
    NSTimer *_pollTimer;
    TX500PatHelper *_pat;
    NSUInteger _mailLoadAttempts, _waterfallLoadAttempts;
    BOOL _starting, _stopping, _stoppingPat;
}
- (instancetype)init {
    if((self=[super init])) { _defaults=NSUserDefaults.standardUserDefaults; [self buildView]; }
    return self;
}
- (NSView *)view { return _view; }
- (BOOL)modemRunning { return TX500XaraModem.sharedModem.started; }
- (BOOL)mailRunning { return _pat.running; }
- (void)log:(NSString *)message { if(self.logHandler) self.logHandler([@"[Winlink] " stringByAppendingString:message]); }

+ (BOOL)callsignLooksValid:(NSString *)call {
    NSString *upper=call.uppercaseString ?: @"";
    NSPredicate *shape=[NSPredicate predicateWithFormat:@"SELF MATCHES %@",@"[A-Z0-9]{3,7}(-[0-9]{1,2})?"];
    if(![shape evaluateWithObject:upper]) return NO;
    // A real callsign has both a letter and a digit; N0CALL and friends are placeholders.
    BOOL letter=[upper rangeOfCharacterFromSet:NSCharacterSet.uppercaseLetterCharacterSet].location!=NSNotFound;
    BOOL digit=[upper rangeOfCharacterFromSet:NSCharacterSet.decimalDigitCharacterSet].location!=NSNotFound;
    return letter && digit && ![upper hasPrefix:@"N0CALL"] && ![upper hasPrefix:@"NOCALL"] && ![upper hasPrefix:@"MYCALL"];
}
+ (NSArray<NSString *> *)modemArgumentsForCall:(NSString *)call bandwidth:(NSString *)bandwidth
                                    captureUID:(NSString *)captureUID playbackUID:(NSString *)playbackUID
                                rigControlPort:(uint16_t)port stateDirectory:(NSString *)stateDirectory {
    return @[@"--call",call.uppercaseString,@"--hf",bandwidth,
             @"--audio",@"coreaudio",@"--capture",captureUID,@"--playback",playbackUID,
             // Keying and tuning go through this app's CAT connection, never a second serial port.
             @"--radio",@"--ptt",[NSString stringWithFormat:@"rigctld:127.0.0.1:%u",(unsigned)port],
             // Everything listens on this Mac only.
             @"--addr",@"127.0.0.1",@"--port",@"8300",@"--kiss-port",@"8100",
             @"--ui-addr",@"127.0.0.1",@"--ui-port",[NSString stringWithFormat:@"%u",(unsigned)kWinlinkWebPort],
             @"--state-dir",stateDirectory];
}

#pragma mark View

- (NSTextField *)caption:(NSString *)text {
    NSTextField *label=[NSTextField labelWithString:text];
    label.font=[NSFont systemFontOfSize:12]; label.textColor=NSColor.secondaryLabelColor;
    return label;
}
- (NSStackView *)row:(NSArray<NSView *> *)views {
    NSStackView *row=[NSStackView stackViewWithViews:views];
    row.orientation=NSUserInterfaceLayoutOrientationHorizontal; row.spacing=8; row.alignment=NSLayoutAttributeCenterY;
    return row;
}
- (void)buildView {
    _statusLabel=[NSTextField wrappingLabelWithString:@""];
    _statusLabel.font=[NSFont systemFontOfSize:13 weight:NSFontWeightMedium];

    _callField=[NSTextField textFieldWithString:[self.defaults stringForKey:kWinlinkCallKey] ?: @""];
    _callField.placeholderString=@"Your callsign"; _callField.delegate=self;
    [_callField.widthAnchor constraintEqualToConstant:120].active=YES;

    _bandwidthPopup=[NSPopUpButton new];
    [_bandwidthPopup addItemsWithTitles:@[@"2300 Hz (standard)",@"500 Hz (narrow)",@"2750 Hz (wide)"]];
    NSArray<NSString *> *widths=@[@"2300",@"500",@"2750"];
    for(NSUInteger i=0; i<widths.count; i++) [_bandwidthPopup itemAtIndex:(NSInteger)i].representedObject=widths[i];
    NSUInteger saved=[widths indexOfObject:[self.defaults stringForKey:kWinlinkBandwidthKey] ?: @"2300"];
    [_bandwidthPopup selectItemAtIndex:saved==NSNotFound ? 0 : (NSInteger)saved];
    _bandwidthPopup.target=self; _bandwidthPopup.action=@selector(settingChanged:);

    _capturePopup=[NSPopUpButton new]; _capturePopup.target=self; _capturePopup.action=@selector(settingChanged:);
    _playbackPopup=[NSPopUpButton new]; _playbackPopup.target=self; _playbackPopup.action=@selector(settingChanged:);
    NSButton *refresh=[NSButton buttonWithTitle:@"Refresh" target:self action:@selector(refreshDevices:)];

    _licensedCheckbox=[NSButton checkboxWithTitle:@"I hold a licence for this callsign. Programs connected to the modem may transmit on the radio's current frequency." target:self action:@selector(settingChanged:)];
    _licensedCheckbox.state=NSControlStateValueOff; // asked every launch on purpose

    _startButton=[NSButton buttonWithTitle:@"Start Modem and Mail" target:self action:@selector(startOrStop:)];
    _mailOnlyButton=[NSButton buttonWithTitle:@"Mail Only (No Radio)" target:self action:@selector(startMailOnly:)];
    _displayButton=[NSButton buttonWithTitle:@"Open Waterfall in Browser" target:self action:@selector(openDisplay:)];

    _pat=[TX500PatHelper new];
    __weak typeof(self) weakSelf=self;
    _pat.outputHandler=^(NSString *line) { [weakSelf appendModemLines:@[[@"pat  " stringByAppendingString:line]]]; };
    _pat.exitHandler=^(int status) { [weakSelf patExited:status]; };

    _tabs=[NSSegmentedControl segmentedControlWithLabels:@[@"Mailbox",@"Waterfall",@"Log"] trackingMode:NSSegmentSwitchTrackingSelectOne target:self action:@selector(tabChanged:)];
    _tabs.selectedSegment=2;
    _mailView=[[WKWebView alloc] initWithFrame:NSZeroRect configuration:[WKWebViewConfiguration new]];
    _waterfallView=[[WKWebView alloc] initWithFrame:NSZeroRect configuration:[WKWebViewConfiguration new]];
    for(WKWebView *web in @[_mailView,_waterfallView]) {
        web.translatesAutoresizingMaskIntoConstraints=NO; web.navigationDelegate=self; web.hidden=YES;
        [web.heightAnchor constraintGreaterThanOrEqualToConstant:560].active=YES;
    }

    _noteLabel=[NSTextField wrappingLabelWithString:@"The modem does not transmit by itself. It keys the radio only when you start a connection from the Mailbox (or another program does, on VARA port 8300), and only while this page is open with the radio in DIG. Mail Only reads, writes and exchanges mail over the internet without the radio. Leaving the page stops both."];
    _noteLabel.font=[NSFont systemFontOfSize:11]; _noteLabel.textColor=NSColor.secondaryLabelColor;

    NSScrollView *scroll=[NSTextView scrollableTextView];
    scroll.translatesAutoresizingMaskIntoConstraints=NO; scroll.hasVerticalScroller=YES; scroll.borderType=NSBezelBorder;
    _logScroll=scroll;
    _logView=(NSTextView *)scroll.documentView;
    _logView.editable=NO; _logView.font=[NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular];
    [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:260].active=YES;

    NSStackView *stack=[NSStackView stackViewWithViews:@[
        _statusLabel,
        [self row:@[[self caption:@"Callsign"],_callField,[self caption:@"Bandwidth"],_bandwidthPopup]],
        [self row:@[[self caption:@"From radio"],_capturePopup,[self caption:@"To radio"],_playbackPopup,refresh]],
        _licensedCheckbox,
        [self row:@[_startButton,_mailOnlyButton,_displayButton]],
        _noteLabel,
        _tabs,
        _mailView,_waterfallView,scroll]];
    stack.orientation=NSUserInterfaceLayoutOrientationVertical; stack.alignment=NSLayoutAttributeLeading; stack.spacing=10;
    stack.translatesAutoresizingMaskIntoConstraints=NO;
    [scroll.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active=YES;
    [_mailView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active=YES;
    [_waterfallView.widthAnchor constraintEqualToAnchor:stack.widthAnchor].active=YES;
    [_statusLabel.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor].active=YES;
    [_noteLabel.widthAnchor constraintLessThanOrEqualToAnchor:stack.widthAnchor].active=YES;

    _view=[NSView new]; _view.translatesAutoresizingMaskIntoConstraints=NO;
    [_view addSubview:stack];
    [NSLayoutConstraint activateConstraints:@[
        [stack.topAnchor constraintEqualToAnchor:_view.topAnchor constant:4],
        [stack.leadingAnchor constraintEqualToAnchor:_view.leadingAnchor],
        [stack.trailingAnchor constraintEqualToAnchor:_view.trailingAnchor],
        [stack.bottomAnchor constraintEqualToAnchor:_view.bottomAnchor constant:-4]]];
    [self refreshDevices:nil];
    [self refreshState];
}
- (void)fill:(NSPopUpButton *)popup input:(BOOL)input savedKey:(NSString *)key {
    NSString *wanted=[self.defaults stringForKey:key];
    [popup removeAllItems];
    [popup addItemWithTitle:input ? @"Choose the radio's audio input…" : @"Choose the radio's audio output…"];
    NSInteger preferred=-1, usb=-1;
    for(NSDictionary<NSString *,NSString *> *device in TX500WinlinkAudioDevices(input)) {
        [popup addItemWithTitle:device[@"name"]];
        popup.lastItem.representedObject=device[@"uid"];
        if([device[@"uid"] isEqual:wanted]) preferred=popup.numberOfItems-1;
        // The Digirig and the radio's own interface both show up as a "USB Audio" device.
        if(usb<0 && [device[@"name"] rangeOfString:@"USB Audio" options:NSCaseInsensitiveSearch].location!=NSNotFound) usb=popup.numberOfItems-1;
    }
    [popup selectItemAtIndex:preferred>=0 ? preferred : (wanted.length ? 0 : (usb>=0 ? usb : 0))];
}
- (void)refreshDevices:(id)sender {
    (void)sender;
    if(self.modemRunning || self.mailRunning) return;
    [self fill:_capturePopup input:YES savedKey:kWinlinkCaptureKey];
    [self fill:_playbackPopup input:NO savedKey:kWinlinkPlaybackKey];
    [self refreshState];
}
- (void)settingChanged:(id)sender {
    if(sender==_bandwidthPopup) [self.defaults setObject:_bandwidthPopup.selectedItem.representedObject forKey:kWinlinkBandwidthKey];
    if(sender==_capturePopup && _capturePopup.selectedItem.representedObject) [self.defaults setObject:_capturePopup.selectedItem.representedObject forKey:kWinlinkCaptureKey];
    if(sender==_playbackPopup && _playbackPopup.selectedItem.representedObject) [self.defaults setObject:_playbackPopup.selectedItem.representedObject forKey:kWinlinkPlaybackKey];
    [self refreshState];
}
- (void)controlTextDidChange:(NSNotification *)notification {
    (void)notification;
    [self.defaults setObject:_callField.stringValue.uppercaseString forKey:kWinlinkCallKey];
    [self refreshState];
}
// What stands between the operator and Start, in the order they would fix it; nil when ready.
- (NSString *)callBlocker {
    if(!_callField.stringValue.length) return @"Enter your callsign to start. Until you have one, the modem and the mail program stay off; nothing here can transmit.";
    if(![TX500WinlinkController callsignLooksValid:_callField.stringValue]) return @"That does not look like a callsign (letters and digits, optionally -1 to -15).";
    return nil;
}
// Mail needs the Pat program and a callsign, nothing else.
- (NSString *)mailBlocker {
    NSString *call=[self callBlocker];
    if(call) return call;
    if(![TX500PatHelper executablePathWithDefaults:self.defaults]) return @"The mail program Pat is not installed (looked in /usr/local/bin and /opt/homebrew/bin). Get it from getpat.io; the modem works without it.";
    return nil;
}
- (NSString *)blocker {
    TX500XaraModem *modem=TX500XaraModem.sharedModem;
    if(!modem.available) return modem.unavailableReason;
    NSString *call=[self callBlocker];
    if(call) return call;
    if(!_capturePopup.selectedItem.representedObject || !_playbackPopup.selectedItem.representedObject) return @"Choose the radio's audio input and output (usually both \"USB Audio Device\").";
    if(_licensedCheckbox.state!=NSControlStateValueOn) return @"Tick the licence box to enable Start.";
    return nil;
}
- (void)refreshState {
    TX500XaraModem *modem=TX500XaraModem.sharedModem;
    BOOL modemOn=modem.started, mailOn=_pat.running, running=modemOn || mailOn;
    NSString *blocker=running ? nil : [self blocker];
    NSString *call=_callField.stringValue.uppercaseString;
    if(_stopping) _statusLabel.stringValue=@"Stopping…";
    else if(_starting) _statusLabel.stringValue=@"Starting…";
    else if(modemOn && mailOn) _statusLabel.stringValue=[NSString stringWithFormat:@"Modem and mail running as %@, %@ Hz. Connect to a gateway from the Mailbox tab.",call,_bandwidthPopup.selectedItem.representedObject ?: @"2300"];
    else if(modemOn) _statusLabel.stringValue=[NSString stringWithFormat:@"Modem running as %@, %@ Hz, without the mail program. Other programs connect to VARA port 8300 on this Mac.",call,_bandwidthPopup.selectedItem.representedObject ?: @"2300"];
    else if(mailOn) _statusLabel.stringValue=[NSString stringWithFormat:@"Mail running as %@ without the radio: internet (telnet) sessions only.",call];
    else if(blocker) _statusLabel.stringValue=blocker;
    else _statusLabel.stringValue=[NSString stringWithFormat:@"Ready. xara %@ is built in%@.",modem.version,[self mailBlocker] ? @"; Pat is not installed, so the modem will start without mail" : @" and Pat is installed"];
    _startButton.title=running ? @"Stop" : @"Start Modem and Mail";
    _startButton.enabled=!_starting && !_stopping && (running || blocker==nil);
    _mailOnlyButton.enabled=!_starting && !_stopping && !running && [self mailBlocker]==nil;
    _displayButton.enabled=modemOn;
    BOOL editable=!running && !_starting && !_stopping;
    _callField.enabled=editable; _bandwidthPopup.enabled=editable; _capturePopup.enabled=editable;
    _playbackPopup.enabled=editable; _licensedCheckbox.enabled=editable;
}
- (void)appendModemLines:(NSArray<NSString *> *)lines {
    if(!lines.count) return;
    NSString *text=[[lines componentsJoinedByString:@"\n"] stringByAppendingString:@"\n"];
    NSDictionary *attributes=@{NSFontAttributeName:_logView.font ?: [NSFont monospacedSystemFontOfSize:11 weight:NSFontWeightRegular],NSForegroundColorAttributeName:NSColor.labelColor};
    [_logView.textStorage appendAttributedString:[[NSAttributedString alloc] initWithString:text attributes:attributes]];
    if(_logView.textStorage.length>200000) [_logView.textStorage deleteCharactersInRange:NSMakeRange(0,_logView.textStorage.length-150000)];
    [_logView scrollRangeToVisible:NSMakeRange(_logView.textStorage.length,0)];
}

#pragma mark Modem

- (void)activate {
    if(!self.modemRunning && !self.mailRunning) {
        if(!_callField.stringValue.length && self.myCallsignProvider) {
            NSString *call=self.myCallsignProvider();
            if(call.length) { _callField.stringValue=call.uppercaseString; [self.defaults setObject:call.uppercaseString forKey:kWinlinkCallKey]; }
        }
        [self refreshDevices:nil];
    }
    if(!_pollTimer) {
        __weak typeof(self) weakSelf=self;
        _pollTimer=[NSTimer scheduledTimerWithTimeInterval:0.25 repeats:YES block:^(NSTimer *timer) { (void)timer; [weakSelf poll]; }];
    }
    [self refreshState];
}
- (void)poll {
    TX500XaraModem *modem=TX500XaraModem.sharedModem;
    if(!modem.available) return;
    [self appendModemLines:[modem drainLog]];
    NSString *received=[modem drainReceived];
    if(received.length) [self appendModemLines:@[[@"RX  " stringByAppendingString:received]]];
    // The modem ends by itself on a fatal error (bad options, an audio device that went away).
    if(modem.started && !modem.running && !_stopping && !_starting) {
        NSInteger status=[modem stop];
        [self appendModemLines:[modem drainLog]];
        [self log:[NSString stringWithFormat:@"The modem stopped by itself (exit status %ld). Its last lines are on the Winlink page.",(long)status]];
        [self refreshState];
    }
}
- (void)startOrStop:(id)sender {
    (void)sender;
    if(self.modemRunning || self.mailRunning) { [self stopModem]; return; }
    if([self blocker] || _starting) { [self refreshState]; return; }
    _starting=YES; [self refreshState];
    __weak typeof(self) weakSelf=self;
    // The first use asks for the microphone, which is how macOS names "listen to the radio".
    if(!TX500RequestMicrophoneAccessIfUndecided(^(BOOL granted) { (void)granted; [weakSelf startNow]; })) [self startNow];
}
- (void)startNow {
    _starting=NO;
    NSError *failure=nil;
    if(!TX500EnsureMicrophoneAccess(&failure)) {
        [self log:failure.localizedDescription ?: @"Microphone access is off for this app."];
        [self refreshState];
        _statusLabel.stringValue=failure.localizedDescription ?: @"Microphone access is off for this app.";
        return;
    }
    uint16_t port=self.rigControlPortProvider ? self.rigControlPortProvider() : 0;
    if(!port) {
        [self refreshState];
        _statusLabel.stringValue=@"The app's rig control endpoint could not start (see the log), so the modem would have no way to key the radio.";
        return;
    }
    NSString *state=[[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,NSUserDomainMask,YES).firstObject
        stringByAppendingPathComponent:@"Lab599 Utility"] stringByAppendingPathComponent:@"xara"];
    [NSFileManager.defaultManager createDirectoryAtPath:state withIntermediateDirectories:YES attributes:nil error:nil];
    NSArray<NSString *> *arguments=[TX500WinlinkController modemArgumentsForCall:_callField.stringValue
        bandwidth:_bandwidthPopup.selectedItem.representedObject ?: @"2300"
        captureUID:_capturePopup.selectedItem.representedObject playbackUID:_playbackPopup.selectedItem.representedObject
        rigControlPort:port stateDirectory:state];
    if(![TX500XaraModem.sharedModem startWithArguments:arguments error:&failure]) {
        [self log:[NSString stringWithFormat:@"The modem did not start: %@",failure.localizedDescription]];
        [self refreshState];
        _statusLabel.stringValue=failure.localizedDescription ?: @"The modem did not start.";
        return;
    }
    [self log:[NSString stringWithFormat:@"VARA modem started as %@ (xara %@). PTT and tuning go through this app.",_callField.stringValue.uppercaseString,TX500XaraModem.sharedModem.version]];
    _waterfallLoadAttempts=0; [self loadPort:kWinlinkWebPort into:_waterfallView afterDelay:1.0];
    if(![self mailBlocker]) [self startMailWithRigControlPort:port];
    else { [self selectTab:1]; }
    [self refreshState];
}

#pragma mark Mail (Pat)

- (NSString *)patDirectory {
    return [[NSSearchPathForDirectoriesInDomains(NSApplicationSupportDirectory,NSUserDomainMask,YES).firstObject
        stringByAppendingPathComponent:@"Lab599 Utility"] stringByAppendingPathComponent:@"pat"];
}
- (void)startMailWithRigControlPort:(uint16_t)port {
    NSString *executable=[TX500PatHelper executablePathWithDefaults:self.defaults];
    if(!executable || _pat.running) return;
    NSError *failure=nil;
    NSString *grid=self.myGridProvider ? self.myGridProvider() : nil;
    // Without the endpoint Pat still runs; only tuning to a gateway's frequency is unavailable.
    if(![_pat startWithExecutable:executable directory:[self patDirectory] call:_callField.stringValue grid:grid ?: @""
                         httpPort:kWinlinkMailPort rigControlPort:port ?: 4532
                        bandwidth:_bandwidthPopup.selectedItem.representedObject ?: @"2300" error:&failure]) {
        [self log:[NSString stringWithFormat:@"The mail program did not start: %@",failure.localizedDescription ?: @"unknown reason"]];
        return;
    }
    [self log:[NSString stringWithFormat:@"Mail program started (%@). Its settings and mailbox are in %@.",executable,[self patDirectory]]];
    _mailLoadAttempts=0; [self loadPort:kWinlinkMailPort into:_mailView afterDelay:1.0];
    [self selectTab:0];
}
- (void)startMailOnly:(id)sender {
    (void)sender;
    if([self mailBlocker] || self.modemRunning || self.mailRunning) { [self refreshState]; return; }
    uint16_t port=self.rigControlPortProvider ? self.rigControlPortProvider() : 0;
    [self startMailWithRigControlPort:port];
    [self refreshState];
}
- (void)patExited:(int)status {
    if(_stoppingPat) { _stoppingPat=NO; [self log:@"Mail program stopped."]; }
    else [self log:[NSString stringWithFormat:@"The mail program stopped by itself (status %d). Its last lines are in the Log tab.",status]];
    [_mailView loadHTMLString:@"" baseURL:nil];
    [self refreshState];
}

#pragma mark Tabs and web views

- (void)selectTab:(NSInteger)tab { _tabs.selectedSegment=tab; [self tabChanged:nil]; }
- (void)tabChanged:(id)sender {
    (void)sender;
    NSInteger tab=_tabs.selectedSegment;
    _mailView.hidden=(tab!=0); _waterfallView.hidden=(tab!=1); _logScroll.hidden=(tab!=2);
}
- (void)loadPort:(uint16_t)port into:(WKWebView *)web afterDelay:(NSTimeInterval)delay {
    __weak typeof(self) weakSelf=self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,(int64_t)(delay*NSEC_PER_SEC)),dispatch_get_main_queue(), ^{
        typeof(self) self=weakSelf; if(!self) return;
        BOOL wanted=(web==self->_mailView) ? self->_pat.running : TX500XaraModem.sharedModem.started;
        if(!wanted) return;
        [web loadRequest:[NSURLRequest requestWithURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/",(unsigned)port]]]];
    });
}
// The helper needs a moment before its web page answers: try again a few times, quietly.
- (void)webView:(WKWebView *)webView didFailProvisionalNavigation:(WKNavigation *)navigation withError:(NSError *)error {
    (void)navigation; (void)error;
    NSUInteger *attempts=(webView==_mailView) ? &_mailLoadAttempts : &_waterfallLoadAttempts;
    if(++(*attempts)>12) return;
    [self loadPort:(webView==_mailView) ? kWinlinkMailPort : kWinlinkWebPort into:webView afterDelay:0.8];
}
// Links that leave this Mac (Winlink's site, a form's help page) open in the browser instead.
- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler {
    (void)webView;
    NSString *host=action.request.URL.host;
    NSString *scheme=action.request.URL.scheme.lowercaseString;
    BOOL local=!host.length || [host isEqual:@"127.0.0.1"] || [host isEqual:@"localhost"];
    if(!local && ([scheme isEqual:@"http"] || [scheme isEqual:@"https"])) {
        [NSWorkspace.sharedWorkspace openURL:action.request.URL];
        decisionHandler(WKNavigationActionPolicyCancel);
        return;
    }
    decisionHandler(WKNavigationActionPolicyAllow);
}
- (void)stopModem {
    TX500XaraModem *modem=TX500XaraModem.sharedModem;
    if(_pat.running) { _stoppingPat=YES; [_pat stop]; }
    if(!modem.started || _stopping) { [self refreshState]; return; }
    _stopping=YES; [self refreshState];
    __weak typeof(self) weakSelf=self;
    // xara releases PTT, then waits for its thread: keep that wait off the main thread.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0), ^{
        NSInteger status=[modem stop];
        dispatch_async(dispatch_get_main_queue(), ^{
            typeof(self) self=weakSelf; if(!self) return;
            self->_stopping=NO;
            [self appendModemLines:[modem drainLog]];
            [self log:status==0 ? @"VARA modem stopped." : [NSString stringWithFormat:@"VARA modem stopped with status %ld.",(long)status]];
            [self->_waterfallView loadHTMLString:@"" baseURL:nil];
            [self refreshState];
        });
    });
}
- (void)openDisplay:(id)sender {
    (void)sender;
    [NSWorkspace.sharedWorkspace openURL:[NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/",(unsigned)kWinlinkWebPort]]];
}
@end
