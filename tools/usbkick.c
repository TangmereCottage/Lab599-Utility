// usbkick - start a USB sound card that macOS found but did not finish setting up.
//
// Some radio interfaces (the Digirig Mobile, for one) contain a C-Media sound chip behind a
// small USB hub, next to a serial chip. On some Macs the serial port appears at plug-in every
// time, but the sound card often does not: the chip is on the USB bus, yet macOS never creates
// an audio device for it. Asking macOS to set that one device up again ("re-enumerate") starts
// it without unplugging anything. This tool does only that.
//
// Build (Apple's Command Line Tools are enough; no Xcode project needed):
//   clang -o usbkick usbkick.c -framework IOKit -framework CoreAudio -framework CoreFoundation
//
// Use:
//   ./usbkick list     show C-Media sound chips on the bus and whether macOS has an audio device for each
//   ./usbkick          restart each one that has no audio device, and report the result
//   ./usbkick watch    keep running: every 3 seconds, restart one that has been without audio for 5 seconds
//
// It looks only at USB devices with C-Media's vendor ID (0x0d8c), never restarts one that
// already has an audio device, and needs no administrator rights. No warranty; public domain.
#include <CoreAudio/CoreAudio.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/usb/IOUSBLib.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define VENDOR_CMEDIA 0x0d8c
#define MAX_CHIPS 8

typedef struct { io_service_t service; uint32_t location; long product; } Chip;

static long numberProperty(io_service_t service, CFStringRef key) {
    long value = -1;
    CFTypeRef ref = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    if (ref && CFGetTypeID(ref) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)ref, kCFNumberLongType, &value);
    if (ref) CFRelease(ref);
    return value;
}

// Fills chips[] with the C-Media devices on the bus. The caller releases each service.
static int findChips(Chip *chips) {
    SInt32 vendor = VENDOR_CMEDIA;
    CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
    CFNumberRef v = CFNumberCreate(NULL, kCFNumberSInt32Type, &vendor);
    CFRelease(v);
    io_iterator_t iterator = 0;
    if (IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator) != KERN_SUCCESS) return 0; // consumes match
    int count = 0;
    io_service_t service;
    while ((service = IOIteratorNext(iterator))) {
        long location = numberProperty(service, CFSTR("locationID"));
        if (count < MAX_CHIPS && location > 0 && numberProperty(service, CFSTR("idVendor")) == VENDOR_CMEDIA) {
            chips[count].service = service;
            chips[count].location = (uint32_t)location;
            chips[count].product = numberProperty(service, CFSTR("idProduct"));
            count++;
        } else {
            IOObjectRelease(service);
        }
    }
    IOObjectRelease(iterator);
    return count;
}

// Does macOS's audio system have a device at this USB location? Its ID contains the location
// in hex, for example "AppleUSBAudioEngine:C-Media Electronics Inc.:USB Audio Device:120000:2,1".
static int audioDeviceAtLocation(uint32_t location, char *name, size_t nameSize) {
    char wanted[32];
    snprintf(wanted, sizeof(wanted), ":%x:", location);
    AudioObjectPropertyAddress address = {kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
    UInt32 size = 0;
    if (AudioObjectGetPropertyDataSize(kAudioObjectSystemObject, &address, 0, NULL, &size) != noErr || size == 0) return 0;
    AudioObjectID devices[256];
    if (size > sizeof(devices)) size = sizeof(devices);
    if (AudioObjectGetPropertyData(kAudioObjectSystemObject, &address, 0, NULL, &size, devices) != noErr) return 0;
    int found = 0;
    for (UInt32 i = 0; i < size / sizeof(AudioObjectID) && !found; i++) {
        CFStringRef uid = NULL, deviceName = NULL;
        UInt32 stringSize = sizeof(CFStringRef);
        AudioObjectPropertyAddress uidAddress = {kAudioDevicePropertyDeviceUID, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
        if (AudioObjectGetPropertyData(devices[i], &uidAddress, 0, NULL, &stringSize, &uid) != noErr || !uid) continue;
        char text[512] = "";
        CFStringGetCString(uid, text, sizeof(text), kCFStringEncodingUTF8);
        CFRelease(uid);
        if (!strstr(text, wanted)) continue;
        found = 1;
        if (name && nameSize) {
            name[0] = 0;
            stringSize = sizeof(CFStringRef);
            AudioObjectPropertyAddress nameAddress = {kAudioObjectPropertyName, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain};
            if (AudioObjectGetPropertyData(devices[i], &nameAddress, 0, NULL, &stringSize, &deviceName) == noErr && deviceName) {
                CFStringGetCString(deviceName, name, (CFIndex)nameSize, kCFStringEncodingUTF8);
                CFRelease(deviceName);
            }
        }
    }
    return found;
}

// Asks macOS to set the device up again. Returns 1 when the request was accepted.
static int restart(io_service_t service) {
    IOCFPlugInInterface **plugin = NULL;
    SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    if (kr != KERN_SUCCESS || !plugin) { printf("  Could not get access to the device (0x%08x).\n", kr); return 0; }
    IOUSBDeviceInterface **device = NULL;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&device);
    (*plugin)->Release(plugin);
    if (!device) { printf("  Could not get the device interface.\n"); return 0; }
    IOReturn opened = (*device)->USBDeviceOpen(device);
    IOReturn asked = (*device)->USBDeviceReEnumerate(device, 0);
    if (opened == kIOReturnSuccess) (*device)->USBDeviceClose(device);
    (*device)->Release(device);
    if (asked != kIOReturnSuccess) printf("  macOS refused the request (0x%08x).\n", asked);
    return asked == kIOReturnSuccess;
}

static void stamp(void) {
    time_t now = time(NULL);
    char text[16];
    strftime(text, sizeof(text), "%H:%M:%S", localtime(&now));
    printf("%s  ", text);
}

static int runOnce(int listOnly) {
    Chip chips[MAX_CHIPS];
    int count = findChips(chips);
    if (!count) { printf("No C-Media sound chip is on the USB bus. Check the cable, or try another port.\n"); return 1; }
    for (int i = 0; i < count; i++) {
        char name[256] = "";
        int hasAudio = audioDeviceAtLocation(chips[i].location, name, sizeof(name));
        printf("Sound chip %04x:%04lx at USB location 0x%08x: ", VENDOR_CMEDIA, chips[i].product, chips[i].location);
        if (hasAudio) printf("working, audio device \"%s\"\n", name);
        else printf("on the bus, but macOS has NO audio device for it\n");
        if (!listOnly && !hasAudio) {
            if (restart(chips[i].service)) {
                printf("  Asked macOS to set it up again. Waiting up to 10 seconds...\n");
                int started = 0;
                for (int waited = 0; waited < 10 && !started; waited++) { sleep(1); started = audioDeviceAtLocation(chips[i].location, name, sizeof(name)); }
                printf(started ? "  It started: audio device \"%s\" is now available.\n" :
                                 "  Still no audio device%s. Run the tool again, or unplug and replug.\n", started ? name : "");
            }
        }
        IOObjectRelease(chips[i].service);
    }
    return 0;
}

static void watch(void) {
    printf("Watching for a C-Media sound chip that does not start. Press Ctrl-C to stop.\n");
    uint32_t stuckLocation = 0;
    int stuckSeconds = 0, restarts = 0;
    for (;;) {
        Chip chips[MAX_CHIPS];
        int count = findChips(chips), anyStuck = 0;
        for (int i = 0; i < count; i++) {
            int hasAudio = audioDeviceAtLocation(chips[i].location, NULL, 0);
            if (!hasAudio && !anyStuck) {
                anyStuck = 1;
                if (chips[i].location != stuckLocation) { stuckLocation = chips[i].location; stuckSeconds = 0; restarts = 0; }
                stuckSeconds += 3;
                // Five seconds for macOS to manage alone, then a restart, then eight seconds for each to show.
                if (restarts < 3 && stuckSeconds >= (restarts ? 9 : 6)) {
                    stamp(); printf("Sound chip at 0x%08x has no audio device; asking macOS to set it up again (attempt %d of 3).\n", chips[i].location, restarts + 1);
                    restart(chips[i].service);
                    restarts++; stuckSeconds = 0;
                } else if (restarts == 3 && stuckSeconds == 9) {
                    stamp(); printf("Still no audio device after 3 attempts. Unplug and replug the USB cable.\n");
                }
            }
            IOObjectRelease(chips[i].service);
        }
        if (!anyStuck) {
            if (stuckLocation && count && restarts) { stamp(); printf("The sound chip started after %d restart%s.\n", restarts, restarts == 1 ? "" : "s"); }
            stuckLocation = 0; stuckSeconds = 0; restarts = 0;
        }
        fflush(stdout);
        sleep(3);
    }
}

int main(int argc, char **argv) {
    if (argc >= 2 && strcmp(argv[1], "watch") == 0) { watch(); return 0; }
    if (argc >= 2 && strcmp(argv[1], "list") != 0) {
        printf("Usage: usbkick [list | watch]\n  (no argument)  restart a C-Media sound chip that has no audio device\n"
               "  list           only show the state\n  watch          keep running and restart it whenever needed\n");
        return 2;
    }
    return runOnce(argc >= 2);
}
