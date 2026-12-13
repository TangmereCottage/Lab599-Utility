#import "TX500XaraModem.h"
#import <dlfcn.h>
#import <stdbool.h>

typedef struct XaraModem XaraModem;
typedef const char *(*XaraVersionFn)(void);
typedef XaraModem *(*XaraStartFn)(const char *const *argv, size_t argc);
typedef bool (*XaraRunningFn)(const XaraModem *modem);
typedef uint8_t (*XaraStopFn)(XaraModem *modem);
typedef bool (*XaraNextFn)(char *buffer, size_t capacity);

@implementation TX500XaraModem {
    void *_library;
    XaraVersionFn _versionFn;
    XaraStartFn _startFn;
    XaraRunningFn _runningFn;
    XaraStopFn _stopFn;
    XaraNextFn _nextLogFn, _nextReceivedFn;
    XaraModem *_modem;
    NSString *_version, *_unavailableReason;
}
+ (instancetype)sharedModem {
    static TX500XaraModem *shared; static dispatch_once_t once;
    dispatch_once(&once, ^{ shared=[TX500XaraModem new]; });
    return shared;
}
- (instancetype)init {
    if((self=[super init])) { _version=@""; _unavailableReason=@""; [self load]; }
    return self;
}
- (void)load {
    NSMutableArray<NSString *> *candidates=[NSMutableArray array];
    NSString *override=NSProcessInfo.processInfo.environment[@"LAB599_XARA_LIB"];
    if(override.length) [candidates addObject:override];
    NSString *frameworks=NSBundle.mainBundle.privateFrameworksPath;
    if(frameworks.length) [candidates addObject:[frameworks stringByAppendingPathComponent:@"libxara_ffi.dylib"]];
    NSString *lastError=@"";
    for(NSString *path in candidates) {
        if(![NSFileManager.defaultManager fileExistsAtPath:path]) continue;
        void *library=dlopen(path.fileSystemRepresentation,RTLD_NOW|RTLD_LOCAL);
        if(!library) { const char *reason=dlerror(); lastError=[NSString stringWithFormat:@"%@ could not be loaded (%s).",path.lastPathComponent,reason ?: "unknown reason"]; continue; }
        _versionFn=(XaraVersionFn)dlsym(library,"xara_version");
        _startFn=(XaraStartFn)dlsym(library,"xara_start");
        _runningFn=(XaraRunningFn)dlsym(library,"xara_running");
        _stopFn=(XaraStopFn)dlsym(library,"xara_stop");
        _nextLogFn=(XaraNextFn)dlsym(library,"xara_next_log");
        _nextReceivedFn=(XaraNextFn)dlsym(library,"xara_next_received");
        if(!_versionFn || !_startFn || !_runningFn || !_stopFn || !_nextLogFn || !_nextReceivedFn) {
            lastError=[NSString stringWithFormat:@"%@ is not a usable xara library (functions missing).",path.lastPathComponent];
            _versionFn=NULL; _startFn=NULL; _runningFn=NULL; _stopFn=NULL; _nextLogFn=NULL; _nextReceivedFn=NULL;
            dlclose(library); continue;
        }
        _library=library;
        const char *version=_versionFn();
        _version=version ? (@(version) ?: @"") : @"";
        return;
    }
    _unavailableReason=lastError.length ? lastError :
        @"This build of the app does not include the xara modem. Build xara (cargo build --release -p xara-ffi) next to this repository, then rebuild the app.";
}
- (BOOL)available { return _library!=NULL; }
- (NSString *)version { return _version; }
- (NSString *)unavailableReason { return _unavailableReason; }
- (BOOL)started { @synchronized(self) { return _modem!=NULL; } }
- (BOOL)running { @synchronized(self) { return _modem!=NULL && _runningFn(_modem); } }
- (BOOL)startWithArguments:(NSArray<NSString *> *)arguments error:(NSError **)error {
    NSString *problem=nil;
    @synchronized(self) {
        if(!_library) problem=_unavailableReason;
        else if(_modem) problem=@"The modem is already running.";
        else {
            size_t count=arguments.count;
            const char **argv=calloc(count ? count : 1,sizeof(char *));
            for(size_t i=0; i<count; i++) argv[i]=arguments[i].UTF8String; // xara copies them before returning
            _modem=_startFn(argv,count);
            free(argv);
            if(!_modem) problem=@"The modem could not be started (another copy is already running in this app).";
        }
    }
    if(problem && error) *error=[NSError errorWithDomain:@"TX500XaraModem" code:1 userInfo:@{NSLocalizedDescriptionKey:problem}];
    return problem==nil;
}
- (NSInteger)stop {
    XaraModem *modem=NULL;
    @synchronized(self) { modem=_modem; _modem=NULL; }
    return modem ? (NSInteger)_stopFn(modem) : 0;
}
- (NSArray<NSString *> *)drainLog {
    NSMutableArray<NSString *> *lines=[NSMutableArray array];
    if(!_library) return lines;
    char buffer[2048];
    while(lines.count<500 && _nextLogFn(buffer,sizeof(buffer))) {
        NSString *line=[NSString stringWithUTF8String:buffer];
        if(line) [lines addObject:line];
    }
    return lines;
}
- (NSString *)drainReceived {
    NSMutableString *text=[NSMutableString string];
    if(!_library) return text;
    char buffer[2048]; NSUInteger pieces=0;
    while(pieces++<200 && _nextReceivedFn(buffer,sizeof(buffer))) {
        NSString *piece=[NSString stringWithUTF8String:buffer];
        if(piece) [text appendString:piece];
    }
    return text;
}
@end
