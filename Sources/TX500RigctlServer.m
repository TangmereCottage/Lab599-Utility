#import "TX500RigctlServer.h"
#import "TX500StationCore.h"
#import <sys/socket.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <arpa/inet.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>
#import <string.h>
#import <math.h>

// Hamlib result codes used in "RPRT n" replies.
static NSString *const kRigOK=@"RPRT 0\n";
static NSString *const kRigInvalid=@"RPRT -1\n";        // RIG_EINVAL
static NSString *const kRigNotImplemented=@"RPRT -4\n"; // RIG_ENIMPL
static NSString *const kRigTimeout=@"RPRT -5\n";        // RIG_ETIMEOUT
static NSString *const kRigRejected=@"RPRT -9\n";       // RIG_ERJCTED
static NSString *const kRigUnavailable=@"RPRT -11\n";   // RIG_ENAVAIL
static const NSUInteger kMaxClients=6;
static const NSUInteger kMaxLineBytes=4096;

static NSError *TX500RigctlError(NSString *text) {
    return [NSError errorWithDomain:@"TX500RigctlServer" code:1 userInfo:@{NSLocalizedDescriptionKey:text}];
}
// TX-500 MD numbers and their Hamlib names. DIG (MD6) is the only mode that takes USB audio.
static NSDictionary<NSNumber *,NSString *> *TX500RigctlModeNames(void) {
    return @{@1:@"LSB",@2:@"USB",@3:@"CW",@4:@"FM",@5:@"AM",@6:@"PKTUSB",@7:@"CWR",@9:@"PKTLSB"};
}
static NSInteger TX500RigctlModeNumber(NSString *name) {
    NSDictionary *numbers=@{@"LSB":@1,@"USB":@2,@"CW":@3,@"FM":@4,@"AM":@5,@"PKTUSB":@6,@"DIGU":@6,@"DATA":@6,@"DIG":@6,@"CWR":@7,@"PKTLSB":@9,@"DIGL":@9};
    return [numbers[name.uppercaseString] integerValue];
}

@implementation TX500RigctlServer {
    TX500StationCore *_core;
    int _listenFD;
    uint16_t _port;
    dispatch_source_t _acceptSource;
    dispatch_queue_t _acceptQueue, _clientQueue;
    NSMutableSet<NSNumber *> *_clients;
    int _keyedClient;
    NSString *_lastRejection;
    NSTimeInterval _lastRejectionTime;
}
- (instancetype)initWithCore:(TX500StationCore *)core {
    if((self=[super init])) {
        _core=core; _listenFD=-1; _keyedClient=-1; _controlOwners=@[@"Station"];
        _clients=[NSMutableSet set];
        _acceptQueue=dispatch_queue_create("com.lab599.rigctl.accept", DISPATCH_QUEUE_SERIAL);
        _clientQueue=dispatch_queue_create("com.lab599.rigctl.clients", DISPATCH_QUEUE_CONCURRENT);
    }
    return self;
}
- (void)dealloc { if(_acceptSource) dispatch_source_cancel(_acceptSource); }
- (BOOL)isRunning { @synchronized(self) { return _listenFD>=0; } }
- (uint16_t)port { @synchronized(self) { return _port; } }
- (NSString *)activeOwner {
    NSArray<NSString *> *owners=self.controlOwners; NSString *current=_core.owner;
    if(current.length && [owners containsObject:current]) return current;
    return owners.firstObject ?: @"Station";
}
- (void)log:(NSString *)message {
    void (^handler)(NSString *)=self.logHandler;
    if(handler) dispatch_async(dispatch_get_main_queue(), ^{ handler(message); });
}
// A client that keeps retrying a refused command writes one log line, not one per attempt.
- (void)logRejection:(NSString *)message {
    NSTimeInterval now=NSProcessInfo.processInfo.systemUptime;
    @synchronized(self) {
        if([_lastRejection isEqual:message] && now-_lastRejectionTime<10) return;
        _lastRejection=[message copy]; _lastRejectionTime=now;
    }
    [self log:message];
}

#pragma mark Listening

- (BOOL)startOnPort:(uint16_t)port error:(NSError **)error {
    @synchronized(self) {
        if(_listenFD>=0) return YES;
        int fd=socket(AF_INET,SOCK_STREAM,0);
        if(fd<0) { if(error) *error=TX500RigctlError([NSString stringWithFormat:@"Could not create the rig control socket (%s).",strerror(errno)]); return NO; }
        int yes=1; setsockopt(fd,SOL_SOCKET,SO_REUSEADDR,&yes,sizeof(yes));
        struct sockaddr_in address; memset(&address,0,sizeof(address));
        address.sin_len=sizeof(address); address.sin_family=AF_INET; address.sin_port=htons(port);
        address.sin_addr.s_addr=htonl(INADDR_LOOPBACK); // this Mac only, never the network
        if(bind(fd,(struct sockaddr *)&address,sizeof(address))!=0 || listen(fd,4)!=0) {
            int code=errno; close(fd);
            if(error) *error=TX500RigctlError(code==EADDRINUSE ?
                [NSString stringWithFormat:@"Port %u is already in use. Another rig control program (rigctld, flrig) may be running.",(unsigned)port] :
                [NSString stringWithFormat:@"Could not listen on port %u (%s).",(unsigned)port,strerror(code)]);
            return NO;
        }
        socklen_t length=sizeof(address);
        if(getsockname(fd,(struct sockaddr *)&address,&length)==0) _port=ntohs(address.sin_port); else _port=port;
        int flags=fcntl(fd,F_GETFL,0); if(flags>=0) fcntl(fd,F_SETFL,flags|O_NONBLOCK);
        _listenFD=fd;
        dispatch_source_t source=dispatch_source_create(DISPATCH_SOURCE_TYPE_READ,(uintptr_t)fd,0,_acceptQueue);
        __weak typeof(self) weakSelf=self;
        dispatch_source_set_event_handler(source, ^{ [weakSelf acceptClientFrom:fd]; });
        dispatch_source_set_cancel_handler(source, ^{ close(fd); });
        _acceptSource=source;
        dispatch_resume(source);
    }
    return YES;
}
- (void)stop {
    dispatch_source_t source=nil;
    @synchronized(self) {
        source=_acceptSource; _acceptSource=nil; _listenFD=-1; _port=0;
        // Each client loop sees end-of-file, releases a keyed radio and closes its own socket.
        for(NSNumber *client in _clients) shutdown(client.intValue,SHUT_RDWR);
    }
    if(source) dispatch_source_cancel(source);
}
- (void)acceptClientFrom:(int)listenFD {
    int client=accept(listenFD,NULL,NULL);
    if(client<0) return;
    int flags=fcntl(client,F_GETFL,0); if(flags>=0) fcntl(client,F_SETFL,flags & ~O_NONBLOCK);
    int yes=1;
    setsockopt(client,SOL_SOCKET,SO_NOSIGPIPE,&yes,sizeof(yes));
    setsockopt(client,IPPROTO_TCP,TCP_NODELAY,&yes,sizeof(yes));
    BOOL refused;
    @synchronized(self) {
        refused=_listenFD<0 || _clients.count>=kMaxClients;
        if(!refused) [_clients addObject:@(client)];
    }
    if(refused) { close(client); return; }
    dispatch_async(_clientQueue, ^{ [self serveClient:client]; });
}
- (BOOL)writeString:(NSString *)text to:(int)client {
    NSData *data=[text dataUsingEncoding:NSUTF8StringEncoding];
    const char *bytes=data.bytes; NSUInteger sent=0;
    while(sent<data.length) {
        ssize_t count=write(client,bytes+sent,data.length-sent);
        if(count<0 && errno==EINTR) continue;
        if(count<=0) return NO;
        sent+=(NSUInteger)count;
    }
    return YES;
}
- (void)serveClient:(int)client {
    NSMutableData *pending=[NSMutableData data];
    char buffer[512]; BOOL finished=NO;
    while(!finished) {
        ssize_t count=read(client,buffer,sizeof(buffer));
        if(count<0 && errno==EINTR) continue;
        if(count<=0) break;
        [pending appendBytes:buffer length:(NSUInteger)count];
        for(;;) {
            const char *bytes=pending.bytes;
            const char *newline=pending.length ? memchr(bytes,'\n',pending.length) : NULL;
            if(!newline) break;
            NSUInteger length=(NSUInteger)(newline-bytes);
            NSString *line=[[NSString alloc] initWithBytes:bytes length:length encoding:NSUTF8StringEncoding] ?: @"";
            [pending replaceBytesInRange:NSMakeRange(0,length+1) withBytes:NULL length:0];
            BOOL shouldClose=NO;
            NSString *reply=[self replyForLine:line client:client shouldClose:&shouldClose];
            if(reply.length && ![self writeString:reply to:client]) { finished=YES; break; }
            if(shouldClose) { finished=YES; break; }
        }
        if(pending.length>kMaxLineBytes) break; // not a rig control client
    }
    [self clientEnded:client];
}
- (void)clientEnded:(int)client {
    BOOL wasKeyed;
    @synchronized(self) {
        wasKeyed=(_keyedClient==client);
        if(wasKeyed) _keyedClient=-1;
        [_clients removeObject:@(client)];
        close(client);
    }
    if(!wasKeyed || !_core.ownsTX) return;
    // The program that keyed the radio went away without unkeying: never leave the carrier up.
    NSError *failure=nil;
    BOOL released=[_core transmit:NO owner:[self activeOwner] error:&failure];
    [self log:released ? @"Rig control: the program that keyed the radio disconnected; receive restored." :
        [NSString stringWithFormat:@"Rig control: the program that keyed the radio disconnected and receive was NOT confirmed (%@). Check the radio.",failure.localizedDescription ?: @"no CAT reply"]];
}

#pragma mark Protocol

// The number inside a Kenwood reply such as FA00007074000; or MD6; (nil without a usable reply).
- (NSNumber *)radioValue:(NSString *)command {
    NSError *failure=nil;
    NSString *reply=[_core query:command timeout:0.5 error:&failure];
    NSString *prefix=[command substringToIndex:2];
    if(reply.length<4 || ![reply hasPrefix:prefix] || ![reply hasSuffix:@";"]) {
        // Say why in the app's log: "no reply" over the wire tells the operator nothing.
        NSString *owner=_core.owner;
        [self logRejection:[NSString stringWithFormat:@"Rig control: could not read the radio (%@ got %@). %@ Radio control: %@.",command,
            reply.length ? reply : @"no reply",failure.localizedDescription ?: @"",owner.length ? owner : @"none, the CAT port is not open on this screen"]];
        return nil;
    }
    return @([[reply substringWithRange:NSMakeRange(2,reply.length-3)] longLongValue]);
}
- (NSString *)rejected:(NSString *)what error:(NSError *)failure {
    [self logRejection:[NSString stringWithFormat:@"Rig control: %@ refused. %@",what,failure.localizedDescription ?: _core.status ?: @"No reason given."]];
    return kRigRejected;
}
- (NSString *)dumpState {
    // Protocol 0 capability block that Hamlib's NET rigctl client reads when it opens.
    // Modes 0xcaf = AM CW USB LSB FM CWR PKTLSB PKTUSB.
    return @"0\n2\n2\n"
        @"500000.000000 56000000.000000 0xcaf -1 -1 0x1 0x1\n0 0 0 0 0 0 0\n"
        @"1800000.000000 54000000.000000 0xcaf 1000 10000 0x1 0x1\n0 0 0 0 0 0 0\n"
        @"0xcaf 1\n0 0\n"
        @"0xc0c 2400\n0x82 500\n0 0\n"
        @"0\n0\n0\n0\n0\n0\n"
        @"0x0\n0x0\n0x0\n0x0\n0x0\n0x0\n";
}
- (NSString *)replyForLine:(NSString *)rawLine client:(int)client shouldClose:(BOOL *)shouldClose {
    if(shouldClose) *shouldClose=NO;
    NSString *line=[rawLine stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
    if(!line.length) return @"";
    NSMutableArray<NSString *> *parts=[NSMutableArray array];
    for(NSString *part in [line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
        if(part.length) [parts addObject:part];
    NSString *command=parts.firstObject;
    [parts removeObjectAtIndex:0];
    if([command hasPrefix:@"\\"]) {
        NSString *name=[command substringFromIndex:1];
        NSDictionary *shortForms=@{@"get_freq":@"f",@"set_freq":@"F",@"get_mode":@"m",@"set_mode":@"M",@"get_ptt":@"t",@"set_ptt":@"T",
            @"get_vfo":@"v",@"set_vfo":@"V",@"get_split_vfo":@"s",@"set_split_vfo":@"S",@"quit":@"q"};
        if(shortForms[name]) command=shortForms[name];
        else if([name isEqual:@"dump_state"]) return [self dumpState];
        else if([name isEqual:@"chk_vfo"]) return @"0\n";
        else if([name isEqual:@"get_powerstat"]) return @"1\n";
        else return kRigNotImplemented;
    }
    NSString *owner=[self activeOwner];
    if([command isEqual:@"q"] || [command isEqual:@"Q"]) { if(shouldClose) *shouldClose=YES; return @""; }

    if([command isEqual:@"f"]) {
        NSNumber *hz=[self radioValue:@"FA;"];
        return hz ? [NSString stringWithFormat:@"%lld\n",hz.longLongValue] : kRigTimeout;
    }
    if([command isEqual:@"m"]) {
        NSNumber *mode=[self radioValue:@"MD;"];
        if(!mode) return kRigTimeout;
        NSString *name=TX500RigctlModeNames()[mode] ?: @"USB";
        return [NSString stringWithFormat:@"%@\n%d\n",name,(mode.integerValue==3 || mode.integerValue==7) ? 500 : 2400];
    }
    if([command isEqual:@"t"]) {
        NSNumber *tx=[self radioValue:@"PT;"];
        return tx ? [NSString stringWithFormat:@"%d\n",tx.boolValue ? 1 : 0] : kRigTimeout;
    }
    if([command isEqual:@"v"]) return @"VFOA\n";
    if([command isEqual:@"s"]) return @"0\nVFOA\n";
    if([command isEqual:@"V"]) {
        NSString *vfo=parts.firstObject.uppercaseString;
        return [@[@"VFOA",@"CURRVFO",@"MAIN",@"VFO"] containsObject:vfo ?: @""] ? kRigOK : kRigUnavailable;
    }
    if([command isEqual:@"S"]) return (parts.count && parts[0].integerValue==0) ? kRigOK : kRigUnavailable;

    if([command isEqual:@"F"]) {
        // "F 7102000" or "F 7102000.000000"; a VFO name may come first.
        double requested=parts.lastObject.doubleValue;
        if(!parts.count || !isfinite(requested) || requested<500000 || requested>56000000) return kRigInvalid;
        uint64_t hz=(uint64_t)llround(requested);
        NSNumber *mode=[self radioValue:@"MD;"];
        if(!mode) return kRigTimeout;
        NSError *failure=nil;
        if(![_core tune:hz mode:mode.integerValue owner:owner error:&failure])
            return [self rejected:[NSString stringWithFormat:@"tuning to %.6f MHz",hz/1e6] error:failure];
        [self log:[NSString stringWithFormat:@"Rig control: tuned to %.6f MHz for another program.",hz/1e6]];
        return kRigOK;
    }
    if([command isEqual:@"M"]) {
        // "M PKTUSB 3000"; the passband is the radio's own.
        NSString *name=nil;
        for(NSString *part in parts) if(TX500RigctlModeNumber(part)) { name=part; break; }
        NSInteger mode=name ? TX500RigctlModeNumber(name) : 0;
        if(!mode) return kRigInvalid;
        NSNumber *current=[self radioValue:@"MD;"];
        if(current && current.integerValue==mode) return kRigOK;
        NSNumber *hz=[self radioValue:@"FA;"];
        if(!hz) return kRigTimeout;
        NSError *failure=nil;
        if(![_core tune:hz.unsignedLongLongValue mode:mode owner:owner error:&failure])
            return [self rejected:[NSString stringWithFormat:@"changing mode to %@",name.uppercaseString] error:failure];
        return kRigOK;
    }
    if([command isEqual:@"T"]) {
        if(!parts.count) return kRigInvalid;
        BOOL key=parts.lastObject.integerValue!=0;
        @synchronized(self) {
            // One program keys at a time. A stale entry (the core's own time limit already released
            // the radio) does not lock the others out.
            if(key && _keyedClient>=0 && _keyedClient!=client && _core.ownsTX) return kRigRejected;
        }
        NSError *failure=nil;
        if(![_core transmit:key owner:owner error:&failure])
            return [self rejected:key ? @"transmit" : @"return to receive" error:failure];
        @synchronized(self) {
            if(key) _keyedClient=client;
            else if(_keyedClient==client) _keyedClient=-1;
        }
        return kRigOK;
    }
    return kRigNotImplemented;
}
@end
