#import "LDNetworkClient.h"
#import "LDMetalRenderer.h"
#import "LDLogger.h"
#import "LDUDPAssembler.h"
#import "../Shared/LanDeskUDP.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <VideoToolbox/VideoToolbox.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#import <compression.h>
#import <mach/mach_time.h>
#import <stdatomic.h>
#import <sys/socket.h>
#import <netdb.h>
#import <fcntl.h>
#import <unistd.h>
#import <errno.h>

@implementation LDDiscoveredHost
@end

static NSString *const kLDClientDeviceIdPref    = @"ld.client.deviceId";
static NSString *const kLDClientTrustTokensPref = @"ld.client.trustTokens";

static inline NSDictionary * _Nullable ld_json_dict(NSData *data) {
    if (!data || data.length == 0) return nil;
    id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [obj isKindOfClass:NSDictionary.class] ? (NSDictionary *)obj : nil;
}

static inline NSString * _Nullable ld_json_str(NSDictionary * _Nullable dict, NSString *key) {
    id val = dict[key];
    return [val isKindOfClass:NSString.class] ? (NSString *)val : nil;
}

static inline BOOL ld_json_bool(NSDictionary * _Nullable dict, NSString *key, BOOL fallback) {
    id val = dict[key];
    return [val isKindOfClass:NSNumber.class] ? [val boolValue] : fallback;
}

static inline int ld_json_int(NSDictionary * _Nullable dict, NSString *key, int fallback) {
    id val = dict[key];
    return [val isKindOfClass:NSNumber.class] ? [val intValue] : fallback;
}

static inline uint32_t ld_json_uint(NSDictionary * _Nullable dict, NSString *key, uint32_t fallback) {
    id val = dict[key];
    return [val isKindOfClass:NSNumber.class] ? [val unsignedIntValue] : fallback;
}

static inline BOOL ld_replay_window_accept(uint32_t seq, BOOL *hasMax, uint32_t *maxSeq, uint64_t *mask) {
    if (seq == 0) return NO;
    if (!(*hasMax)) {
        *hasMax = YES;
        *maxSeq = seq;
        *mask = 1ULL;
        return YES;
    }
    int32_t diff = (int32_t)(seq - *maxSeq);
    if (diff > 0) {
        if (diff >= 64) {
            *mask = 1ULL;
        } else {
            *mask = (*mask << diff) | 1ULL;
        }
        *maxSeq = seq;
        return YES;
    }
    uint32_t behind = (uint32_t)(-diff);
    if (behind >= 64) return NO;
    uint64_t bit = 1ULL << behind;
    if ((*mask & bit) != 0) return NO;
    *mask |= bit;
    return YES;
}

@interface LDNetworkClient () {
    LDUdpCryptoCtx _udpCryptoCtx;
    LDMousePayload _lastUdpMouse;
    LDKeyPayload _lastUdpKey;
}
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t videoQueue;
@property (nonatomic, strong) dispatch_queue_t udpQueue;
@property (nonatomic, strong) NSLock *videoGateLock;
@property (nonatomic, strong, nullable) nw_browser_t browser;
@property (nonatomic, strong, nullable) nw_connection_t connection;
@property (nonatomic, strong, nullable) nw_endpoint_t lastConnectEndpoint;
@property (nonatomic, assign) int udpFd;
@property (nonatomic, strong, nullable) dispatch_source_t udpReadSource;
@property (nonatomic, strong) NSMutableData *recvBuffer;
@property (nonatomic, assign) NSUInteger recvOffset;
@property (nonatomic, strong) NSMutableArray<LDDiscoveredHost *> *hosts;
@property (nonatomic, strong, nullable) dispatch_source_t pingTimer;
@property (nonatomic, strong, nullable) dispatch_source_t connectTimeoutTimer;
@property (nonatomic, strong, nullable) dispatch_source_t udpProbeTimer;
@property (nonatomic, strong, nullable) dispatch_source_t udpStaleTimer;

@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, assign, readwrite) BOOL isAuthenticated;
@property (nonatomic, copy, nullable) NSString *fileToken;

@property (nonatomic, copy) NSString *pendingPin;
@property (nonatomic, copy) NSString *currentEndpointKey;
@property (nonatomic, copy) NSString *clientId;
@property (nonatomic, assign) int pendingBitrateMbps;
@property (nonatomic, assign) int pendingFps;
@property (nonatomic, assign) BOOL pendingAudioEnabled;

@property (nonatomic, strong) NSMutableDictionary<NSString *, void (^)(BOOL, NSString *)> *fileCallbacks;
@property (nonatomic, assign) mach_timebase_info_data_t timebaseInfo;
@property (nonatomic, assign) uint32_t decodeEpoch;
@property (nonatomic, assign) int activeDecodeFrames;
@property (nonatomic, assign) BOOL waitingForKeyframe;
@property (nonatomic, assign) atomic_bool usingUDPAtomic;
@property (nonatomic, assign) atomic_uint udpGeneration;
@property (nonatomic, assign) atomic_uint_fast64_t dirtyTilesAtomic;
@property (nonatomic, assign) atomic_int_fast64_t lastUdpInboundMs;
@property (nonatomic, assign) CFTimeInterval lastUnifiedKeyframeReqAt;
@property (nonatomic, assign) uint32_t udpSessionId;
@property (nonatomic, assign) uint32_t expectedUdpSessionId;
@property (nonatomic, assign) uint16_t expectedUdpPort;
@property (nonatomic, strong, nullable) NSData *udpKey;
@property (nonatomic, strong) LDUDPAssembler *udpAssembler;
@property (nonatomic, strong) LDUDPAssembler *dirtyTileAssembler;
@property (nonatomic, assign) int udpProbeAttempts;
@property (nonatomic, assign) BOOL udpProbeExhausted;
@property (nonatomic, assign) uint32_t udpProbeSeq;
@property (nonatomic, assign) uint32_t udpMouseSeq;
@property (nonatomic, assign) uint32_t udpKeySeq;
@property (nonatomic, assign) BOOL hasLastUdpMouse;
@property (nonatomic, assign) BOOL hasLastUdpKey;
@property (nonatomic, assign) CFTimeInterval lastTcpInboundAt;
@property (nonatomic, assign) CFTimeInterval lastPingSentAt;
@property (nonatomic, assign) CFTimeInterval lastUdpInboundAt;
@property (nonatomic, assign) CFTimeInterval lastUdpProbeSentAt;
@property (nonatomic, assign) int udpRecvErrorStreak;
@property (nonatomic, assign) BOOL hasUdpVideoConfigFrameId;
@property (nonatomic, assign) uint32_t lastUdpVideoConfigFrameId;
@property (nonatomic, assign) BOOL hasUdpCursorFrameId;
@property (nonatomic, assign) uint32_t lastUdpCursorFrameId;
@property (nonatomic, assign) BOOL hasUdpTileReplayMax;
@property (nonatomic, assign) uint32_t udpTileReplayMax;
@property (nonatomic, assign) uint64_t udpTileReplayMask;
@end

@implementation LDNetworkClient

- (BOOL)usingUDPTransport {
    return atomic_load(&_usingUDPAtomic);
}

- (uint64_t)udpFecRecovered {
    return self.udpAssembler.fecRecoveredPackets;
}

- (uint64_t)udpDroppedFrames {
    return self.udpAssembler.droppedFrames;
}

- (uint64_t)dirtyTilesReceived {
    return atomic_load(&_dirtyTilesAtomic);
}

- (void)updateUsingUDP:(BOOL)usingUDP notify:(BOOL)notify {
    BOOL prev = atomic_exchange(&_usingUDPAtomic, usingUDP);
    if (notify && prev != usingUDP && self.onTransportModeChanged) {
        dispatch_async(dispatch_get_main_queue(), ^{
            if (self.onTransportModeChanged) {
                self.onTransportModeChanged(usingUDP);
            }
        });
    }
}

- (void)resetVideoGate {
    [self.videoGateLock lock];
    self.decodeEpoch += 1;
    self.activeDecodeFrames = 0;
    self.waitingForKeyframe = NO;
    self.lastUnifiedKeyframeReqAt = 0;
    [self.videoGateLock unlock];
}

- (void)dispatchOnVideoQueue:(dispatch_block_t)block {
    if (block) {
        dispatch_async(self.videoQueue, block);
    }
}

- (void)requestKeyframeThrottled {
    BOOL shouldSend = NO;
    CFTimeInterval now = CACurrentMediaTime();
    [self.videoGateLock lock];
    if ((now - self.lastUnifiedKeyframeReqAt) >= 0.15) {
        self.lastUnifiedKeyframeReqAt = now;
        shouldSend = YES;
    }
    [self.videoGateLock unlock];
    if (shouldSend) {
        [self sendControlJSON:@{@"cmd": @"requestKeyframe"}];
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _netQueue = dispatch_queue_create("com.landesk.client.net", DISPATCH_QUEUE_SERIAL);
        dispatch_queue_attr_t vAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _videoQueue = dispatch_queue_create("com.landesk.client.video", vAttr);
        dispatch_queue_attr_t uAttr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INITIATED, 0);
        _udpQueue = dispatch_queue_create("com.landesk.client.udp", uAttr);
        _videoGateLock = [[NSLock alloc] init];
        _decodeEpoch = 1;
        _udpFd = -1;
        memset(&_udpCryptoCtx, 0, sizeof(_udpCryptoCtx));
        _recvBuffer = [NSMutableData data];
        _hosts = [NSMutableArray array];
        _fileCallbacks = [NSMutableDictionary dictionary];
        _udpAssembler = [[LDUDPAssembler alloc] init];
        _dirtyTileAssembler = [[LDUDPAssembler alloc] init];
        _dirtyTileAssembler.independentFrames = YES;
        mach_timebase_info(&_timebaseInfo);

        NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
        NSString *cid = [ud stringForKey:kLDClientDeviceIdPref];
        if (cid.length == 0) {
            cid = NSUUID.UUID.UUIDString;
            [ud setObject:cid forKey:kLDClientDeviceIdPref];
        }
        _clientId = cid;
        _currentEndpointKey = @"";
        atomic_init(&_usingUDPAtomic, false);
        atomic_init(&_udpGeneration, 0);
        atomic_init(&_dirtyTilesAtomic, 0);
        atomic_init(&_lastUdpInboundMs, 0);
    }
    return self;
}

- (void)dealloc {
    if (_browser) {
        nw_browser_cancel(_browser);
        _browser = nil;
    }
    if (_pingTimer) {
        dispatch_source_cancel(_pingTimer);
        _pingTimer = nil;
    }
    if (_connectTimeoutTimer) {
        dispatch_source_cancel(_connectTimeoutTimer);
        _connectTimeoutTimer = nil;
    }
    if (_udpProbeTimer) {
        dispatch_source_cancel(_udpProbeTimer);
        _udpProbeTimer = nil;
    }
    if (_udpStaleTimer) {
        dispatch_source_cancel(_udpStaleTimer);
        _udpStaleTimer = nil;
    }
    if (_udpReadSource) {
        dispatch_source_cancel(_udpReadSource);
        _udpReadSource = nil;
        _udpFd = -1;
    } else if (_udpFd >= 0) {
        close(_udpFd);
        _udpFd = -1;
    }
    if (_udpCryptoCtx.initialized) {
        ld_udp_crypto_destroy(&_udpCryptoCtx);
    }
    if (_connection) {
        nw_connection_cancel(_connection);
        _connection = nil;
    }
}

#pragma mark - Bonjour Discovery

- (void)startBrowsing {
    if (self.browser) return;
    nw_browse_descriptor_t desc = nw_browse_descriptor_create_bonjour_service(LD_BONJOUR_TYPE, "local.");
    nw_browse_descriptor_set_include_txt_record(desc, NO);
    nw_parameters_t params = nw_parameters_create();
    nw_browser_t b = nw_browser_create(desc, params);
    nw_browser_set_queue(b, self.netQueue);

    __weak typeof(self) weakSelf = self;
    nw_browser_set_browse_results_changed_handler(b, ^(nw_browse_result_t oldResult, nw_browse_result_t newResult, bool batchComplete) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        if (oldResult && newResult) {
            nw_browse_result_change_t ch = nw_browse_result_get_changes(oldResult, newResult);
            if ((ch & nw_browse_result_change_result_removed) != 0) {
                nw_endpoint_t ep = nw_browse_result_copy_endpoint(oldResult);
                [self removeEndpoint:ep];
            }
            if ((ch & nw_browse_result_change_result_added) != 0) {
                nw_endpoint_t ep = nw_browse_result_copy_endpoint(newResult);
                [self addEndpoint:ep];
            }
        } else if (newResult && !oldResult) {
            nw_endpoint_t ep = nw_browse_result_copy_endpoint(newResult);
            [self addEndpoint:ep];
        } else if (oldResult && !newResult) {
            nw_endpoint_t ep = nw_browse_result_copy_endpoint(oldResult);
            [self removeEndpoint:ep];
        }

        if (batchComplete && self.onHostsChanged) {
            NSArray *snapshot = [self.hosts copy];
            dispatch_async(dispatch_get_main_queue(), ^{
                self.onHostsChanged(snapshot);
            });
        }
    });

    nw_browser_start(b);
    self.browser = b;
}

- (void)addEndpoint:(nw_endpoint_t)ep {
    if (!ep) return;
    const char *rawName = nw_endpoint_get_bonjour_service_name(ep);
    NSString *name = rawName ? [NSString stringWithUTF8String:rawName] : @"Mac Host";
    for (LDDiscoveredHost *existing in self.hosts) {
        if ([existing.name isEqualToString:name]) {
            existing.endpoint = ep;
            return;
        }
    }
    LDDiscoveredHost *h = [[LDDiscoveredHost alloc] init];
    h.name = name;
    h.endpoint = ep;
    [self.hosts addObject:h];
}

- (void)removeEndpoint:(nw_endpoint_t)ep {
    if (!ep) return;
    const char *rawName = nw_endpoint_get_bonjour_service_name(ep);
    NSString *name = rawName ? [NSString stringWithUTF8String:rawName] : nil;
    if (!name) return;
    NSIndexSet *idx = [self.hosts indexesOfObjectsPassingTest:^BOOL(LDDiscoveredHost *obj, NSUInteger i, BOOL *stop) {
        return [obj.name isEqualToString:name];
    }];
    [self.hosts removeObjectsAtIndexes:idx];
}

- (void)stopBrowsing {
    if (self.browser) {
        nw_browser_cancel(self.browser);
        self.browser = nil;
    }
}

#pragma mark - Connection Lifecycle

- (nw_parameters_t)createTLSParameters {
    return nw_parameters_create_secure_tcp(^(nw_protocol_options_t tlsOpts) {
        sec_protocol_options_t sec = nw_tls_copy_sec_protocol_options(tlsOpts);
        sec_protocol_options_set_min_tls_protocol_version(sec, tls_protocol_version_TLSv12);
        sec_protocol_options_set_max_tls_protocol_version(sec, tls_protocol_version_TLSv12);
        sec_protocol_options_append_tls_ciphersuite(sec, (tls_ciphersuite_t)LD_TLS_CIPHERSUITE);
        const char *psk = LD_TLS_PSK_SECRET;
        const char *pskId = LD_TLS_PSK_IDENTITY;
        dispatch_data_t keyData = dispatch_data_create(psk, strlen(psk), NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        dispatch_data_t idData = dispatch_data_create(pskId, strlen(pskId), NULL, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
        sec_protocol_options_add_pre_shared_key(sec, keyData, idData);
    }, ^(nw_protocol_options_t tcpOpts) {
        nw_tcp_options_set_no_delay(tcpOpts, true);
        nw_tcp_options_set_enable_keepalive(tcpOpts, true);
        nw_tcp_options_set_keepalive_idle_time(tcpOpts, 5);
        nw_tcp_options_set_keepalive_interval(tcpOpts, 2);
        nw_tcp_options_set_keepalive_count(tcpOpts, 3);
    });
}

- (NSString *)endpointKeyForEndpoint:(nw_endpoint_t)endpoint {
    const char *bonjour = nw_endpoint_get_bonjour_service_name(endpoint);
    if (bonjour && bonjour[0] != '\0') {
        return [NSString stringWithFormat:@"bonjour:%s", bonjour];
    }
    const char *host = nw_endpoint_get_hostname(endpoint);
    uint16_t port = nw_endpoint_get_port(endpoint);
    if (host && host[0] != '\0') {
        return [NSString stringWithFormat:@"host:%s:%u", host, port];
    }
    return @"default";
}

- (nullable NSString *)storedTrustTokenForKey:(NSString *)key {
    if (key.length == 0) return nil;
    NSDictionary *map = [NSUserDefaults.standardUserDefaults dictionaryForKey:kLDClientTrustTokensPref];
    id val = map[key];
    return [val isKindOfClass:NSString.class] ? (NSString *)val : nil;
}

- (void)storeTrustToken:(NSString *)token forKey:(NSString *)key {
    if (token.length == 0 || key.length == 0) return;
    NSUserDefaults *ud = NSUserDefaults.standardUserDefaults;
    NSMutableDictionary *map = [[ud dictionaryForKey:kLDClientTrustTokensPref] mutableCopy] ?: [NSMutableDictionary dictionary];
    map[key] = token;
    [ud setObject:map forKey:kLDClientTrustTokensPref];
}

- (void)connectToEndpoint:(nw_endpoint_t)endpoint
                      pin:(NSString *)pin
              bitrateMbps:(int)bitrateMbps
                      fps:(int)fps
             audioEnabled:(BOOL)audioEnabled {
    NSString *epKey = [self endpointKeyForEndpoint:endpoint];
    dispatch_async(self.netQueue, ^{
        [self disconnectLockedWithReason:nil notify:NO];
        self.lastConnectEndpoint = endpoint;
        self.currentEndpointKey = epKey;
        self.pendingPin = pin ?: @"";
        self.pendingBitrateMbps = bitrateMbps;
        self.pendingFps = fps;
        self.pendingAudioEnabled = audioEnabled;
        LDLogInfo(@"Connecting key=%@ bitrate=%d fps=%d maxW=%d px=%dx%d",
                  epKey, bitrateMbps, fps, self.requestedMaxCaptureWidth, self.clientPixelWidth, self.clientPixelHeight);

        nw_parameters_t params = [self createTLSParameters];
        nw_connection_t conn = nw_connection_create(endpoint, params);
        [self startConnection:conn];
    });
}

- (void)connectToHost:(NSString *)host
                 port:(uint16_t)port
                  pin:(NSString *)pin
          bitrateMbps:(int)bitrateMbps
                  fps:(int)fps
         audioEnabled:(BOOL)audioEnabled {
    NSString *portStr = [NSString stringWithFormat:@"%u", port];
    nw_endpoint_t ep = nw_endpoint_create_host(host.UTF8String, portStr.UTF8String);
    [self connectToEndpoint:ep pin:pin bitrateMbps:bitrateMbps fps:fps audioEnabled:audioEnabled];
}

- (void)startConnection:(nw_connection_t)conn {
    [self stopUDPTransportNotify:NO];
    self.expectedUdpSessionId = 0;
    self.expectedUdpPort = 0;
    self.lastTcpInboundAt = 0;
    self.lastPingSentAt = 0;
    atomic_store(&_lastUdpInboundMs, 0);
    self.fileToken = nil;
    self.connection = conn;
    [self.recvBuffer setLength:0];
    self.recvOffset = 0;
    [self resetVideoGate];
    nw_connection_set_queue(conn, self.netQueue);

    if (self.connectTimeoutTimer) {
        dispatch_source_cancel(self.connectTimeoutTimer);
    }
    dispatch_source_t timeout = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.netQueue);
    dispatch_source_set_timer(timeout, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC), DISPATCH_TIME_FOREVER, 200 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelfTimeout = self;
    dispatch_source_set_event_handler(timeout, ^{
        __strong typeof(weakSelfTimeout) self = weakSelfTimeout;
        if (!self || self.connection != conn || self.isAuthenticated) return;
        LDLogError(@"Connection timed out before Welcome");
        [self disconnectLockedWithReason:@"连接超时：请确认被控端 Mac 已运行 LanDeskHost 且处于同一局域网" notify:YES];
    });
    dispatch_resume(timeout);
    self.connectTimeoutTimer = timeout;

    __weak typeof(self) weakSelf = self;
    nw_connection_set_state_changed_handler(conn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.connection != conn) return;

        if (state == nw_connection_state_ready) {
            self.isConnected = YES;
            self.lastTcpInboundAt = CACurrentMediaTime();
            LDLogInfo(@"TLS connection ready; sending Hello");
            [self sendHello];
            [self startPingTimer];
            [self readLoopForConnection:conn];
        } else if (state == nw_connection_state_waiting) {
            int code = error ? nw_error_get_error_code(error) : 0;
            LDLogError(@"Connection waiting errno=%d auth=%d", code, self.isAuthenticated);
            if (!self.isAuthenticated && (code == ECONNREFUSED || code == EHOSTUNREACH || code == ENETUNREACH)) {
                [self disconnectLockedWithReason:[NSString stringWithFormat:@"连接暂不可达 (errno %d)", code] notify:YES];
            }
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            NSString *reason = nil;
            if (error) {
                int code = nw_error_get_error_code(error);
                reason = [NSString stringWithFormat:@"连接中断 (errno %d)", code];
                LDLogError(@"Connection state=%d errno=%d", (int)state, code);
            }
            [self disconnectLockedWithReason:reason notify:YES];
        }
    });

    nw_connection_start(conn);
}

- (void)disconnect {
    dispatch_async(self.netQueue, ^{
        [self disconnectLockedWithReason:nil notify:NO];
    });
}

- (void)disconnectLockedWithReason:(NSString * _Nullable)reason notify:(BOOL)notify {
    if (self.pingTimer) {
        dispatch_source_cancel(self.pingTimer);
        self.pingTimer = nil;
    }
    if (self.connectTimeoutTimer) {
        dispatch_source_cancel(self.connectTimeoutTimer);
        self.connectTimeoutTimer = nil;
    }
    if (self.connection) {
        nw_connection_t c = self.connection;
        self.connection = nil;
        nw_connection_cancel(c);
    }
    [self stopUDPTransportNotify:NO];
    self.expectedUdpSessionId = 0;
    self.expectedUdpPort = 0;
    self.lastTcpInboundAt = 0;
    self.lastPingSentAt = 0;
    atomic_store(&_lastUdpInboundMs, 0);
    self.fileToken = nil;
    BOOL wasActive = self.isConnected || self.isAuthenticated;
    self.isConnected = NO;
    self.isAuthenticated = NO;
    [self resetVideoGate];
    [self.recvBuffer setLength:0];
    self.recvOffset = 0;

    for (NSString *key in self.fileCallbacks) {
        void (^cb)(BOOL, NSString *) = self.fileCallbacks[key];
        dispatch_async(dispatch_get_main_queue(), ^{
            cb(NO, @"连接已断开");
        });
    }
    [self.fileCallbacks removeAllObjects];

    if (notify && (wasActive || reason != nil) && self.onDisconnected) {
        LDLogInfo(@"Disconnected reason=%@ wasActive=%d", reason ?: @"none", wasActive);
        dispatch_async(dispatch_get_main_queue(), ^{
            self.onDisconnected(reason);
        });
    }
}

#pragma mark - Sending

- (void)sendHello {
    NSString *clientName = NSProcessInfo.processInfo.hostName ?: @"Mac";
    NSString *storedToken = [self storedTrustTokenForKey:self.currentEndpointKey];
    BOOL hevcOK = !self.disableHEVC && VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC);
    BOOL metalOK = !self.disableMetal && ([LDMetalRenderer preferredMetalDevice] != nil);
    double scaleFactor = (self.clientScaleFactor > 0.1) ? self.clientScaleFactor : 1.0;
    NSMutableDictionary *hello = [@{
        @"pin": self.pendingPin ?: @"",
        @"clientId": self.clientId ?: @"",
        @"clientName": clientName,
        @"trustThisDevice": @(self.trustThisDevice),
        @"bitrateMbps": @(self.pendingBitrateMbps),
        @"fps": @(self.pendingFps),
        @"audioEnabled": @(self.pendingAudioEnabled),
        @"udpCapable": @YES,
        @"udpInputCapable": @YES,
        @"cursorPlaneCapable": @YES,
        @"audioCodec": @"aac-eld",
        @"hevcCapable": @(hevcOK),
        @"metalCapable": @(metalOK),
        @"dirtyTileCapable": @(metalOK),
        @"clientScaleFactor": @(scaleFactor),
        @"fileDataLaneCapable": @YES
    } mutableCopy];
    if (storedToken.length > 0) {
        hello[@"trustToken"] = storedToken;
    }
    if (self.clientPixelWidth > 0 && self.clientPixelHeight > 0) {
        hello[@"clientPixelWidth"] = @(self.clientPixelWidth);
        hello[@"clientPixelHeight"] = @(self.clientPixelHeight);
    }
    if (self.clientPhysicalWidthMm >= 120.0 && self.clientPhysicalHeightMm >= 80.0) {
        hello[@"clientPhysicalWidthMm"] = @(self.clientPhysicalWidthMm);
        hello[@"clientPhysicalHeightMm"] = @(self.clientPhysicalHeightMm);
    }
    if (self.requestedMaxCaptureWidth > 0) {
        hello[@"maxCaptureWidth"] = @(self.requestedMaxCaptureWidth);
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:hello options:0 error:nil];
    [self sendPacketType:LDMsgHello flags:0 payload:json tsMs:0];
}

- (void)sendPacketOnConnection:(nw_connection_t)conn type:(uint8_t)type flags:(uint8_t)flags payload:(nullable NSData *)payload tsMs:(uint32_t)tsMs completion:(nullable void (^)(void))completionBlock {
    if (!conn) {
        if (completionBlock) completionBlock();
        return;
    }
    uint32_t len = (uint32_t)payload.length;
    NSMutableData *packet = [NSMutableData dataWithLength:LD_HEADER_SIZE + len];
    uint8_t *bytes = (uint8_t *)packet.mutableBytes;
    ld_write_header(bytes, type, flags, len, tsMs);
    if (len > 0) {
        memcpy(bytes + LD_HEADER_SIZE, payload.bytes, len);
    }

    dispatch_data_t ddata = dispatch_data_create(packet.bytes, packet.length, self.netQueue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(conn, ddata, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
        if (completionBlock) completionBlock();
    });
}

- (void)sendPacketType:(uint8_t)type flags:(uint8_t)flags payload:(nullable NSData *)payload tsMs:(uint32_t)tsMs {
    [self sendPacketOnConnection:self.connection type:type flags:flags payload:payload tsMs:tsMs completion:nil];
}

- (void)sendPacketType:(uint8_t)type flags:(uint8_t)flags payload:(nullable NSData *)payload tsMs:(uint32_t)tsMs completion:(nullable void (^)(void))completionBlock {
    [self sendPacketOnConnection:self.connection type:type flags:flags payload:payload tsMs:tsMs completion:completionBlock];
}

- (void)sendMouse:(const LDMousePayload *)mouse {
    if (!mouse) return;
    LDMousePayload copy = *mouse;
    // Only route pure pointer motion and scroll over UDP; button clicks and drags stay strictly ordered on TCP
    BOOL isUdpMouse = (copy.subtype == LDMouseMove || copy.subtype == LDMouseScroll);
    if (isUdpMouse && self.usingUDPTransport) {
        dispatch_async(self.udpQueue, ^{
            if (self.udpFd >= 0 && self->_udpCryptoCtx.initialized && self.udpSessionId != 0 && self.usingUDPTransport) {
                uint32_t nextSeq = self.udpMouseSeq + 1;
                if (nextSeq == 0) nextSeq = 1;
                uint8_t plain[5 + 2 * LD_MOUSE_PAYLOAD_SIZE];
                ld_put_u32(plain, nextSeq);
                uint8_t count = self.hasLastUdpMouse ? 2 : 1;
                plain[4] = count;
                if (count == 2) {
                    ld_write_mouse(plain + 5, &self->_lastUdpMouse);
                    ld_write_mouse(plain + 5 + LD_MOUSE_PAYLOAD_SIZE, &copy);
                } else {
                    ld_write_mouse(plain + 5, &copy);
                }

                LDUdpHeader hdr;
                memset(&hdr, 0, sizeof(hdr));
                hdr.type = LDUdpInputMouse;
                hdr.sessionId = self.udpSessionId;
                hdr.frameId = nextSeq;
                hdr.shardCount = 1;
                hdr.payloadLen = (uint16_t)(5 + count * LD_MOUSE_PAYLOAD_SIZE);
                hdr.origLen = hdr.payloadLen;

                uint8_t pkt[LD_UDP_MAX_PACKET];
                size_t pktLen = 0;
                if (ld_udp_seal_packet_ctx(&self->_udpCryptoCtx, &hdr, plain, pkt, sizeof(pkt), &pktLen)) {
                    ssize_t sent = send(self.udpFd, pkt, pktLen, 0);
                    if (sent == (ssize_t)pktLen) {
                        self.udpMouseSeq = nextSeq;
                        self->_lastUdpMouse = copy;
                        self.hasLastUdpMouse = YES;
                        return;
                    }
                }
            }
            uint8_t buf[LD_MOUSE_PAYLOAD_SIZE];
            ld_write_mouse(buf, &copy);
            NSData *d = [NSData dataWithBytes:buf length:sizeof(buf)];
            dispatch_async(self.netQueue, ^{
                if (self.isAuthenticated) {
                    [self sendPacketType:LDMsgMouseEvent flags:0 payload:d tsMs:0];
                }
            });
        });
        return;
    }

    // Clear UDP redundant mouse history before TCP click/drag/release so a stale move cannot replay out of order
    if (self.usingUDPTransport) {
        dispatch_async(self.udpQueue, ^{
            self.hasLastUdpMouse = NO;
        });
    }

    uint8_t buf[LD_MOUSE_PAYLOAD_SIZE];
    ld_write_mouse(buf, &copy);
    NSData *d = [NSData dataWithBytes:buf length:sizeof(buf)];
    dispatch_async(self.netQueue, ^{
        if (self.isAuthenticated) {
            [self sendPacketType:LDMsgMouseEvent flags:0 payload:d tsMs:0];
        }
    });
}

- (void)sendKey:(const LDKeyPayload *)key {
    if (!key) return;
    LDKeyPayload copy = *key;
    if (self.usingUDPTransport) {
        dispatch_async(self.udpQueue, ^{
            self.hasLastUdpMouse = NO;
        });
    }
    uint8_t buf[LD_KEY_PAYLOAD_SIZE];
    ld_write_key(buf, &copy);
    NSData *d = [NSData dataWithBytes:buf length:sizeof(buf)];
    dispatch_async(self.netQueue, ^{
        if (self.isAuthenticated) {
            [self sendPacketType:LDMsgKeyEvent flags:0 payload:d tsMs:0];
        }
    });
}

- (void)sendClipboardKind:(uint8_t)kind content:(NSData *)content {
    if (!content.length) return;
    NSMutableData *d = [NSMutableData dataWithCapacity:1 + content.length];
    [d appendBytes:&kind length:1];
    [d appendData:content];
    dispatch_async(self.netQueue, ^{
        if (self.isAuthenticated) {
            [self sendPacketType:LDMsgClipboard flags:0 payload:d tsMs:0];
        }
    });
}

- (void)sendControlJSON:(NSDictionary *)obj {
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:nil];
    if (!d) return;
    dispatch_async(self.netQueue, ^{
        if (self.isAuthenticated) {
            [self sendPacketType:LDMsgControl flags:0 payload:d tsMs:0];
        }
    });
}

#pragma mark - Ping Timer & Receive Loop

- (void)startPingTimer {
    if (self.pingTimer) {
        dispatch_source_cancel(self.pingTimer);
    }
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.netQueue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), 1 * NSEC_PER_SEC, 100 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    self.lastPingSentAt = 0;
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isAuthenticated) return;
        CFTimeInterval nowMedia = CACurrentMediaTime();
        if (self.lastPingSentAt > 0 && (nowMedia - self.lastPingSentAt) >= 4.0) {
            // Timer was coalesced/stalled by App Nap or system sleep: grant a fresh ping grace window
            if (self.lastTcpInboundAt > 0) {
                self.lastTcpInboundAt = MAX(self.lastTcpInboundAt, nowMedia - 8.0);
            }
        } else {
            double lastUdpSec = (double)atomic_load(&self->_lastUdpInboundMs) / 1000.0;
            CFTimeInterval latestInbound = MAX(self.lastTcpInboundAt, lastUdpSec);
            if ((latestInbound > 0 && (nowMedia - latestInbound) >= 12.0) ||
                (self.lastTcpInboundAt > 0 && (nowMedia - self.lastTcpInboundAt) >= 18.0)) {
                double silence = nowMedia - latestInbound;
                LDLogError(@"Session heartbeat timeout (%.1fs without TCP/UDP inbound)", silence);
                [self disconnectLockedWithReason:@"网络连接超时（无响应）" notify:YES];
                return;
            }
        }
        self.lastPingSentAt = nowMedia;
        uint64_t nowNs = (mach_absolute_time() * self.timebaseInfo.numer) / self.timebaseInfo.denom;
        uint8_t buf[8];
        ld_put_u64(buf, nowNs);
        [self sendPacketType:LDMsgPing flags:0 payload:[NSData dataWithBytes:buf length:8] tsMs:0];
    });
    dispatch_resume(t);
    self.pingTimer = t;
}

- (void)readLoopForConnection:(nw_connection_t)conn {
    __weak typeof(self) weakSelf = self;
    nw_connection_receive(conn, 1, 524288, ^(dispatch_data_t content, nw_content_context_t ctx, bool isComplete, nw_error_t error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || self.connection != conn) return;

        if (content) {
            self.lastTcpInboundAt = CACurrentMediaTime();
            dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                [self.recvBuffer appendBytes:buffer length:size];
                return true;
            });
            [self drainPackets];
        }
        if (isComplete || error) {
            int code = error ? nw_error_get_error_code(error) : 0;
            LDLogError(@"TCP receive ended isComplete=%d errno=%d", isComplete, code);
            [self disconnectLockedWithReason:(error ? [NSString stringWithFormat:@"对端已断开连接 (errno %d)", code] : nil) notify:YES];
            return;
        }
        [self readLoopForConnection:conn];
    });
}

- (void)drainPackets {
    const uint8_t *base = (const uint8_t *)self.recvBuffer.bytes;
    NSUInteger len = self.recvBuffer.length;
    while (len - self.recvOffset >= LD_HEADER_SIZE) {
        LDFrameHeader hdr;
        if (!ld_read_header(base + self.recvOffset, &hdr)) {
            [self disconnectLockedWithReason:@"协议头校验失败" notify:YES];
            return;
        }
        NSUInteger totalLen = LD_HEADER_SIZE + hdr.length;
        if (len - self.recvOffset < totalLen) {
            break;
        }
        NSData *payload = (hdr.length > 0)
            ? [self.recvBuffer subdataWithRange:NSMakeRange(self.recvOffset + LD_HEADER_SIZE, hdr.length)]
            : [NSData data];
        self.recvOffset += totalLen;
        [self handlePacket:&hdr payload:payload];
    }
    if (self.recvOffset == self.recvBuffer.length) {
        [self.recvBuffer setLength:0];
        self.recvOffset = 0;
    } else if (self.recvOffset >= 65536) {
        [self.recvBuffer replaceBytesInRange:NSMakeRange(0, self.recvOffset) withBytes:NULL length:0];
        self.recvOffset = 0;
    }
}

- (void)handleDirtyTilePayloadBytes:(const uint8_t *)bytes length:(size_t)len {
    if (!self.onDirtyTile || !bytes || len < LD_DIRTY_TILE_HEADER_SIZE) return;
    LDDirtyTileHeader th;
    if (!ld_read_dirty_tile_header(bytes, len, &th)) return;
    if (th.width == 0 || th.height == 0 || th.rawLen == 0) return;
    size_t expectedRaw = (size_t)th.width * (size_t)th.height * 4;
    if (th.rawLen != expectedRaw || th.rawLen > 16 * 1024 * 1024) return;
    const uint8_t *lz4Ptr = bytes + LD_DIRTY_TILE_HEADER_SIZE;
    size_t lz4Len = len - LD_DIRTY_TILE_HEADER_SIZE;
    if (lz4Len == 0) return;

    NSMutableData *bgra = [NSMutableData dataWithLength:th.rawLen];
    if (!bgra) return;
    size_t decoded = compression_decode_buffer((uint8_t *)bgra.mutableBytes, th.rawLen, lz4Ptr, lz4Len, NULL, COMPRESSION_LZ4);
    if (decoded != th.rawLen) return;

    atomic_fetch_add(&_dirtyTilesAtomic, 1);
    BOOL isRefinement = ((th.flags & 1) != 0);
    self.onDirtyTile(th.x, th.y, th.width, th.height, isRefinement, bgra);
}

- (void)handlePacket:(const LDFrameHeader *)hdr payload:(NSData *)payload {
    switch ((LDMsgType)hdr->type) {
        case LDMsgWelcome: {
            NSDictionary *obj = ld_json_dict(payload);
            if (!obj) break;
            BOOL pendingApproval = ld_json_bool(obj, @"pendingApproval", NO);
            if (pendingApproval) {
                if (self.connectTimeoutTimer) {
                    dispatch_source_set_timer(self.connectTimeoutTimer,
                                              dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_SEC),
                                              DISPATCH_TIME_FOREVER,
                                              200 * NSEC_PER_MSEC);
                }
                if (self.onWelcome) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        self.onWelcome(obj);
                    });
                }
                break;
            }
            if (self.connectTimeoutTimer) {
                dispatch_source_cancel(self.connectTimeoutTimer);
                self.connectTimeoutTimer = nil;
            }
            BOOL ok = ld_json_bool(obj, @"ok", NO);
            self.isAuthenticated = ok;
            LDLogInfo(@"Welcome ok=%d dims=%dx%d codec=%@ vd=%d err=%@",
                      ok, ld_json_int(obj, @"screenWidth", 0), ld_json_int(obj, @"screenHeight", 0),
                      ld_json_str(obj, @"videoCodec") ?: @"h264",
                      ld_json_bool(obj, @"virtualDisplayActive", NO), ld_json_str(obj, @"error") ?: @"");
            NSString *newToken = ld_json_str(obj, @"trustToken");
            if (ok && newToken.length > 0) {
                [self storeTrustToken:newToken forKey:self.currentEndpointKey];
            }
            if (ok) {
                self.lastTcpInboundAt = CACurrentMediaTime();
                NSString *ftok = ld_json_str(obj, @"fileToken");
                if (ftok.length > 0) {
                    self.fileToken = ftok;
                }
                int udpPort = ld_json_int(obj, @"udpPort", 0);
                uint32_t udpSid = ld_json_uint(obj, @"udpSessionId", 0);
                NSString *udpKeyB64 = ld_json_str(obj, @"udpKey");
                NSData *udpKeyData = udpKeyB64 ? [[NSData alloc] initWithBase64EncodedString:udpKeyB64 options:0] : nil;
                NSString *remoteHost = [self currentTCPRemoteHostString];
                if (remoteHost.length > 0 && udpPort > 0 && udpPort <= 65535 && udpSid != 0 && udpKeyData.length == LD_UDP_KEY_SIZE) {
                    if (self.usingUDPTransport && self.expectedUdpSessionId == udpSid && self.expectedUdpPort == (uint16_t)udpPort) {
                        LDLogInfo(@"Reusing active BSD UDP transport (sid=%u port=%d)", udpSid, udpPort);
                    } else {
                        self.expectedUdpSessionId = udpSid;
                        self.expectedUdpPort = (uint16_t)udpPort;
                        [self startUDPTransportToHost:remoteHost port:(uint16_t)udpPort sessionId:udpSid key:udpKeyData];
                    }
                } else {
                    LDLogInfo(@"UDP info unavailable (host=%@ port=%d sid=%u keyLen=%lu); using TCP",
                              remoteHost ?: @"nil", udpPort, udpSid, (unsigned long)udpKeyData.length);
                }
            }
            if (self.onWelcome) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.onWelcome(obj);
                });
            }
            break;
        }
        case LDMsgVideoConfig:
            if (self.onVideoConfig) {
                dispatch_async(self.videoQueue, ^{
                    self.onVideoConfig(payload);
                });
            }
            break;
        case LDMsgVideoFrame:
            if (self.onVideoFrame) {
                BOOL isKey = (hdr->flags & 1) != 0;
                uint32_t ts = hdr->timestampMs;
                if (isKey) {
                    dispatch_async(self.udpQueue, ^{
                        [self.udpAssembler noteExternalKeyframeDelivered];
                        [self syncUDPStaleTimerLocked];
                    });
                }
                [self enqueueVideoFramePayload:payload isKeyframe:isKey timestampMs:ts];
            }
            break;
        case LDMsgAudioPCM:
            if (self.onAudioPCM) {
                uint32_t ts = hdr->timestampMs;
                self.onAudioPCM(payload, ts);
            }
            break;
        case LDMsgAudioAAC:
            if (self.onAudioAAC && payload.length > 2) {
                const uint8_t *p = (const uint8_t *)payload.bytes;
                uint16_t seq = ld_get_u16(p);
                NSData *aac = [payload subdataWithRange:NSMakeRange(2, payload.length - 2)];
                self.onAudioAAC(aac, seq);
            }
            break;
        case LDMsgCursorShape:
            if (self.onCursorShape && payload.length >= LD_CURSOR_HEADER_SIZE) {
                const uint8_t *p = (const uint8_t *)payload.bytes;
                LDCursorHeader ch;
                if (ld_read_cursor_header(p, payload.length, &ch)) {
                    NSData *rgbaData = nil;
                    if (ch.width > 0 && ch.height > 0 && ch.width <= 256 && ch.height <= 256) {
                        size_t rawLen = (size_t)ch.width * (size_t)ch.height * 4;
                        size_t avail = payload.length - LD_CURSOR_HEADER_SIZE;
                        if (ch.lz4Len > 0 && (size_t)ch.lz4Len <= avail && (size_t)ch.lz4Len <= rawLen + 4096) {
                            NSMutableData *decoded = [NSMutableData dataWithLength:rawLen];
                            size_t outBytes = compression_decode_buffer((uint8_t *)decoded.mutableBytes,
                                                                        rawLen,
                                                                        p + LD_CURSOR_HEADER_SIZE,
                                                                        (size_t)ch.lz4Len,
                                                                        NULL,
                                                                        COMPRESSION_LZ4);
                            if (outBytes == rawLen) {
                                rgbaData = decoded;
                            }
                        }
                    }
                    BOOL vis = (ch.visible != 0);
                    float scale = MAX(1.0f, (float)ch.scaleX10 / 10.0f);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.onCursorShape) {
                            self.onCursorShape(ch.cursorId, ch.width, ch.height, ch.hotX, ch.hotY, vis, scale, rgbaData);
                        }
                    });
                }
            }
            break;
        case LDMsgDirtyTile:
            if (payload.length >= LD_DIRTY_TILE_HEADER_SIZE) {
                [self handleDirtyTilePayloadBytes:(const uint8_t *)payload.bytes length:payload.length];
            }
            break;
        case LDMsgClipboard:
            if (payload.length >= 2 && self.onClipboard) {
                const uint8_t *p = (const uint8_t *)payload.bytes;
                uint8_t kind = p[0];
                NSData *content = [payload subdataWithRange:NSMakeRange(1, payload.length - 1)];
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.onClipboard(kind, content);
                });
            }
            break;
        case LDMsgControl:
            if (payload.length > 0) {
                NSDictionary *obj = ld_json_dict(payload);
                if (obj) {
                    NSString *ev = ld_json_str(obj, @"event");
                    LDLogInfo(@"Control event=%@", ev ?: ld_json_str(obj, @"cmd") ?: @"unknown");
                    if ([ev isEqualToString:@"transportMode"]) {
                        BOOL nowUDP = [ld_json_str(obj, @"mode") isEqualToString:@"udp"];
                        if (nowUDP) {
                            dispatch_async(self.udpQueue, ^{
                                if (self.udpFd >= 0 && self.udpSessionId != 0) {
                                    [self updateUsingUDP:YES notify:YES];
                                }
                            });
                        } else {
                            [self updateUsingUDP:NO notify:YES];
                        }
                    }
                    if (self.onControlJSON) {
                        dispatch_async(dispatch_get_main_queue(), ^{
                            self.onControlJSON(obj);
                        });
                    }
                }
            }
            break;
        case LDMsgPong:
            if (payload.length >= 8 && self.onLatencyMs) {
                uint64_t sentNs = ld_get_u64((const uint8_t *)payload.bytes);
                uint64_t nowNs = (mach_absolute_time() * self.timebaseInfo.numer) / self.timebaseInfo.denom;
                double rttMs = (double)(nowNs - sentNs) / 1000000.0;
                dispatch_async(dispatch_get_main_queue(), ^{
                    self.onLatencyMs(rttMs);
                });
            }
            break;
        case LDMsgFileAck: {
            NSDictionary *obj = ld_json_dict(payload);
            if (!obj) break;
            NSString *tid = ld_json_str(obj, @"id") ?: @"";
            BOOL ok = ld_json_bool(obj, @"ok", NO);
            NSString *msg = ok ? (ld_json_str(obj, @"savedName") ?: @"已保存") : (ld_json_str(obj, @"error") ?: @"传输失败");
            void (^cb)(BOOL, NSString *) = self.fileCallbacks[tid];
            if (cb) {
                [self.fileCallbacks removeObjectForKey:tid];
                dispatch_async(dispatch_get_main_queue(), ^{
                    cb(ok, msg);
                });
            }
            break;
        }
        default:
            break;
    }
}

#pragma mark - File Transfer (Dedicated Data Connection + Main Fallback)

- (void)readSecondaryHandshakeOn:(nw_connection_t)fconn
                          buffer:(NSMutableData *)fRecv
                          finish:(void (^)(nw_connection_t _Nullable))finish {
    __weak typeof(self) weakSelf = self;
    nw_connection_receive(fconn, 1, 65536, ^(dispatch_data_t content, nw_content_context_t ctx, bool isComplete, nw_error_t error) {
        if (content) {
            dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                [fRecv appendBytes:buffer length:size];
                return true;
            });
            const uint8_t *base = (const uint8_t *)fRecv.bytes;
            NSUInteger off = 0;
            while (fRecv.length - off >= LD_HEADER_SIZE) {
                LDFrameHeader hdr;
                if (!ld_read_header(base + off, &hdr)) {
                    nw_connection_cancel(fconn);
                    finish(nil);
                    return;
                }
                NSUInteger totalLen = LD_HEADER_SIZE + hdr.length;
                if (fRecv.length - off < totalLen) break;
                NSData *payload = (hdr.length > 0)
                    ? [fRecv subdataWithRange:NSMakeRange(off + LD_HEADER_SIZE, hdr.length)]
                    : [NSData data];
                off += totalLen;
                if (hdr.type == LDMsgWelcome) {
                    NSDictionary *obj = ld_json_dict(payload);
                    if (ld_json_bool(obj, @"ok", NO)) {
                        finish(fconn);
                    } else {
                        nw_connection_cancel(fconn);
                        finish(nil);
                    }
                    return;
                }
            }
            if (off > 0) {
                [fRecv replaceBytesInRange:NSMakeRange(0, off) withBytes:NULL length:0];
            }
        }
        if (isComplete || error) {
            nw_connection_cancel(fconn);
            finish(nil);
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf readSecondaryHandshakeOn:fconn buffer:fRecv finish:finish];
        } else {
            nw_connection_cancel(fconn);
            finish(nil);
        }
    });
}

- (void)readSecondaryAckOn:(nw_connection_t)fconn
                    buffer:(NSMutableData *)ackBuf
                completion:(void (^)(BOOL ok, NSString *msg))onAck {
    __weak typeof(self) weakSelf = self;
    nw_connection_receive(fconn, 1, 65536, ^(dispatch_data_t content, nw_content_context_t cctx, bool isComplete, nw_error_t err) {
        if (content) {
            dispatch_data_apply(content, ^bool(dispatch_data_t r, size_t o, const void *b, size_t sz) {
                [ackBuf appendBytes:b length:sz];
                return true;
            });
            const uint8_t *base = (const uint8_t *)ackBuf.bytes;
            NSUInteger ackOff = 0;
            while (ackBuf.length - ackOff >= LD_HEADER_SIZE) {
                LDFrameHeader hdr;
                if (!ld_read_header(base + ackOff, &hdr)) {
                    onAck(NO, @"文件校验头错误");
                    return;
                }
                NSUInteger tot = LD_HEADER_SIZE + hdr.length;
                if (ackBuf.length - ackOff < tot) break;
                NSData *pl = (hdr.length > 0) ? [ackBuf subdataWithRange:NSMakeRange(ackOff + LD_HEADER_SIZE, hdr.length)] : [NSData data];
                ackOff += tot;
                if (hdr.type == LDMsgFileAck) {
                    NSDictionary *obj = ld_json_dict(pl);
                    BOOL ackOK = ld_json_bool(obj, @"ok", NO);
                    NSString *ackMsg = ackOK ? (ld_json_str(obj, @"savedName") ?: @"已保存") : (ld_json_str(obj, @"error") ?: @"传输失败");
                    onAck(ackOK, ackMsg);
                    return;
                }
            }
            if (ackOff > 0) {
                [ackBuf replaceBytesInRange:NSMakeRange(0, ackOff) withBytes:NULL length:0];
            }
        }
        if (isComplete || err) {
            onAck(NO, @"文件通道中断");
            return;
        }
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (strongSelf) {
            [strongSelf readSecondaryAckOn:fconn buffer:ackBuf completion:onAck];
        } else {
            onAck(NO, @"客户端已释放");
        }
    });
}

- (void)openSecondaryFileConnectionWithToken:(NSString *)token
                                  completion:(void (^)(nw_connection_t _Nullable fileConn))completionBlock {
    nw_endpoint_t ep = self.lastConnectEndpoint;
    if (!ep || token.length == 0) {
        completionBlock(nil);
        return;
    }

    dispatch_queue_t fileQueue = dispatch_queue_create("com.landesk.client.file", DISPATCH_QUEUE_SERIAL);
    nw_parameters_t params = [self createTLSParameters];
    nw_connection_t fconn = nw_connection_create(ep, params);
    nw_connection_set_queue(fconn, fileQueue);

    __block BOOL finished = NO;
    NSMutableData *fRecv = [NSMutableData data];

    void (^finish)(nw_connection_t _Nullable) = ^(nw_connection_t _Nullable outConn) {
        if (finished) return;
        finished = YES;
        completionBlock(outConn);
    };

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC), fileQueue, ^{
        if (!finished) {
            nw_connection_cancel(fconn);
            finish(nil);
        }
    });

    __weak typeof(self) weakSelf = self;
    nw_connection_set_state_changed_handler(fconn, ^(nw_connection_state_t state, nw_error_t error) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (state == nw_connection_state_ready) {
            NSDictionary *hello = @{
                @"role": @"file",
                @"fileToken": token
            };
            NSData *json = [NSJSONSerialization dataWithJSONObject:hello options:0 error:nil];
            uint32_t len = (uint32_t)json.length;
            NSMutableData *pkt = [NSMutableData dataWithLength:LD_HEADER_SIZE + len];
            uint8_t *bytes = (uint8_t *)pkt.mutableBytes;
            ld_write_header(bytes, LDMsgHello, 0, len, 0);
            if (len > 0) memcpy(bytes + LD_HEADER_SIZE, json.bytes, len);
            dispatch_data_t ddata = dispatch_data_create(pkt.bytes, pkt.length, fileQueue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
            nw_connection_send(fconn, ddata, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t err) {
                (void)err;
            });
            if (strongSelf) {
                [strongSelf readSecondaryHandshakeOn:fconn buffer:fRecv finish:finish];
            } else {
                nw_connection_cancel(fconn);
                finish(nil);
            }
        } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
            finish(nil);
        }
    });

    nw_connection_start(fconn);
}

- (void)sendFileAtURL:(NSURL *)url
             progress:(void (^)(NSString *fileName, double fraction))progressBlock
           completion:(void (^)(BOOL ok, NSString *message))completionBlock {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSFileManager *fm = [NSFileManager defaultManager];
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:url.path isDirectory:&isDir]) {
            if (completionBlock) dispatch_async(dispatch_get_main_queue(), ^{ completionBlock(NO, @"文件不存在"); });
            return;
        }

        NSURL *sendURL = url;
        NSString *displayName = url.lastPathComponent;
        NSURL *tempZipURL = nil;

        if (isDir) {
            displayName = [url.lastPathComponent stringByAppendingString:@".zip"];
            NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
                                 [NSString stringWithFormat:@"landesk-%@.zip", NSUUID.UUID.UUIDString]];
            tempZipURL = [NSURL fileURLWithPath:tmpPath];
            NSTask *zipTask = [[NSTask alloc] init];
            zipTask.executableURL = [NSURL fileURLWithPath:@"/usr/bin/zip"];
            zipTask.currentDirectoryURL = [url URLByDeletingLastPathComponent];
            zipTask.arguments = @[@"-rq", tmpPath, url.lastPathComponent];
            NSError *zipErr = nil;
            [zipTask launchAndReturnError:&zipErr];
            [zipTask waitUntilExit];
            if (zipErr || zipTask.terminationStatus != 0) {
                if (completionBlock) dispatch_async(dispatch_get_main_queue(), ^{ completionBlock(NO, @"压缩文件夹失败"); });
                return;
            }
            sendURL = tempZipURL;
        }

        NSError *attrErr = nil;
        NSDictionary *attrs = [fm attributesOfItemAtPath:sendURL.path error:&attrErr];
        uint64_t fileSize = [attrs[NSFileSize] unsignedLongLongValue];
        NSFileHandle *fh = [NSFileHandle fileHandleForReadingFromURL:sendURL error:&attrErr];
        if (!fh) {
            if (tempZipURL) [fm removeItemAtURL:tempZipURL error:nil];
            if (completionBlock) dispatch_async(dispatch_get_main_queue(), ^{ completionBlock(NO, @"无法读取文件"); });
            return;
        }

        // First pass: SHA-256
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        while (true) {
            @autoreleasepool {
                NSData *chunk = [fh readDataOfLength:65536];
                if (chunk.length == 0) break;
                CC_SHA256_Update(&ctx, chunk.bytes, (CC_LONG)chunk.length);
            }
        }
        unsigned char digest[CC_SHA256_DIGEST_LENGTH];
        CC_SHA256_Final(digest, &ctx);
        NSMutableString *shaHex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
        for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
            [shaHex appendFormat:@"%02x", digest[i]];
        }

        [fh seekToFileOffset:0];
        NSString *tid = NSUUID.UUID.UUIDString;
        NSData *tidData = [tid dataUsingEncoding:NSUTF8StringEncoding];

        // Try dedicated secondary TLS-TCP data lane if supported by Host
        __block nw_connection_t dedicatedConn = nil;
        __block BOOL laneTimedOut = NO;
        NSLock *laneLock = [[NSLock alloc] init];
        NSString *ftok = self.fileToken;
        if (ftok.length > 0 && self.lastConnectEndpoint != nil) {
            dispatch_semaphore_t laneSem = dispatch_semaphore_create(0);
            [self openSecondaryFileConnectionWithToken:ftok completion:^(nw_connection_t _Nullable fconn) {
                BOOL shouldCancel = NO;
                [laneLock lock];
                if (laneTimedOut) {
                    shouldCancel = (fconn != nil);
                } else {
                    dedicatedConn = fconn;
                }
                [laneLock unlock];
                if (shouldCancel) {
                    nw_connection_cancel(fconn);
                }
                dispatch_semaphore_signal(laneSem);
            }];
            if (dispatch_semaphore_wait(laneSem, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) != 0) {
                nw_connection_t late = nil;
                [laneLock lock];
                laneTimedOut = YES;
                if (dedicatedConn) {
                    late = dedicatedConn;
                    dedicatedConn = nil;
                }
                [laneLock unlock];
                if (late) {
                    nw_connection_cancel(late);
                }
            }
        }

        dispatch_semaphore_t ackSem = nil;
        __block BOOL ackResultOK = NO;
        __block NSString *ackResultMsg = @"传输完成";

        if (dedicatedConn) {
            ackSem = dispatch_semaphore_create(0);
            NSMutableData *ackBuf = [NSMutableData data];
            [self readSecondaryAckOn:dedicatedConn buffer:ackBuf completion:^(BOOL ok, NSString *msg) {
                ackResultOK = ok;
                ackResultMsg = msg;
                dispatch_semaphore_signal(ackSem);
            }];
        }

        NSDictionary *beginObj = @{
            @"id": tid,
            @"name": displayName,
            @"size": @(fileSize),
            @"sha256": shaHex
        };
        NSData *beginJson = [NSJSONSerialization dataWithJSONObject:beginObj options:0 error:nil];
        if (dedicatedConn) {
            [self sendPacketOnConnection:dedicatedConn type:LDMsgFileBegin flags:0 payload:beginJson tsMs:0 completion:nil];
        } else {
            dispatch_sync(self.netQueue, ^{
                if (completionBlock) {
                    self.fileCallbacks[tid] = completionBlock;
                }
                [self sendPacketType:LDMsgFileBegin flags:0 payload:beginJson tsMs:0];
            });
        }

        dispatch_semaphore_t inflight = dispatch_semaphore_create(16);
        uint64_t sent = 0;
        BOOL aborted = NO;
        while (true) {
            @autoreleasepool {
                if (!self.isAuthenticated) {
                    aborted = YES;
                    break;
                }
                NSData *chunk = [fh readDataOfLength:65536];
                if (chunk.length == 0) break;

                NSMutableData *payload = [NSMutableData dataWithCapacity:1 + tidData.length + chunk.length];
                uint8_t idLen = (uint8_t)tidData.length;
                [payload appendBytes:&idLen length:1];
                [payload appendData:tidData];
                [payload appendData:chunk];

                dispatch_semaphore_wait(inflight, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC));
                if (dedicatedConn) {
                    [self sendPacketOnConnection:dedicatedConn type:LDMsgFileChunk flags:0 payload:payload tsMs:0 completion:^{
                        dispatch_semaphore_signal(inflight);
                    }];
                } else {
                    dispatch_sync(self.netQueue, ^{
                        [self sendPacketType:LDMsgFileChunk flags:0 payload:payload tsMs:0 completion:^{
                            dispatch_semaphore_signal(inflight);
                        }];
                    });
                }

                sent += chunk.length;
                if (progressBlock && fileSize > 0) {
                    double frac = (double)sent / (double)fileSize;
                    dispatch_async(dispatch_get_main_queue(), ^{
                        progressBlock(displayName, frac);
                    });
                }
            }
        }
        [fh closeFile];
        if (tempZipURL) {
            [fm removeItemAtURL:tempZipURL error:nil];
        }
        if (aborted) {
            if (dedicatedConn) nw_connection_cancel(dedicatedConn);
            if (completionBlock) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionBlock(NO, @"传输已中断");
                });
            }
            return;
        }

        NSDictionary *endObj = @{ @"id": tid };
        NSData *endJson = [NSJSONSerialization dataWithJSONObject:endObj options:0 error:nil];
        if (dedicatedConn) {
            [self sendPacketOnConnection:dedicatedConn type:LDMsgFileEnd flags:0 payload:endJson tsMs:0 completion:nil];
            long waitRes = dispatch_semaphore_wait(ackSem, dispatch_time(DISPATCH_TIME_NOW, 15 * NSEC_PER_SEC));
            nw_connection_cancel(dedicatedConn);
            BOOL finalOK = (waitRes == 0) && ackResultOK;
            NSString *finalMsg = (waitRes == 0) ? ackResultMsg : @"文件确认超时";
            if (completionBlock) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    completionBlock(finalOK, finalMsg);
                });
            }
        } else {
            dispatch_sync(self.netQueue, ^{
                [self sendPacketType:LDMsgFileEnd flags:0 payload:endJson tsMs:0];
            });
        }
    });
}

#pragma mark - BSD Encrypted UDP Transport

static void ld_set_socket_buf_best_effort(int fd, int optname, const int *sizes, int count) {
    for (int i = 0; i < count; i++) {
        int v = sizes[i];
        if (setsockopt(fd, SOL_SOCKET, optname, &v, sizeof(v)) == 0) {
            break;
        }
    }
}

- (nullable NSString *)currentTCPRemoteHostString {
    if (!self.connection) return nil;
    nw_path_t path = nw_connection_copy_current_path(self.connection);
    nw_endpoint_t remoteEp = path ? nw_path_copy_effective_remote_endpoint(path) : nil;
    if (!remoteEp) return nil;

    NSString *host = nil;
    if (nw_endpoint_get_type(remoteEp) == nw_endpoint_type_address) {
        char *addrCStr = nw_endpoint_copy_address_string(remoteEp);
        if (addrCStr) {
            if (addrCStr[0] != '\0') {
                host = [NSString stringWithUTF8String:addrCStr];
            }
            free(addrCStr);
        }
    }
    if (host.length == 0) {
        const char *hn = nw_endpoint_get_hostname(remoteEp);
        if (hn && hn[0] != '\0') {
            host = [NSString stringWithUTF8String:hn];
        }
    }
    return host;
}

- (void)enqueueVideoFramePayload:(NSData *)payload isKeyframe:(BOOL)isKey timestampMs:(uint32_t)ts {
    if (!self.onVideoFrame) return;
    CFTimeInterval now = CACurrentMediaTime();
    uint32_t myEpoch = 0;
    BOOL shouldSendReq = NO;

    [self.videoGateLock lock];
    if (isKey) {
        self.waitingForKeyframe = NO;
        self.decodeEpoch += 1;
        myEpoch = self.decodeEpoch;
        self.activeDecodeFrames = 1;
        self.lastUnifiedKeyframeReqAt = 0;
    } else {
        if (self.waitingForKeyframe) {
            if (now - self.lastUnifiedKeyframeReqAt >= 0.15) {
                self.lastUnifiedKeyframeReqAt = now;
                shouldSendReq = YES;
            }
            [self.videoGateLock unlock];
            if (shouldSendReq) {
                [self sendControlJSON:@{@"cmd": @"requestKeyframe"}];
            }
            return;
        }
        if (self.activeDecodeFrames >= 16) {
            LDLogInfo(@"Client video drop -> waitingForKeyframe activePending=%d", self.activeDecodeFrames);
            self.waitingForKeyframe = YES;
            self.decodeEpoch += 1;
            self.activeDecodeFrames = 0;
            if (now - self.lastUnifiedKeyframeReqAt >= 0.15) {
                self.lastUnifiedKeyframeReqAt = now;
                shouldSendReq = YES;
            }
            [self.videoGateLock unlock];
            if (shouldSendReq) {
                [self sendControlJSON:@{@"cmd": @"requestKeyframe"}];
            }
            return;
        }
        self.activeDecodeFrames += 1;
        myEpoch = self.decodeEpoch;
    }
    [self.videoGateLock unlock];

    __weak typeof(self) weakSelf = self;
    dispatch_async(self.videoQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;

        [self.videoGateLock lock];
        BOOL stale = (myEpoch != self.decodeEpoch);
        [self.videoGateLock unlock];
        if (stale) return;

        if (self.onVideoFrame) {
            self.onVideoFrame(payload, isKey, ts);
        }

        [self.videoGateLock lock];
        if (myEpoch == self.decodeEpoch && self.activeDecodeFrames > 0) {
            self.activeDecodeFrames -= 1;
        }
        [self.videoGateLock unlock];
    });
}

- (void)closeUDPSocketLocked {
    if (self.udpReadSource) {
        dispatch_source_t src = self.udpReadSource;
        self.udpReadSource = nil;
        self.udpFd = -1;
        dispatch_source_cancel(src);
    } else if (self.udpFd >= 0) {
        close(self.udpFd);
        self.udpFd = -1;
    }
    if (_udpCryptoCtx.initialized) {
        ld_udp_crypto_destroy(&_udpCryptoCtx);
    }
}

- (void)syncUDPStaleTimerLocked {
    BOOL needTimer = (self.udpFd >= 0 && self.usingUDPTransport &&
                      ([self.udpAssembler hasActiveRecoveryWork] || [self.dirtyTileAssembler hasActiveRecoveryWork]));
    if (needTimer) {
        if (!self.udpStaleTimer) {
            dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.udpQueue);
            dispatch_source_set_timer(t,
                                      dispatch_time(DISPATCH_TIME_NOW, 20 * NSEC_PER_MSEC),
                                      20 * NSEC_PER_MSEC,
                                      5 * NSEC_PER_MSEC);
            __weak typeof(self) weakSelf = self;
            dispatch_source_set_event_handler(t, ^{
                __strong typeof(weakSelf) self = weakSelf;
                if (!self) return;
                if (self.udpFd < 0 || !self.usingUDPTransport) {
                    [self syncUDPStaleTimerLocked];
                    return;
                }
                CFTimeInterval now = CACurrentMediaTime();
                if ([self.udpAssembler expireStaleSlotsAtNow:now]) {
                    [self requestKeyframeThrottled];
                }
                [self.dirtyTileAssembler expireStaleSlotsAtNow:now];
                [self syncUDPStaleTimerLocked];
            });
            dispatch_resume(t);
            self.udpStaleTimer = t;
        }
    } else if (self.udpStaleTimer) {
        dispatch_source_cancel(self.udpStaleTimer);
        self.udpStaleTimer = nil;
    }
}

- (void)stopUDPTransportNotify:(BOOL)notify {
    atomic_fetch_add(&_udpGeneration, 1);
    [self updateUsingUDP:NO notify:notify];
    dispatch_async(self.udpQueue, ^{
        if (self.udpProbeTimer) {
            dispatch_source_cancel(self.udpProbeTimer);
            self.udpProbeTimer = nil;
        }
        if (self.udpStaleTimer) {
            dispatch_source_cancel(self.udpStaleTimer);
            self.udpStaleTimer = nil;
        }
        [self closeUDPSocketLocked];
        self.udpSessionId = 0;
        self.udpKey = nil;
        self.udpProbeAttempts = 0;
        self.udpProbeExhausted = NO;
        self.hasLastUdpMouse = NO;
        self.hasLastUdpKey = NO;
        self.lastUdpInboundAt = 0;
        self.lastUdpProbeSentAt = 0;
        atomic_store(&self->_lastUdpInboundMs, 0);
        self.udpRecvErrorStreak = 0;
        self.hasUdpVideoConfigFrameId = NO;
        self.lastUdpVideoConfigFrameId = 0;
        self.hasUdpCursorFrameId = NO;
        self.lastUdpCursorFrameId = 0;
        self.hasUdpTileReplayMax = NO;
        self.udpTileReplayMax = 0;
        self.udpTileReplayMask = 0;
        [self.udpAssembler reset];
        [self.dirtyTileAssembler reset];
    });
}

- (void)startUDPTransportToHost:(NSString *)host
                           port:(uint16_t)port
                      sessionId:(uint32_t)sessionId
                            key:(NSData *)key {
    uint32_t gen = atomic_fetch_add(&_udpGeneration, 1) + 1;
    [self updateUsingUDP:NO notify:NO];
    NSString *portStr = [NSString stringWithFormat:@"%u", port];
    LDLogInfo(@"Starting BSD UDP video probe to %@:%@ (sid=%u)", host, portStr, sessionId);

    dispatch_async(self.udpQueue, ^{
        if (atomic_load(&self->_udpGeneration) != gen) return;
        if (self.udpProbeTimer) {
            dispatch_source_cancel(self.udpProbeTimer);
            self.udpProbeTimer = nil;
        }
        if (self.udpStaleTimer) {
            dispatch_source_cancel(self.udpStaleTimer);
            self.udpStaleTimer = nil;
        }
        [self closeUDPSocketLocked];

        if (key.length != LD_UDP_KEY_SIZE || sessionId == 0) return;

        struct addrinfo hints;
        memset(&hints, 0, sizeof(hints));
        hints.ai_family = AF_UNSPEC;
        hints.ai_socktype = SOCK_DGRAM;
        hints.ai_protocol = IPPROTO_UDP;
        struct addrinfo *res = NULL;
        int gai = getaddrinfo(host.UTF8String, portStr.UTF8String, &hints, &res);
        if (gai != 0 || !res) {
            LDLogError(@"UDP getaddrinfo(%@:%@) failed: %s", host, portStr, gai_strerror(gai));
            if (res) freeaddrinfo(res);
            return;
        }

        int sfd = -1;
        static const int kRcvSizes[4] = { 4 * 1024 * 1024, 2 * 1024 * 1024, 1 * 1024 * 1024, 512 * 1024 };
        static const int kSndSizes[3] = { 1 * 1024 * 1024, 512 * 1024, 256 * 1024 };
        for (struct addrinfo *rp = res; rp != NULL; rp = rp->ai_next) {
            sfd = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
            if (sfd < 0) continue;
            ld_set_socket_buf_best_effort(sfd, SO_RCVBUF, kRcvSizes, 4);
            ld_set_socket_buf_best_effort(sfd, SO_SNDBUF, kSndSizes, 3);
            int fl = fcntl(sfd, F_GETFL, 0);
            if (fl >= 0) fcntl(sfd, F_SETFL, fl | O_NONBLOCK);
            if (connect(sfd, rp->ai_addr, rp->ai_addrlen) == 0) {
                break;
            }
            close(sfd);
            sfd = -1;
        }
        freeaddrinfo(res);

        if (sfd < 0) {
            LDLogError(@"BSD UDP socket connect(%@:%@) failed errno=%d; staying on TCP", host, portStr, errno);
            return;
        }

        if (!ld_udp_crypto_init(&self->_udpCryptoCtx, (const uint8_t *)key.bytes)) {
            close(sfd);
            return;
        }

        self.udpFd = sfd;
        self.udpSessionId = sessionId;
        self.udpKey = key;
        self.udpProbeAttempts = 0;
        self.udpProbeExhausted = NO;
        self.udpProbeSeq = 0;
        self.udpMouseSeq = 0;
        self.udpKeySeq = 0;
        self.hasLastUdpMouse = NO;
        self.hasLastUdpKey = NO;
        self.lastUdpInboundAt = 0;
        self.lastUdpProbeSentAt = 0;
        atomic_store(&self->_lastUdpInboundMs, 0);
        self.udpRecvErrorStreak = 0;
        self.hasUdpVideoConfigFrameId = NO;
        self.lastUdpVideoConfigFrameId = 0;
        self.hasUdpCursorFrameId = NO;
        self.lastUdpCursorFrameId = 0;
        self.hasUdpTileReplayMax = NO;
        self.udpTileReplayMax = 0;
        self.udpTileReplayMask = 0;
        [self.udpAssembler reset];
        [self.dirtyTileAssembler reset];

        dispatch_source_t readSrc = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, (uintptr_t)sfd, 0, self.udpQueue);
        __weak typeof(self) weakSelf = self;
        dispatch_source_set_event_handler(readSrc, ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || atomic_load(&self->_udpGeneration) != gen || self.udpFd != sfd) return;
            [self drainBSDUDPForSocket:sfd generation:gen];
        });
        dispatch_source_set_cancel_handler(readSrc, ^{
            close(sfd);
        });
        self.udpReadSource = readSrc;
        dispatch_resume(readSrc);

        [self startUDPProbeTimerForGeneration:gen];
    });
}

- (void)startUDPProbeTimerForGeneration:(uint32_t)gen {
    if (self.udpProbeTimer) {
        dispatch_source_cancel(self.udpProbeTimer);
    }
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.udpQueue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 0), 200 * NSEC_PER_MSEC, 30 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || atomic_load(&self->_udpGeneration) != gen || self.udpFd < 0) return;

        CFTimeInterval now = CACurrentMediaTime();
        if (!self.usingUDPTransport) {
            if (self.udpProbeExhausted) {
                if (self.lastUdpProbeSentAt == 0 || (now - self.lastUdpProbeSentAt) < 20.0) {
                    return;
                }
                self.udpProbeExhausted = NO;
                self.udpProbeAttempts = 0;
            }
            if (self.udpProbeAttempts >= 5) {
                LDLogInfo(@"UDP probe timed out after 5 attempts; staying on TCP (re-probing periodically)");
                self.udpProbeExhausted = YES;
                self.lastUdpProbeSentAt = now;
                return;
            }
            if (self.lastUdpProbeSentAt > 0 && (now - self.lastUdpProbeSentAt) < 0.16) {
                return;
            }
            self.udpProbeAttempts += 1;
            self.lastUdpProbeSentAt = now;
        } else {
            if (self.lastUdpInboundAt > 0 &&
                (now - self.lastUdpInboundAt) > 12.0 &&
                self.lastUdpProbeSentAt > 0 &&
                (now - self.lastUdpProbeSentAt) < 8.0) {
                double udpSilence = now - self.lastUdpInboundAt;
                LDLogError(@"UDP keepalive timeout (%.1fs); falling back to TCP", udpSilence);
                [self stopUDPTransportNotify:YES];
                if (self.isAuthenticated) {
                    [self sendControlJSON:@{@"cmd": @"setVideoTransport", @"mode": @"tcp"}];
                }
                return;
            }
            if (self.lastUdpProbeSentAt > 0 && (now - self.lastUdpProbeSentAt) < 2.5) {
                return;
            }
            self.lastUdpProbeSentAt = now;
        }
        [self sendUDPProbeLocked];
    });
    dispatch_resume(t);
    self.udpProbeTimer = t;
}

- (void)sendUDPProbeLocked {
    if (self.udpFd < 0 || self.udpSessionId == 0 || !_udpCryptoCtx.initialized) return;
    self.udpProbeSeq += 1;
    LDUdpHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.type = LDUdpHello;
    hdr.sessionId = self.udpSessionId;
    hdr.frameId = self.udpProbeSeq;
    hdr.shardCount = 1;

    uint8_t outBuf[LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE];
    size_t outLen = 0;
    if (!ld_udp_seal_packet_ctx(&_udpCryptoCtx, &hdr, NULL, outBuf, sizeof(outBuf), &outLen)) {
        return;
    }
    send(self.udpFd, outBuf, outLen, 0);
}

- (void)drainBSDUDPForSocket:(int)sfd generation:(uint32_t)gen {
    uint8_t rawBuf[LD_UDP_MAX_PACKET + 32];
    uint8_t plain[LD_UDP_MAX_CHUNK];

    for (int iter = 0; iter < 256; iter++) {
        if (atomic_load(&_udpGeneration) != gen || self.udpFd != sfd) break;
        ssize_t n = recv(sfd, rawBuf, sizeof(rawBuf), 0);
        if (n < 0) {
            int err = errno;
            if (err == EAGAIN || err == EWOULDBLOCK) break;
            if (err == ECONNREFUSED || err == ENETUNREACH || err == EHOSTUNREACH || err == ENETDOWN || err == EHOSTDOWN) {
                // Ignore transient Wi-Fi roaming / ICMP unreachable
                break;
            }
            self.udpRecvErrorStreak += 1;
            if (self.udpRecvErrorStreak == 1 || self.udpRecvErrorStreak % 16 == 0) {
                LDLogError(@"BSD UDP recv errno=%d streak=%d", err, self.udpRecvErrorStreak);
            }
            if (err == EBADF || err == EINVAL || self.udpRecvErrorStreak >= 16) {
                LDLogError(@"BSD UDP recv persistent error (errno=%d); falling back to TCP", err);
                BOOL wasUDP = self.usingUDPTransport;
                [self stopUDPTransportNotify:wasUDP];
                if (wasUDP && self.isAuthenticated) {
                    [self sendControlJSON:@{@"cmd": @"setVideoTransport", @"mode": @"tcp"}];
                }
            }
            break;
        }
        if ((size_t)n < LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE || (size_t)n > LD_UDP_MAX_PACKET) {
            continue;
        }

        LDUdpHeader hdr;
        if (!ld_udp_open_packet_ctx(&_udpCryptoCtx, rawBuf, (size_t)n, &hdr, plain, sizeof(plain)) ||
            hdr.sessionId != self.udpSessionId) {
            continue;
        }
        CFTimeInterval nowUdp = CACurrentMediaTime();
        self.lastUdpInboundAt = nowUdp;
        atomic_store(&self->_lastUdpInboundMs, (int64_t)(nowUdp * 1000.0));
        self.udpRecvErrorStreak = 0;

        switch ((LDUdpPacketType)hdr.type) {
            case LDUdpAck:
                if (!self.usingUDPTransport) {
                    LDLogInfo(@"BSD UDP video transport active (sessionId=%u)", self.udpSessionId);
                    [self updateUsingUDP:YES notify:YES];
                }
                break;

            case LDUdpVideoConfig:
                if (hdr.payloadLen > 0 && self.onVideoConfig && hdr.frameId != 0) {
                    if (self.hasUdpVideoConfigFrameId &&
                        (int32_t)(hdr.frameId - self.lastUdpVideoConfigFrameId) <= 0) {
                        break;
                    }
                    self.hasUdpVideoConfigFrameId = YES;
                    self.lastUdpVideoConfigFrameId = hdr.frameId;
                    NSData *cfg = [NSData dataWithBytes:plain length:hdr.payloadLen];
                    dispatch_async(self.videoQueue, ^{
                        if (self.onVideoConfig) {
                            self.onVideoConfig(cfg);
                        }
                    });
                }
                break;

            case LDUdpVideoChunk:
            case LDUdpVideoFec: {
                BOOL isKey = NO;
                uint32_t tsMs = 0;
                BOOL needKey = NO;
                NSData *frame = [self.udpAssembler ingestHeader:&hdr
                                                         payload:(hdr.payloadLen > 0 ? plain : NULL)
                                                   outIsKeyframe:&isKey
                                                  outTimestampMs:&tsMs
                                                 outNeedKeyframe:&needKey];
                if (needKey) {
                    [self requestKeyframeThrottled];
                }
                if (frame) {
                    [self enqueueVideoFramePayload:frame isKeyframe:isKey timestampMs:tsMs];
                    BOOL nextKey = NO;
                    uint32_t nextTs = 0;
                    NSData *nextFrame = nil;
                    while ((nextFrame = [self.udpAssembler popNextReadyFrameOutIsKeyframe:&nextKey outTimestampMs:&nextTs]) != nil) {
                        [self enqueueVideoFramePayload:nextFrame isKeyframe:nextKey timestampMs:nextTs];
                    }
                }
                break;
            }

            case LDUdpAudioAAC:
                if (self.onAudioAAC && hdr.payloadLen > 2) {
                    uint16_t seq = ld_get_u16(plain);
                    NSData *aac = [NSData dataWithBytes:(plain + 2) length:(hdr.payloadLen - 2)];
                    self.onAudioAAC(aac, seq);
                }
                break;

            case LDUdpCursorId:
                if (self.onCursorShape && hdr.payloadLen >= 5 && hdr.frameId != 0) {
                    if (self.hasUdpCursorFrameId &&
                        (int32_t)(hdr.frameId - self.lastUdpCursorFrameId) <= 0) {
                        break;
                    }
                    self.hasUdpCursorFrameId = YES;
                    self.lastUdpCursorFrameId = hdr.frameId;
                    uint32_t cid = ld_get_u32(plain);
                    BOOL vis = (plain[4] != 0);
                    dispatch_async(dispatch_get_main_queue(), ^{
                        if (self.onCursorShape) {
                            self.onCursorShape(cid, 0, 0, 0, 0, vis, 1.0f, nil);
                        }
                    });
                }
                break;

            case LDUdpDirtyTileChunk: {
                if (hdr.shardCount == 1 && hdr.shardIdx == 0 && hdr.payloadLen >= LD_DIRTY_TILE_HEADER_SIZE) {
                    if (ld_replay_window_accept(hdr.frameId, &_hasUdpTileReplayMax, &_udpTileReplayMax, &_udpTileReplayMask)) {
                        [self handleDirtyTilePayloadBytes:plain length:hdr.payloadLen];
                    }
                } else {
                    @autoreleasepool {
                        BOOL isRef = NO;
                        uint32_t tsMs = 0;
                        BOOL needKey = NO;
                        NSData *tile = [self.dirtyTileAssembler ingestHeader:&hdr
                                                                     payload:(hdr.payloadLen > 0 ? plain : NULL)
                                                               outIsKeyframe:&isRef
                                                              outTimestampMs:&tsMs
                                                             outNeedKeyframe:&needKey];
                        if (tile.length >= LD_DIRTY_TILE_HEADER_SIZE &&
                            ld_replay_window_accept(hdr.frameId, &_hasUdpTileReplayMax, &_udpTileReplayMax, &_udpTileReplayMask)) {
                            [self handleDirtyTilePayloadBytes:(const uint8_t *)tile.bytes length:tile.length];
                        }
                    }
                }
                break;
            }

            default:
                break;
        }
    }
    [self syncUDPStaleTimerLocked];
}

@end
