#import <Foundation/Foundation.h>
#import <sys/socket.h>
#import <netinet/in.h>
#import <arpa/inet.h>
#import <unistd.h>
#import "TX500StationCore.h"
#import "TX500RigctlServer.h"
static NSUInteger checks;
static void Check(BOOL ok,NSString *why) { checks++; if(!ok) { fprintf(stderr,"FAIL: %s\n",why.UTF8String); exit(1); } }

// An in-memory TX-500: answers the Kenwood reads the server uses and records what it was told.
@interface FakeRigRadio : NSObject
@property(atomic) NSMutableDictionary *state;
@property(atomic) NSMutableArray *commands;
@end
@implementation FakeRigRadio
- (instancetype)init { if((self=[super init])) { _state=[@{@"frequency":@7074000,@"mode":@6,@"rxVFO":@0,@"txVFO":@0,@"xit":@0,@"vox":@0,@"tx":@0} mutableCopy]; _commands=[NSMutableArray array]; } return self; }
- (NSDictionary *)readState:(NSError **)error { @synchronized(self) { return [self.state copy]; } }
- (BOOL)setTransmit:(BOOL)tx error:(NSError **)error { @synchronized(self) { [self.commands addObject:tx ? @"TX;" : @"RX;"]; self.state[@"tx"]=@(tx); } return YES; }
- (NSString *)query:(NSString *)q error:(NSError **)error {
    @synchronized(self) {
        if([q isEqual:@"FA;"]) return [NSString stringWithFormat:@"FA%011lld;",[self.state[@"frequency"] longLongValue]];
        if([q isEqual:@"MD;"]) return [NSString stringWithFormat:@"MD%ld;",(long)[self.state[@"mode"] integerValue]];
        if([q isEqual:@"PT;"]) return [NSString stringWithFormat:@"PT%d;",[self.state[@"tx"] boolValue] ? 1 : 0];
    }
    return nil;
}
- (BOOL)send:(NSString *)c error:(NSError **)error {
    @synchronized(self) {
        [self.commands addObject:c];
        if([c hasPrefix:@"FA"]) self.state[@"frequency"]=@([[c substringWithRange:NSMakeRange(2,c.length-3)] longLongValue]);
        if([c hasPrefix:@"MD"]) self.state[@"mode"]=@([[c substringWithRange:NSMakeRange(2,c.length-3)] integerValue]);
    }
    return YES;
}
- (void)close {}
- (BOOL)sent:(NSString *)command { @synchronized(self) { return [self.commands containsObject:command]; } }
- (long long)value:(NSString *)key { @synchronized(self) { return [self.state[key] longLongValue]; } }
@end

// A core whose safety clocks the test moves by hand.
@interface ClockCore : TX500StationCore
@property(atomic) double fixtureContinuous, fixtureWall;
@end
@implementation ClockCore
- (double)continuousSafetyTime { return self.fixtureContinuous; }
- (double)wallSafetyTime { return self.fixtureWall; }
@end

static NSString *Ask(TX500RigctlServer *server,NSString *line) { BOOL hangUp=NO; return [server replyForLine:line client:7 shouldClose:&hangUp]; }

static void TestProtocol(void) {
    TX500StationCore *core=[TX500StationCore new]; FakeRigRadio *radio=[FakeRigRadio new];
    core.transportFactory=^id(NSString *path) { (void)path; return radio; };
    [core selectOwner:@"Station" port:@"fixture-rigctl" error:nil];
    TX500RigctlServer *server=[[TX500RigctlServer alloc] initWithCore:core];

    Check([Ask(server,@"f") isEqual:@"7074000\n"],@"f reports the dial in Hz");
    Check([Ask(server,@"\\get_freq") isEqual:@"7074000\n"],@"The long command name gives the same answer");
    Check([Ask(server,@"m") isEqual:@"PKTUSB\n2400\n"],@"DIG (MD6) is reported as PKTUSB");
    Check([Ask(server,@"t") isEqual:@"0\n"],@"t reports receive");
    Check([Ask(server,@"v") isEqual:@"VFOA\n"] && [Ask(server,@"\\chk_vfo") isEqual:@"0\n"],@"VFO questions have fixed answers");
    Check([Ask(server,@"\\dump_state") hasPrefix:@"0\n"],@"dump_state starts with protocol version 0");
    Check([Ask(server,@"w FA;") isEqual:@"RPRT -4\n"],@"Raw CAT pass-through is not offered");
    Check([Ask(server,@"F 99") isEqual:@"RPRT -1\n"],@"An out-of-range frequency is invalid");

    Check([Ask(server,@"F 7102000.000000") isEqual:@"RPRT 0\n"],@"F tunes and reports success");
    Check([radio value:@"frequency"]==7102000 && [radio value:@"mode"]==6,@"Tuning moves the dial and keeps the mode");
    Check([Ask(server,@"M USB 2400") isEqual:@"RPRT 0\n"] && [radio value:@"mode"]==2,@"M changes the mode");
    Check([Ask(server,@"M PKTUSB 3000") isEqual:@"RPRT 0\n"] && [radio value:@"mode"]==6,@"M PKTUSB selects DIG");
    Check([Ask(server,@"M BOGUS") isEqual:@"RPRT -1\n"],@"An unknown mode is invalid");

    // The sequence xara uses: T 0 on open, then T 1 / T 0 around each burst.
    Check([Ask(server,@"T 0") isEqual:@"RPRT 0\n"] && ![radio sent:@"TX;"],@"T 0 on a receiving radio succeeds without keying");
    Check([Ask(server,@"T 1") isEqual:@"RPRT 0\n"] && [radio value:@"tx"]==1,@"T 1 keys the radio");
    Check([Ask(server,@"t") isEqual:@"1\n"],@"t reports transmit");
    Check([Ask(server,@"F 7105000") isEqual:@"RPRT -9\n"] && [radio value:@"frequency"]==7102000,@"A keyed radio is not retuned");
    BOOL hangUp=NO;
    Check([[server replyForLine:@"T 1" client:8 shouldClose:&hangUp] isEqual:@"RPRT -9\n"],@"A second program cannot key while the first holds TX");
    Check([Ask(server,@"T 0") isEqual:@"RPRT 0\n"] && [radio value:@"tx"]==0,@"T 0 returns to receive");

    // Another station takes the radio: reads go on, changes are refused.
    [core selectOwner:@"Digital" port:@"fixture-rigctl" error:nil];
    NSUInteger before=0; @synchronized(radio) { before=radio.commands.count; }
    Check([Ask(server,@"T 1") isEqual:@"RPRT -9\n"] && [radio value:@"tx"]==0,@"PTT is refused while FT8 controls the radio");
    Check([Ask(server,@"F 7105000") isEqual:@"RPRT -9\n"],@"Tuning is refused while FT8 controls the radio");
    NSUInteger after=0; @synchronized(radio) { after=radio.commands.count; }
    Check(before==after,@"A refused change sends nothing to the radio");
    Check([Ask(server,@"f") isEqual:@"7102000\n"],@"Reads still work while another station controls the radio");

    hangUp=NO; [server replyForLine:@"q" client:7 shouldClose:&hangUp];
    Check(hangUp,@"q asks for the connection to be closed");
}

// The modem page has its own owner: a longer TX limit than the Station screens, and DIG only.
static void TestWinlinkOwner(void) {
    ClockCore *core=[ClockCore new]; FakeRigRadio *radio=[FakeRigRadio new];
    core.transportFactory=^id(NSString *path) { (void)path; return radio; };
    TX500RigctlServer *server=[[TX500RigctlServer alloc] initWithCore:core];
    server.controlOwners=@[@"Winlink",@"Station"];

    [core selectOwner:@"Station" port:@"fixture-winlink" error:nil];
    Check([Ask(server,@"T 1") isEqual:@"RPRT 0\n"] && [Ask(server,@"T 0") isEqual:@"RPRT 0\n"],@"With both owners allowed, the Station screens still work");

    [core selectOwner:@"Winlink" port:@"fixture-winlink" error:nil];
    @synchronized(radio) { radio.state[@"mode"]=@2; }
    Check([Ask(server,@"T 1") isEqual:@"RPRT -9\n"] && [radio value:@"tx"]==0,@"The modem cannot key a radio that is not in DIG");
    @synchronized(radio) { radio.state[@"mode"]=@6; }
    Check([Ask(server,@"T 1") isEqual:@"RPRT 0\n"] && [radio value:@"tx"]==1,@"The modem keys a radio in DIG");
    core.fixtureContinuous=20; core.fixtureWall=20;
    [NSThread sleepForTimeInterval:0.3];
    Check([radio value:@"tx"]==1,@"A 20 s burst is inside the modem owner's limit");
    core.fixtureContinuous=36; core.fixtureWall=36;
    for(int i=0; i<20 && [radio value:@"tx"]; i++) [NSThread sleepForTimeInterval:0.05];
    Check([radio value:@"tx"]==0 && !core.ownsTX,@"The core still ends a transmission that outlives the modem's own limit");
    [core acknowledgeTransmitSafetyNotice];

    [core selectOwner:@"Digital" port:@"fixture-winlink" error:nil];
    Check([Ask(server,@"T 1") isEqual:@"RPRT -9\n"],@"FT8 still keeps the radio to itself");
}

static int Connect(uint16_t port) {
    int fd=socket(AF_INET,SOCK_STREAM,0);
    struct sockaddr_in address; memset(&address,0,sizeof(address));
    address.sin_len=sizeof(address); address.sin_family=AF_INET; address.sin_port=htons(port); address.sin_addr.s_addr=htonl(INADDR_LOOPBACK);
    if(fd<0 || connect(fd,(struct sockaddr *)&address,sizeof(address))!=0) { if(fd>=0) close(fd); return -1; }
    struct timeval wait={3,0}; setsockopt(fd,SOL_SOCKET,SO_RCVTIMEO,&wait,sizeof(wait));
    return fd;
}
static NSString *Exchange(int fd,const char *line) {
    if(write(fd,line,strlen(line))!=(ssize_t)strlen(line)) return @"";
    char buffer[256]; size_t used=0;
    while(used<sizeof(buffer)-1) {
        ssize_t count=read(fd,buffer+used,sizeof(buffer)-1-used);
        if(count<=0) break;
        used+=(size_t)count;
        if(buffer[used-1]=='\n') break;
    }
    return [[NSString alloc] initWithBytes:buffer length:used encoding:NSUTF8StringEncoding] ?: @"";
}
static void TestSockets(void) {
    TX500StationCore *core=[TX500StationCore new]; FakeRigRadio *radio=[FakeRigRadio new];
    core.transportFactory=^id(NSString *path) { (void)path; return radio; };
    [core selectOwner:@"Station" port:@"fixture-rigctl-socket" error:nil];
    TX500RigctlServer *server=[[TX500RigctlServer alloc] initWithCore:core];
    NSError *error=nil;
    Check([server startOnPort:0 error:&error] && server.isRunning && server.port>0,@"The server starts on a free loopback port");
    TX500RigctlServer *second=[[TX500RigctlServer alloc] initWithCore:core];
    Check(![second startOnPort:server.port error:&error] && [error.localizedDescription containsString:@"already in use"],@"A busy port is reported in plain words");

    uint16_t port=server.port;
    int fd=Connect(port);
    Check(fd>=0,@"A local program can connect");
    Check([Exchange(fd,"T 0\n") isEqual:@"RPRT 0\n"],@"Opening handshake (T 0) is acknowledged over TCP");
    Check([Exchange(fd,"f\n") isEqual:@"7074000\n"],@"The dial is readable over TCP");
    int tuner=Connect(port);
    Check(tuner>=0 && [Exchange(tuner,"F 7102000\n") isEqual:@"RPRT 0\n"],@"A second short connection can tune, as xara does");
    close(tuner);
    Check([Exchange(fd,"T 1\n") isEqual:@"RPRT 0\n"] && [radio value:@"tx"]==1,@"PTT keys over TCP");
    close(fd); // the modem crashed while transmitting
    for(int i=0; i<40 && [radio value:@"tx"]; i++) [NSThread sleepForTimeInterval:0.05];
    Check([radio value:@"tx"]==0 && [radio sent:@"RX;"] && !core.ownsTX,@"A program that disconnects while keyed leaves the radio on receive");

    fd=Connect(port);
    Check(fd>=0 && [Exchange(fd,"T 1\n") isEqual:@"RPRT 0\n"],@"PTT keys again on a new connection");
    [server stop];
    for(int i=0; i<40 && [radio value:@"tx"]; i++) [NSThread sleepForTimeInterval:0.05];
    Check([radio value:@"tx"]==0 && !server.isRunning,@"Stopping the server releases a keyed radio");
    close(fd);
    [NSThread sleepForTimeInterval:0.1];
    Check(Connect(port)<0,@"A stopped server accepts no connections");
}

int main(void) {
    @autoreleasepool {
        TestProtocol();
        TestWinlinkOwner();
        TestSockets();
        printf("PASS: rig control server (%lu checks)\n",(unsigned long)checks);
    }
    return 0;
}
