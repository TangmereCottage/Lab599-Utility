#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN
@class TX500StationCore;

// A small rigctld-compatible listener (the Hamlib "NET rigctl" text protocol) so that a modem
// or mail client on this Mac can read the dial and key the radio through the app's one CAT
// connection instead of opening the serial port itself.
//
// It listens on the loopback address only. Reads (frequency, mode, PTT) are always answered.
// Changes (tune, mode, PTT) go through TX500StationCore as one of `controlOwners`, so the core's
// own rules apply unchanged: they are refused while another station (FT8, CW, Voice, Live Audio)
// controls the radio, a keyed radio cannot be retuned, and the core's TX time limit still runs.
@interface TX500RigctlServer : NSObject
- (instancetype)initWithCore:(TX500StationCore *)core;
// The owners a client may act as. It acts as whichever of them controls the radio right now,
// else as the first, which the core then refuses. Default: "Station" only.
@property(atomic, copy) NSArray<NSString *> *controlOwners;
@property(atomic, copy, nullable) void (^logHandler)(NSString *message); // called on the main queue
@property(nonatomic, readonly, getter=isRunning) BOOL running;
@property(nonatomic, readonly) uint16_t port;                          // bound port; 0 while stopped
// port 0 asks the system for a free port (tests). Starting twice is harmless.
- (BOOL)startOnPort:(uint16_t)port error:(NSError **)error;
// Stops listening and disconnects clients; a client that keyed the radio has it released.
- (void)stop;
// One protocol line in, the reply out ("" for nothing). `client` only identifies who keyed.
- (NSString *)replyForLine:(NSString *)line client:(int)client shouldClose:(BOOL *)shouldClose;
@end
NS_ASSUME_NONNULL_END
