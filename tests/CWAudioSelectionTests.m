#import <Cocoa/Cocoa.h>
#import "TX500CWStationController.h"

@interface TX500CWStationController (SelectionTests)
- (void)audioDeviceChanged:(id)sender;
- (void)updateAudioDeviceMenu;
@end

// Exercise selection and restart decisions without recording audio or requesting TCC access.
@interface SelectionDecoder : TX500CWAudioDecoder
@property BOOL testListening;
@property NSUInteger starts;
@property NSUInteger stops;
@end
@implementation SelectionDecoder
- (NSArray *)availableAudioInputDevices {
    return @[@{@"uid": @"test-mic", @"displayName": @"Test microphone"},
             @{@"uid": @"test-usb", @"displayName": @"Test USB input"}];
}
- (BOOL)isListening { return self.testListening; }
- (void)startListening { self.starts++; self.testListening = YES; }
- (void)stopListening { self.stops++; self.testListening = NO; }
- (void)refreshAudioDevices {}
@end

static NSUInteger checks;
static void Check(BOOL ok, NSString *message) {
    checks++;
    if (!ok) { fprintf(stderr, "FAIL: %s\n", message.UTF8String); exit(1); }
}
static NSPopUpButton *Popup(TX500CWStationController *c) { return [c valueForKey:@"audioDevicePopup"]; }
static NSMenuItem *Item(TX500CWStationController *c, NSString *uid) {
    for (NSMenuItem *item in Popup(c).itemArray) if ([item.representedObject isEqual:uid]) return item;
    return nil;
}

int main(void) {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSString *key = @"TX500_CW_InputDeviceUID";
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
        // A selection of the removed "System Audio (Direct)" input saved by an earlier version is dropped.
        [NSUserDefaults.standardUserDefaults setObject:@"cw-system-audio" forKey:key];
        TX500CWStationController *migrated = [TX500CWStationController new];
        Check([NSUserDefaults.standardUserDefaults stringForKey:key] == nil, @"A saved System Audio selection is removed");
        Check(![migrated.decoder.selectedAudioDeviceUID isEqual:@"cw-system-audio"], @"The decoder never selects the removed input");
        [migrated applyStationInputDeviceUID:@"test-usb"];
        Check([migrated.decoder.selectedAudioDeviceUID isEqual:@"test-usb"], @"After the removal the station's radio input applies");
        TX500CWStationController *c = [TX500CWStationController new];
        for (NSDictionary *device in c.decoder.availableAudioInputDevices)
            Check(![device[@"uid"] isEqual:@"cw-system-audio"], @"The decoder offers no system-audio input");
        NSString *initial = c.decoder.selectedAudioDeviceUID;
        [c applyStationInputDeviceUID:@""];
        Check(c.decoder.selectedAudioDeviceUID == initial || [c.decoder.selectedAudioDeviceUID isEqual:initial], @"Empty station profile cannot erase the CW default");
        [c applyStationInputDeviceUID:@"test-usb"];
        Check([c.decoder.selectedAudioDeviceUID isEqual:@"test-usb"], @"A configured station supplies an initial default");

        SelectionDecoder *decoder = [SelectionDecoder new];
        decoder.selectedAudioDeviceUID = @"test-usb";
        [c setValue:decoder forKey:@"decoder"];
        [c updateAudioDeviceMenu];
        NSMenuItem *system = Item(c, @"test-mic");
        Check(system != nil, @"The second input has a menu entry");
        Check([NSApp sendAction:system.action to:system.target from:system], @"Native menu item action dispatch succeeds");
        Check([decoder.selectedAudioDeviceUID isEqual:@"test-mic"], @"Menu item selects that input");
        Check([Popup(c).selectedItem.representedObject isEqual:decoder.selectedAudioDeviceUID], @"Visible selection matches decoder route");
        Check(decoder.starts == 0 && decoder.stops == 1, @"Idle selection cancels pending capture without starting capture");
        Check(decoder.preserveDeviceSelection, @"Selection remains explicit across device refresh");
        [c applyStationInputDeviceUID:@"test-usb"];
        [c applyStationInputDeviceUID:@""];
        Check([decoder.selectedAudioDeviceUID isEqual:@"test-mic"], @"Station changes cannot overwrite a local CW selection");
        Check([[NSUserDefaults.standardUserDefaults stringForKey:key] isEqual:@"test-mic"], @"Selection is persisted");
        TX500CWStationController *reopened = [TX500CWStationController new];
        Check([reopened.decoder.selectedAudioDeviceUID isEqual:@"test-mic"], @"Recreated controller restores the saved input");
        [reopened applyStationInputDeviceUID:@"another-profile"];
        Check([reopened.decoder.selectedAudioDeviceUID isEqual:@"test-mic"], @"Restored selection still overrides profiles");

        decoder.testListening = YES;
        [Popup(c) selectItem:Item(c, @"test-usb")];
        [NSApp sendAction:Popup(c).action to:Popup(c).target from:Popup(c)];
        Check([decoder.selectedAudioDeviceUID isEqual:@"test-usb"], @"Popup sender also selects correctly");
        Check(decoder.starts == 1 && decoder.stops == 2, @"Live input changes stop and restart exactly once");
        [c audioDeviceChanged:Popup(c)];
        Check(decoder.starts == 1 && decoder.stops == 2, @"Reselecting current input does not interrupt audio");
        decoder.isSimulationActive = YES;
        [c audioDeviceChanged:Item(c, @"test-mic")];
        Check(decoder.starts == 1 && decoder.stops == 2, @"Practice selection does not start real capture");
        decoder.isSimulationActive = NO;
        decoder.testListening = NO;
        decoder.selectedAudioDeviceUID = @"disconnected-device";
        [c updateAudioDeviceMenu];
        Check([Popup(c).title containsString:@"unavailable"], @"Disconnected route is shown as unavailable");
        Check(Popup(c).selectedItem.representedObject == nil, @"Unavailable route never masquerades as another device");
        [c audioDeviceChanged:Item(c, @"__REFRESH__")];
        Check([decoder.selectedAudioDeviceUID isEqual:@"disconnected-device"], @"Refresh cannot silently change route");
        [NSUserDefaults.standardUserDefaults removeObjectForKey:key];
        NSLog(@"PASS: %lu CW audio selection checks (no audio capture).", (unsigned long)checks);
    }
    return 0;
}
