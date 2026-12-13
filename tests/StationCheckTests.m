#import <Cocoa/Cocoa.h>
#import "TX500StationCheck.h"
static NSUInteger checks;
static void Check(BOOL ok, NSString *why) { checks++; if (!ok) { fprintf(stderr, "FAIL: %s\n", why.UTF8String); exit(1); } }
static TX500StationCheckItem *Row(NSArray<TX500StationCheckItem *> *items, NSString *title) {
    for (TX500StationCheckItem *item in items) if ([item.title isEqual:title]) return item;
    return nil;
}
static TX500StationCheckInputs *Ready(void) {
    TX500StationCheckInputs *input = [TX500StationCheckInputs new];
    input.linkState = 5; input.selectedPort = @"/dev/cu.usbserial-1110"; input.frequencyHz = 7074000; input.modeName = @"DIG";
    input.audioPresent = YES; input.audioName = @"USB Audio Device"; input.microphoneStatus = 3;
    input.timeTrust = 3; input.timeOffsetSeconds = 0.012; input.timeUncertaintySeconds = 0.020; input.networkTimeEnabled = YES;
    input.callsign = @"W1AW"; input.grid = @"FN31";
    return input;
}

int main(void) {
    @autoreleasepool {
        NSArray<TX500StationCheckItem *> *items = [TX500StationCheck itemsForInputs:Ready()];
        Check(items.count == 7, @"Seven lines without the Winlink helpers");
        Check(![TX500StationCheck hasProblem:items] && ![TX500StationCheck hasConnectionProblem:items], @"A ready station has no problems");
        Check([Row(items, @"Radio cable").detail isEqual:@"cu.usbserial-1110"] && Row(items, @"Radio cable").status == TX500CheckOK, @"The cable line names the port");
        Check([Row(items, @"Radio").detail isEqual:@"Answering on 7.074 MHz, DIG"], @"The radio line gives the dial and mode");
        Check(Row(items, @"Audio from the radio").status == TX500CheckNotChecked, @"Audio level is not claimed before it is measured");
        Check([Row(items, @"Time for FT8").detail containsString:@"+0.012"] && Row(items, @"Time for FT8").status == TX500CheckOK, @"Internet time is reported with its offset");
        Check([Row(items, @"Callsign and grid").detail isEqual:@"W1AW, FN31"], @"Callsign and grid are shown");
        for (TX500StationCheckItem *item in items) Check(item.status != TX500CheckOK || item.fix.length == 0, [item.title stringByAppendingString:@": nothing to do when it is fine"]);

        TX500StationCheckInputs *input = Ready();
        input.linkState = 1; input.linkAdvice = @"Connect the cable."; input.audioPresent = NO; input.audioAdvice = @"Replug.";
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Radio cable").status == TX500CheckProblem && [Row(items, @"Radio cable").fix isEqual:@"Connect the cable."], @"No cable is a problem with its fix");
        Check(Row(items, @"Radio").status == TX500CheckNotChecked && [Row(items, @"Radio").detail containsString:@"cable first"], @"The radio cannot be judged without the cable");
        Check(Row(items, @"Radio sound device").status == TX500CheckProblem && [TX500StationCheck hasConnectionProblem:items], @"A missing sound device is a connection problem");

        input = Ready(); input.linkState = 4; input.linkAdvice = @"Switch the radio on.";
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Radio cable").status == TX500CheckOK && Row(items, @"Radio").status == TX500CheckProblem, @"Cable present, radio silent: the radio line is the problem");
        input = Ready(); input.linkState = 3;
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Radio").status == TX500CheckNotChecked && ![TX500StationCheck hasConnectionProblem:items], @"A tool screen pausing CAT is not a fault");

        input = Ready(); input.microphoneStatus = 2;
        Check(Row([TX500StationCheck itemsForInputs:input], @"Microphone permission").status == TX500CheckProblem, @"A denied permission is a problem");
        input.microphoneStatus = 0;
        Check(Row([TX500StationCheck itemsForInputs:input], @"Microphone permission").status == TX500CheckAdvisory, @"An unasked permission is only worth knowing");

        input = Ready(); input.audioLevelDb = @(-22);
        Check(Row([TX500StationCheck itemsForInputs:input], @"Audio from the radio").status == TX500CheckOK, @"-22 dB is a good level");
        input.audioLevelDb = @(-95);
        Check(Row([TX500StationCheck itemsForInputs:input], @"Audio from the radio").status == TX500CheckProblem, @"Silence is a problem");
        input.audioLevelDb = @(-60);
        Check(Row([TX500StationCheck itemsForInputs:input], @"Audio from the radio").status == TX500CheckAdvisory, @"Very quiet audio is flagged");
        input.audioLevelDb = @(-1);
        Check(Row([TX500StationCheck itemsForInputs:input], @"Audio from the radio").status == TX500CheckAdvisory, @"Audio near clipping is flagged");
        input.audioLevelDb = nil; input.audioProbeError = @"The sound device could not be opened";
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Audio from the radio").status == TX500CheckProblem && ![TX500StationCheck hasConnectionProblem:items], @"A failed listen is reported, but does not open the window at launch");

        input = Ready(); input.timeTrust = 0; input.networkTimeEnabled = NO;
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Time for FT8").status == TX500CheckProblem && [Row(items, @"Time for FT8").fix containsString:@"NTP"] && ![TX500StationCheck hasConnectionProblem:items], @"No trusted time points at the NTP switch");
        input.timeTrust = 1;
        Check(Row([TX500StationCheck itemsForInputs:input], @"Time for FT8").status == TX500CheckAdvisory, @"Holdover works but is worth knowing");

        input = Ready(); input.callsign = @"";
        items = [TX500StationCheck itemsForInputs:input];
        Check(Row(items, @"Callsign and grid").status == TX500CheckAdvisory && ![TX500StationCheck hasProblem:items], @"No callsign is fine for receiving");

        input = Ready(); input.modemAvailable = @NO; input.modemDetail = @"Build xara first."; input.mailProgramPath = @"/usr/local/bin/pat";
        items = [TX500StationCheck itemsForInputs:input];
        Check(items.count == 9 && Row(items, @"VARA modem (Winlink)").status == TX500CheckAdvisory && Row(items, @"Mail program (Winlink)").status == TX500CheckOK, @"The Winlink helpers get their own lines, never as faults");

        Check(fabs([TX500AudioLevelProbe levelDbForSumOfSquares:32768.0 * 32768.0 * 100 sampleCount:100]) < 1e-9, @"Full scale is 0 dB");
        Check(fabs([TX500AudioLevelProbe levelDbForSumOfSquares:3276.8 * 3276.8 * 100 sampleCount:100] + 20.0) < 1e-6, @"A tenth of full scale is -20 dB");
        Check([TX500AudioLevelProbe levelDbForSumOfSquares:0 sampleCount:100] == -120.0 && [TX500AudioLevelProbe levelDbForSumOfSquares:5 sampleCount:0] == -120.0, @"Silence and no samples read as -120 dB");

        printf("PASS: station check (%lu checks)\n", (unsigned long)checks);
    }
    return 0;
}
