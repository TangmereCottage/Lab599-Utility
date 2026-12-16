#import <Foundation/Foundation.h>
#import "TX500StationCore.h"
#import "TX500ConnectionSupervisor.h"
static NSUInteger checks;
static void Check(BOOL ok, NSString *why) { checks++; if (!ok) { fprintf(stderr, "FAIL: %s\n", why.UTF8String); exit(1); } }
static void Spin(void) { [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]]; }

// An in-memory TX-500 that can be switched off.
@interface FakeLinkRadio : NSObject
@property (atomic) NSMutableDictionary *state;
@property (atomic) BOOL silent;
@property (atomic) NSUInteger queries;
@end
@implementation FakeLinkRadio
- (instancetype)init { if ((self = [super init])) { _state = [@{@"frequency": @7074000, @"mode": @6, @"rxVFO": @0, @"txVFO": @0, @"xit": @0, @"vox": @0, @"tx": @0} mutableCopy]; } return self; }
- (NSDictionary *)readState:(NSError **)error { @synchronized (self) { return self.silent ? nil : [self.state copy]; } }
- (BOOL)setTransmit:(BOOL)tx error:(NSError **)error { @synchronized (self) { self.state[@"tx"] = @(tx); } return YES; }
- (NSString *)query:(NSString *)q error:(NSError **)error {
    @synchronized (self) {
        self.queries = self.queries + 1;
        if (self.silent) return nil;
        if ([q isEqual:@"FA;"]) return [NSString stringWithFormat:@"FA%011lld;", [self.state[@"frequency"] longLongValue]];
        if ([q isEqual:@"MD;"]) return [NSString stringWithFormat:@"MD%ld;", (long)[self.state[@"mode"] integerValue]];
        if ([q isEqual:@"PT;"]) return [NSString stringWithFormat:@"PT%d;", [self.state[@"tx"] boolValue] ? 1 : 0];
    }
    return nil;
}
- (BOOL)send:(NSString *)c error:(NSError **)error { return YES; }
- (void)close {}
@end

int main(void) {
    @autoreleasepool {
        NSString *cable = @"/dev/cu.usbserial-1110", *headset = @"/dev/cu.BoseQCUltraHeadphones";
        Check([TX500ConnectionSupervisor portLooksLikeRadioCable:cable] && [TX500ConnectionSupervisor portLooksLikeRadioCable:@"/dev/cu.SLAB_USBtoUART"] &&
              ![TX500ConnectionSupervisor portLooksLikeRadioCable:headset], @"USB serial adapters are told apart from a headset's port");

        TX500StationCore *core = [TX500StationCore new];
        FakeLinkRadio *radio = [FakeLinkRadio new];
        __block NSUInteger opens = 0;
        core.transportFactory = ^id(NSString *path) { (void)path; opens++; return radio; };

        TX500ConnectionSupervisor *supervisor = [[TX500ConnectionSupervisor alloc] initWithCore:core];
        __block NSArray<NSString *> *ports = @[];
        __block NSArray<NSDictionary<NSString *, NSString *> *> *inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}];
        supervisor.portLister = ^NSArray<NSString *> * { return ports; };
        supervisor.audioInputLister = ^NSArray<NSDictionary<NSString *, NSString *> *> * { return inputs; };
        __block NSUInteger portEvents = 0, stateEvents = 0;
        NSMutableArray<NSString *> *log = [NSMutableArray array];
        supervisor.portsChanged = ^{ portEvents++; };
        supervisor.stateChanged = ^{ stateEvents++; };
        supervisor.logHandler = ^(NSString *line) { [log addObject:line]; };
        Check(supervisor.state == TX500LinkUnknown && [supervisor.summary isEqual:@"Checking radio…"], @"Before the first check nothing is claimed");

        // No cable at all, then only a headset.
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkNoCable && !supervisor.ready && [supervisor.advice containsString:@"cable"], @"With no serial ports the cable is what is missing");
        Check(portEvents == 0, @"The first look at the ports is not a change");
        ports = @[headset]; supervisor.selectedPort = headset;
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkNoCable && portEvents == 1, @"A headset's serial port is not a radio cable, and the app hears that the ports changed");

        // The cable arrives.
        ports = @[headset, cable];
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkWrongPort && [supervisor.advice containsString:@"BoseQC"] && portEvents == 2, @"With the headset still selected, the advice names it");
        supervisor.selectedPort = @"";
        [supervisor evaluate];
        Check(supervisor.state == TX500LinkWrongPort && [supervisor.advice containsString:@"not selected"], @"With nothing selected, it says to choose the adapter");
        supervisor.selectedPort = cable;
        [supervisor evaluate];
        Check(supervisor.state == TX500LinkPaused && radio.queries == 0, @"While a tool screen holds the port closed, the radio is not asked");

        // An operating screen opens the shared connection.
        [core selectOwner:@"Station" port:cable error:nil];
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkConnected && supervisor.frequencyHz == 7074000 && supervisor.mode == 6, @"A reply from the radio means connected");
        Check([supervisor.summary isEqual:@"Radio connected, audio missing"] && !supervisor.ready && [supervisor.advice containsString:@"sound device"], @"Without the radio's sound device the station is not ready");
        inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}, @{@"name": @"USB Audio Device", @"uid": @"usb-1"}];
        [supervisor evaluate]; Spin();
        Check(supervisor.ready && [supervisor.summary isEqual:@"Radio connected · 7.074 MHz DIG"] && supervisor.advice.length == 0 && [supervisor.audioName isEqual:@"USB Audio Device"], @"Radio and sound device present: ready, with the dial in the summary");
        supervisor.radioAudioUID = @"usb-2";
        [supervisor evaluate];
        Check(!supervisor.audioPresent, @"When the station names its radio input, another USB sound device does not count");
        supervisor.radioAudioUID = @"usb-1";
        [supervisor evaluate]; Spin();
        Check(supervisor.audioPresent && supervisor.ready, @"The named radio input counts");

        // The same interface in another USB socket: its ID differs only by location.
        NSString *saved = @"AppleUSBAudioEngine:C-Media Electronics Inc.:USB Audio Device:120000:2,1";
        NSString *moved = @"AppleUSBAudioEngine:C-Media Electronics Inc.:USB Audio Device:1120000:2,1";
        NSArray *one = @[@{@"name": @"USB Audio Device", @"uid": moved}, @{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}];
        BOOL unsure = YES;
        Check([[TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:@[@{@"name": @"USB Audio Device", @"uid": saved}] ambiguous:&unsure] isEqual:saved] && !unsure, @"A saved device that is present is itself");
        Check([[TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:one ambiguous:&unsure] isEqual:moved] && !unsure, @"A saved device found at another USB location is recognised");
        NSArray *two = [one arrayByAddingObject:@{@"name": @"USB Audio Device", @"uid": @"AppleUSBAudioEngine:C-Media Electronics Inc.:USB Audio Device:2120000:2,1"}];
        Check([TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:two ambiguous:&unsure] == nil && unsure, @"Two such devices are not guessed between");
        NSArray *others = @[@{@"name": @"Speakerphone", @"uid": @"AppleUSBAudioEngine:Acme:Speakerphone:1120000:1,2"},
                            @{@"name": @"Headset", @"uid": @"AppleUSBAudioEngine:Acme:Headset:2120000:2,1"}];
        Check([TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:others ambiguous:&unsure] == nil && !unsure, @"A headset, or a device with another stream layout and another name, is not the saved input");
        // The same socket, but the interface came up with its name unread.
        NSString *unnamed = @"AppleUSBAudioEngine:Unknown Manufacturer:Unknown USB Audio Device:120000:2,1";
        NSArray *renamed = @[@{@"name": @"Unknown USB Audio Device", @"uid": unnamed}, @{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}];
        Check([[TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:renamed ambiguous:&unsure] isEqual:unnamed] && !unsure, @"An interface in the same socket under another name is recognised");
        NSString *both = @"AppleUSBAudioEngine:Unknown Manufacturer:Unknown USB Audio Device:3120000:2,1";
        Check([[TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:@[@{@"name": @"Unknown USB Audio Device", @"uid": both}] ambiguous:&unsure] isEqual:both] && !unsure, @"Another socket and another name: a lone USB sound device is still taken to be it");
        Check([TX500ConnectionSupervisor deviceUIDMatchingSavedUID:saved inDevices:@[@{@"name": @"Unknown USB Audio Device", @"uid": both}, @{@"name": @"USB Audio CODEC", @"uid": @"AppleUSBAudioEngine:Burr-Brown:USB Audio CODEC:5000:2"}] ambiguous:&unsure] == nil && unsure, @"Two unrelated USB sound devices are not guessed between");
        Check([TX500ConnectionSupervisor deviceUIDMatchingSavedUID:@"builtin-gone" inDevices:one ambiguous:&unsure] == nil && [TX500ConnectionSupervisor deviceUIDMatchingSavedUID:nil inDevices:one ambiguous:NULL] == nil, @"Other kinds of ID, and no ID, match nothing");
        supervisor.radioAudioUID = saved; inputs = one;
        [supervisor evaluate]; Spin();
        Check(supervisor.audioPresent && supervisor.ready && [supervisor.audioUID isEqual:moved] && [supervisor.relocatedAudioUID isEqual:moved], @"The supervisor uses the moved device and reports where it went");
        inputs = two;
        [supervisor evaluate]; Spin();
        Check(!supervisor.audioPresent && supervisor.audioAmbiguous && [supervisor.summary isEqual:@"Radio connected, choose its audio"] && [supervisor.advice containsString:@"Choose"], @"With two candidates it asks the operator to choose");
        supervisor.radioAudioUID = moved; inputs = one;
        [supervisor evaluate]; Spin();
        Check(supervisor.ready && supervisor.relocatedAudioUID.length == 0 && !supervisor.audioAmbiguous, @"Once the profile points at the new location there is nothing left to report");
        supervisor.radioAudioUID = @"usb-1";
        inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}, @{@"name": @"USB Audio Device", @"uid": @"usb-1"}];
        [supervisor evaluate]; Spin();

        // Retuning updates the pill but does not fill the log.
        NSUInteger logged = log.count, events = stateEvents;
        @synchronized (radio) { radio.state[@"frequency"] = @14074000; radio.state[@"mode"] = @2; }
        [supervisor evaluate]; Spin();
        Check([supervisor.summary isEqual:@"Radio connected · 14.074 MHz USB"] && stateEvents == events + 1 && log.count == logged, @"A retune changes the summary without a log line");

        // The radio is switched off.
        radio.silent = YES;
        [supervisor evaluate];
        Check(supervisor.state == TX500LinkConnected, @"One missed reply is forgiven");
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkNotAnswering && supervisor.frequencyHz == 0 && [supervisor.advice containsString:@"LAB599"] && log.count == logged + 1, @"Two in a row: not answering, with what to check, logged once");
        NSUInteger opensBefore = opens;
        [supervisor evaluate];
        Check(opens == opensBefore + 1, @"After about ten seconds of silence the serial connection is opened afresh");
        [supervisor evaluate]; [supervisor evaluate]; Spin();
        Check(opens == opensBefore + 1 && log.count == logged + 1, @"It is not reopened on every pass, and the log is not repeated");
        radio.silent = NO;
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkConnected && supervisor.ready && log.count == logged + 2, @"When the radio answers again the station is ready again");

        // Transmitting: the serial line is left alone.
        Check([core transmit:YES owner:@"Station" error:nil], @"The fixture keys the simulated radio");
        NSUInteger asked = radio.queries;
        radio.silent = YES;
        [supervisor evaluate]; [supervisor evaluate]; [supervisor evaluate];
        Check(supervisor.state == TX500LinkConnected && radio.queries == asked, @"While a station is keyed the radio is not polled");
        Check(![core reopenTransportIfIdle], @"and the connection is never reopened under a transmission");
        radio.silent = NO;
        Check([core transmit:NO owner:@"Station" error:nil], @"The fixture returns to receive");

        // A sound chip that is on USB but never got an audio device is restarted by the app.
        {
            inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}];
            supervisor.radioAudioUID = saved;
            __block double now = 1000; __block uint32_t chipAt = 0; __block NSUInteger restarts = 0; __block BOOL restartOK = YES;
            supervisor.clock = ^double { return now; };
            supervisor.soundChipLocator = ^uint32_t(NSString *port) { return [port isEqual:cable] ? chipAt : 0; };
            supervisor.soundChipRestarter = ^BOOL(NSString *port) { (void)port; restarts++; return restartOK; };
            [log removeAllObjects];
            [supervisor evaluate]; Spin();
            Check(supervisor.soundChipRescue == TX500SoundChipRescueIdle && restarts == 0 && [supervisor.summary isEqual:@"Radio connected, audio missing"], @"With no sound chip on the bus there is nothing to restart");
            chipAt = 0x00120000;
            [supervisor evaluate]; Spin();
            Check(supervisor.soundChipRescue == TX500SoundChipRescueWorking && restarts == 0 && [supervisor.summary isEqual:@"Radio connected, starting its sound chip"], @"A chip just seen without audio is given a few seconds first");
            now += 3; [supervisor evaluate];
            Check(restarts == 0, @"Three seconds is not yet long enough to interfere");
            now += 3; [supervisor evaluate]; Spin();
            Check(restarts == 1 && supervisor.soundChipRestarts == 1 && [log.lastObject containsString:@"attempt 1 of 3"], @"After five seconds without audio the chip is restarted, and the log says so");
            now += 3; [supervisor evaluate];
            Check(restarts == 1, @"A restart is given time to show before the next one");
            // It worked: the audio device appears.
            inputs = @[@{@"name": @"USB Audio Device", @"uid": saved}];
            now += 3; [supervisor evaluate]; Spin();
            Check(supervisor.audioPresent && supervisor.soundChipRescue == TX500SoundChipRescueIdle && supervisor.soundChipRestarts == 0 && restarts == 1 &&
                  [log.lastObject containsString:@"Radio connected"] && [[log componentsJoinedByString:@"\n"] containsString:@"started after 1 restart by the app"], @"When audio appears the rescue ends and is recorded");
            // Never while the chip already has an audio device under another ID.
            supervisor.radioAudioUID = @"AppleUSBAudioEngine:Acme:Other Interface:3300000:1,2";
            inputs = @[@{@"name": @"Radio Codec", @"uid": @"AppleUSBAudioEngine:Burr-Brown:Radio Codec:120000:1,2"}];
            now += 60; [supervisor evaluate]; now += 60; [supervisor evaluate];
            Check(!supervisor.audioPresent && restarts == 1 && supervisor.soundChipRescue == TX500SoundChipRescueIdle, @"A chip that has an audio device is not restarted because the station names another input");
            // Stuck for good: three restarts, then the operator is told to replug.
            supervisor.radioAudioUID = saved; inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}];
            restarts = 0;
            for (int i = 0; i < 12; i++) { now += 3; [supervisor evaluate]; }
            Spin();
            Check(restarts == 3 && supervisor.soundChipRescue == TX500SoundChipRescueGaveUp && [supervisor.advice containsString:@"replug"], @"After three restarts without audio it gives up and says to replug");
            now += 600; [supervisor evaluate];
            Check(restarts == 3, @"Having given up, it does not keep restarting");
            // Replugged (the chip leaves the bus, then returns): the count starts again.
            chipAt = 0; [supervisor evaluate];
            Check(supervisor.soundChipRescue == TX500SoundChipRescueIdle, @"A chip that left the bus is no longer being rescued");
            chipAt = 0x00120000; restarts = 0;
            [supervisor evaluate]; now += 6; [supervisor evaluate];
            Check(restarts == 1, @"After a replug the rescue is available again");
            // Not while a tool screen holds the port, and not without the radio's cable selected.
            inputs = @[@{@"name": @"USB Audio Device", @"uid": saved}]; [supervisor evaluate];
            inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}]; restarts = 0;
            [core suspend:nil];
            for (int i = 0; i < 6; i++) { now += 3; [supervisor evaluate]; }
            Check(supervisor.state == TX500LinkPaused && restarts == 0, @"Nothing is restarted while a tool screen has the port");
            [core selectOwner:@"Station" port:cable error:nil];
            supervisor.selectedPort = headset;
            for (int i = 0; i < 6; i++) { now += 3; [supervisor evaluate]; }
            Check(restarts == 0, @"Nothing is restarted unless the radio's own cable is the selected port");
            supervisor.selectedPort = cable;
            supervisor.soundChipLocator = nil; supervisor.soundChipRestarter = nil;
            supervisor.radioAudioUID = @"usb-1";
            inputs = @[@{@"name": @"MacBook Pro Microphone", @"uid": @"builtin"}, @{@"name": @"USB Audio Device", @"uid": @"usb-1"}];
            [supervisor evaluate]; Spin();
        }

        // The cable is pulled.
        ports = @[headset];
        [supervisor evaluate]; Spin();
        Check(supervisor.state == TX500LinkNoCable && portEvents == 3, @"Pulling the cable is noticed and reported to the app");

        // The timer runs the same pass by itself.
        ports = @[headset, cable];
        [supervisor start];
        for (int i = 0; i < 40 && supervisor.state != TX500LinkConnected; i++) Spin();
        [supervisor stop]; Spin();
        Check(supervisor.state == TX500LinkConnected && portEvents == 4, @"Started, it finds the returned cable without being asked");

        printf("PASS: connection supervisor (%lu checks)\n", (unsigned long)checks);
    }
    return 0;
}
