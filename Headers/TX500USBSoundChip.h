#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

// A radio interface such as the Digirig holds two USB devices behind one small hub: a serial
// chip for CAT and a sound chip. On some Macs the sound chip is found at plug-in but its set-up
// is never finished, so it stays on the USB bus without an audio device, while the serial chip
// beside it works. Asking macOS to set that one device up again (re-enumerate) starts it without
// anyone touching the cable. Only a known sound chip sharing a hub with the given serial port
// is ever looked at or restarted.
@interface TX500USBSoundChip : NSObject
// The USB location of a known sound chip on the same hub as the serial port's chip; 0 when the
// port is not a USB serial chip behind a hub, or no such sound chip is beside it.
+ (uint32_t)locationOfSoundChipBesideSerialPort:(NSString *)devicePath;
// Asks macOS to set that sound chip up again. NO when there is none or the request was refused.
+ (BOOL)restartSoundChipBesideSerialPort:(NSString *)devicePath;
// The part of a Core Audio device ID that names a USB location ("120000" for 0x00120000).
+ (NSString *)audioUIDComponentForLocation:(uint32_t)location;
@end
NS_ASSUME_NONNULL_END
