#import "TX500USBSoundChip.h"
#import <IOKit/IOKitLib.h>
#import <IOKit/IOCFPlugIn.h>
#import <IOKit/usb/IOUSBLib.h>

// Sound chips used in radio interfaces: C-Media (CM108/CM119 family, as in the Digirig) and
// Texas Instruments (PCM290x, as in several rig interfaces). Nothing else is ever restarted.
static BOOL TX500IsKnownSoundChipVendor(long vendor) { return vendor == 0x0d8c || vendor == 0x08bb; }

static long TX500USBNumber(io_registry_entry_t entry, CFStringRef key) {
    long value = -1;
    CFTypeRef ref = IORegistryEntryCreateCFProperty(entry, key, kCFAllocatorDefault, 0);
    if (ref && CFGetTypeID(ref) == CFNumberGetTypeID()) CFNumberGetValue((CFNumberRef)ref, kCFNumberLongType, &value);
    if (ref) CFRelease(ref);
    return value;
}

// The USB device that provides a /dev/cu.* serial port; 0 when the port is not a USB device.
// The caller releases the result.
static io_registry_entry_t TX500CopyUSBDeviceForSerialPort(NSString *devicePath) {
    if (!devicePath.length) return 0;
    CFMutableDictionaryRef match = IOServiceMatching("IOSerialBSDClient");
    if (!match) return 0;
    CFDictionarySetValue(match, CFSTR("IOCalloutDevice"), (__bridge CFStringRef)devicePath);
    io_service_t serial = IOServiceGetMatchingService(kIOMainPortDefault, match); // consumes match
    if (!serial) return 0;
    io_registry_entry_t entry = serial;
    for (int depth = 0; depth < 12 && entry; depth++) {
        if (IOObjectConformsTo(entry, "IOUSBHostDevice")) return entry;
        io_registry_entry_t parent = 0;
        kern_return_t kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent);
        IOObjectRelease(entry);
        entry = kr == KERN_SUCCESS ? parent : 0;
    }
    if (entry) IOObjectRelease(entry);
    return 0;
}

// A known sound chip on the same hub as the serial port's chip; 0 when none. The caller
// releases the result.
static io_registry_entry_t TX500CopySoundChipBesideSerialPort(NSString *devicePath) {
    io_registry_entry_t serialChip = TX500CopyUSBDeviceForSerialPort(devicePath);
    if (!serialChip) return 0;
    io_registry_entry_t hub = 0, found = 0;
    // Only behind a hub: a serial adapter plugged straight into the Mac has the Mac's own
    // controller as its parent, and every other device on that controller is none of our business.
    if (IORegistryEntryGetParentEntry(serialChip, "IOUSB", &hub) == KERN_SUCCESS && hub && IOObjectConformsTo(hub, "IOUSBHostDevice")) {
        io_iterator_t children = 0;
        if (IORegistryEntryGetChildIterator(hub, "IOUSB", &children) == KERN_SUCCESS) {
            io_registry_entry_t child;
            while ((child = IOIteratorNext(children))) {
                if (!found && !IOObjectIsEqualTo(child, serialChip) && IOObjectConformsTo(child, "IOUSBHostDevice") &&
                    TX500IsKnownSoundChipVendor(TX500USBNumber(child, CFSTR("idVendor")))) found = child;
                else IOObjectRelease(child);
            }
            IOObjectRelease(children);
        }
    }
    if (hub) IOObjectRelease(hub);
    IOObjectRelease(serialChip);
    return found;
}

@implementation TX500USBSoundChip

+ (uint32_t)locationOfSoundChipBesideSerialPort:(NSString *)devicePath {
    io_registry_entry_t chip = TX500CopySoundChipBesideSerialPort(devicePath);
    if (!chip) return 0;
    long location = TX500USBNumber(chip, CFSTR("locationID"));
    IOObjectRelease(chip);
    return location > 0 ? (uint32_t)location : 0;
}

+ (BOOL)restartSoundChipBesideSerialPort:(NSString *)devicePath {
    io_registry_entry_t chip = TX500CopySoundChipBesideSerialPort(devicePath);
    if (!chip) return NO;
    IOCFPlugInInterface **plugin = NULL; SInt32 score = 0;
    kern_return_t kr = IOCreatePlugInInterfaceForService(chip, kIOUSBDeviceUserClientTypeID, kIOCFPlugInInterfaceID, &plugin, &score);
    IOObjectRelease(chip);
    if (kr != KERN_SUCCESS || !plugin) return NO;
    IOUSBDeviceInterface **device = NULL;
    (*plugin)->QueryInterface(plugin, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID), (LPVOID *)&device);
    (*plugin)->Release(plugin);
    if (!device) return NO;
    IOReturn opened = (*device)->USBDeviceOpen(device); // not required for the request; closed again below
    IOReturn asked = (*device)->USBDeviceReEnumerate(device, 0);
    if (opened == kIOReturnSuccess) (*device)->USBDeviceClose(device);
    (*device)->Release(device);
    return asked == kIOReturnSuccess;
}

+ (NSString *)audioUIDComponentForLocation:(uint32_t)location {
    return [NSString stringWithFormat:@"%x", location];
}

@end
