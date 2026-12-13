#import <Cocoa/Cocoa.h>
#import "TX500WinlinkController.h"
#import "TX500XaraModem.h"
static NSUInteger checks;
static void Check(BOOL ok,NSString *why) { checks++; if(!ok) { fprintf(stderr,"FAIL: %s\n",why.UTF8String); exit(1); } }

int main(void) {
    @autoreleasepool {
        for(NSString *call in @[@"W1AW",@"k6abc",@"KK6DA-10",@"VA3EOA",@"2E0ABC"])
            Check([TX500WinlinkController callsignLooksValid:call],[call stringByAppendingString:@" is accepted as a callsign"]);
        for(NSString *call in @[@"",@"AB",@"N0CALL",@"NOCALL",@"MYCALL",@"ABCDEF",@"123456",@"W1AW-123",@"W1 AW",@"TOOLONGCALL"])
            Check(![TX500WinlinkController callsignLooksValid:call],[NSString stringWithFormat:@"\"%@\" is refused as a callsign",call]);

        NSArray<NSString *> *a=[TX500WinlinkController modemArgumentsForCall:@"w1aw" bandwidth:@"2300" captureUID:@"in-uid" playbackUID:@"out-uid" rigControlPort:4532 stateDirectory:@"/tmp/xara-state"];
        NSString *(^valueAfter)(NSString *)=^NSString *(NSString *option) {
            NSUInteger i=[a indexOfObject:option];
            return (i==NSNotFound || i+1>=a.count) ? nil : a[i+1];
        };
        Check([valueAfter(@"--call") isEqual:@"W1AW"],@"The callsign is passed in capitals");
        Check([valueAfter(@"--hf") isEqual:@"2300"] && [valueAfter(@"--audio") isEqual:@"coreaudio"],@"Bandwidth and audio backend are passed");
        Check([valueAfter(@"--capture") isEqual:@"in-uid"] && [valueAfter(@"--playback") isEqual:@"out-uid"],@"The chosen audio devices are passed by UID");
        Check([a containsObject:@"--radio"] && [valueAfter(@"--ptt") isEqual:@"rigctld:127.0.0.1:4532"],@"PTT goes to this app's rig-control endpoint");
        Check([valueAfter(@"--addr") isEqual:@"127.0.0.1"] && [valueAfter(@"--ui-addr") isEqual:@"127.0.0.1"],@"The modem's ports listen on this Mac only");
        Check(![a containsObject:@"--ui-control"] && ![a containsObject:@"--registered"],@"The web display cannot control the radio");

        // Pat's settings: this app's keys are set, everything else the operator has is kept.
        NSDictionary *fresh=[TX500PatHelper configurationByUpdating:nil call:@"w1aw" grid:@"CM87" httpPort:8075 rigControlPort:4532 bandwidth:@"500"];
        Check([fresh[@"mycall"] isEqual:@"W1AW"] && [fresh[@"locator"] isEqual:@"CM87"],@"A new Pat configuration gets the callsign and grid");
        Check([fresh[@"http_addr"] isEqual:@"127.0.0.1:8075"],@"Pat's web pages are served to this Mac only");
        Check([fresh[@"varahf"][@"addr"] isEqual:@"127.0.0.1:8300"] && [fresh[@"varahf"][@"bandwidth"] isEqual:@500],@"Pat is pointed at the built-in modem");
        Check([fresh[@"varahf"][@"ptt_ctrl"] isEqual:@NO] && [fresh[@"varahf"][@"rig"] isEqual:@"lab599"],@"Pat tunes through the app but leaves PTT to the modem");
        Check([fresh[@"hamlib_rigs"][@"lab599"][@"address"] isEqual:@"127.0.0.1:4532"] && [fresh[@"hamlib_rigs"][@"lab599"][@"network"] isEqual:@"tcp"],@"The rig entry points at the app's endpoint");
        NSDictionary *mine=@{@"secure_login_password":@"keep-me",@"locator":@"CM97aa",@"hamlib_rigs":@{@"other":@{@"address":@"localhost:9999",@"network":@"tcp"}},
                             @"varahf":@{@"addr":@"elsewhere:1",@"extra":@"kept"},@"ardop":@{@"addr":@"localhost:8515"}};
        NSDictionary *merged=[TX500PatHelper configurationByUpdating:mine call:@"W1AW" grid:@"CM87" httpPort:8075 rigControlPort:4600 bandwidth:@"2300"];
        Check([merged[@"secure_login_password"] isEqual:@"keep-me"] && [merged[@"ardop"][@"addr"] isEqual:@"localhost:8515"],@"The operator's password and other sections are kept");
        Check([merged[@"locator"] isEqual:@"CM97aa"],@"A grid the operator already set in Pat is not replaced");
        Check(merged[@"hamlib_rigs"][@"other"]!=nil && [merged[@"hamlib_rigs"][@"lab599"][@"address"] isEqual:@"127.0.0.1:4600"],@"Other rigs are kept and ours follows the endpoint's port");
        Check([merged[@"varahf"][@"addr"] isEqual:@"127.0.0.1:8300"] && [merged[@"varahf"][@"extra"] isEqual:@"kept"],@"The VARA section is corrected without losing unknown keys");
        Check([NSJSONSerialization isValidJSONObject:merged],@"The merged configuration can be written as JSON");

        // Without the library next to the test binary the wrapper must say so and refuse to start.
        TX500XaraModem *modem=TX500XaraModem.sharedModem;
        if(!modem.available) {
            NSError *error=nil;
            Check(modem.unavailableReason.length>0 && ![modem startWithArguments:a error:&error] && error!=nil,@"A build without xara explains itself and does not start");
            Check(!modem.started && !modem.running && [modem stop]==0 && [modem drainLog].count==0,@"A missing modem is inert");
        } else {
            Check(modem.version.length>0,@"A loaded xara library reports its version");
        }
        printf("PASS: Winlink page logic (%lu checks)\n",(unsigned long)checks);
    }
    return 0;
}
