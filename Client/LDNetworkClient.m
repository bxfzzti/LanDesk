#import "LDNetworkClient.h"
#import "LDLogger.h"
#import "LDUDPAssembler.h"
#import "../Shared/LanDeskUDP.h"
#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <mach/mach_time.h>
#import <stdatomic.h>

@implementation LDDiscoveredHost
@end

static NSString *const kLDClientDeviceIdPref    = @"ld.client.deviceId";
static NSString *const kLDClientTrustTokensPref = @"ld.client.trustTokens";

@interface LDNetworkClient ()
@property (nonatomic, strong) dispatch_queue_t netQueue;
@property (nonatomic, strong) dispatch_queue_t videoQueue;
@property (nonatomic, strong) dispatch_queue_t udpQueue;
@property (nonatomic, strong) NSLock *videoGateLock;
@property (nonatomic, strong, nullable) nw_browser_t browser;
@property (nonatomic, strong, nullable) nw_connection_t connection;
@property (nonatomic, strong, nullable) nw_connection_t udpConnection;
@property (nonatomic, strong) NSMutableData *recvBuffer;
@property (nonatomic, assign) NSUInteger recvOffset;
@property (nonatomic, strong) NSMutableArray<LDDiscoveredHost *> *hosts;
@property (nonatomic, strong, nullable) dispatch_source_t pingTimer;
@property (nonatomic, strong, nullable) dispatch_source_t connectTimeoutTimer;
@property (nonatomic, strong, nullable) dispatch_source_t udpProbeTimer;

@property (nonatomic, assign, readwrite) BOOL isConnected;
@property (nonatomic, assign, readwrite) BOOL isAuthenticated;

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
@property (nonatomic, assign) NSTimeInterval lastDropKeyframeReqAt;
@property (nonatomic, assign) NSTimeInterval lastUdpKeyframeReqAt;
@property (nonatomic, assign) uint32_t udpSessionId;
@property (nonatomic, assign) uint32_t expectedUdpSessionId;
@property (nonatomic, assign) uint16_t expectedUdpPort;
@property (nonatomic, strong, nullable) NSData *udpKey;
@property (nonatomic, strong) LDUDPAssembler *udpAssembler;
@property (nonatomic, assign) int udpProbeAttempts;
@property (nonatomic, assign) uint32_t udpProbeSeq;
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
    self.lastDropKeyframeReqAt = 0;
    [self.videoGateLock unlock];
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
        _recvBuffer = [NSMutableData data];
        _hosts = [NSMutableArray array];
        _fileCallbacks = [NSMutableDictionary dictionary];
        _udpAssembler = [[LDUDPAssembler alloc] init];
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
    if (_udpConnection) {
        nw_connection_cancel(_udpConnection);
        _udpConnection = nil;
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
        self.currentEndpointKey = epKey;
        self.pendingPin = pin ?: @"";
        self.pendingBitrateMbps = bitrateMbps;
        self.pendingFps = fps;
        self.pendingAudioEnabled = audioEnabled;
        LDLogInfo(@"Connecting key=%@ bitrate=%d fps=%d maxW=%d px=%dx%d",
                  epKey, bitrateMbps, fps, self.requestedMaxCaptureWidth, self.clientPixelWidth, self.clientPixelHeight);

        nw_parameters_t params = nw_parameters_create_secure_tcp(^(nw_protocol_options_t tlsOpts) {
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
        });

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
            LDLogInfo(@"TLS connection ready; sending Hello");
            [self sendHello];
            [self startPingTimer];
            [self readLoopForConnection:conn];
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
    NSMutableDictionary *hello = [@{
        @"pin": self.pendingPin ?: @"",
        @"clientId": self.clientId ?: @"",
        @"clientName": clientName,
        @"trustThisDevice": @(self.trustThisDevice),
        @"bitrateMbps": @(self.pendingBitrateMbps),
        @"fps": @(self.pendingFps),
        @"audioEnabled": @(self.pendingAudioEnabled),
        @"udpCapable": @YES
    } mutableCopy];
    if (storedToken.length > 0) {
        hello[@"trustToken"] = storedToken;
    }
    if (self.clientPixelWidth > 0 && self.clientPixelHeight > 0) {
        hello[@"clientPixelWidth"] = @(self.clientPixelWidth);
        hello[@"clientPixelHeight"] = @(self.clientPixelHeight);
    }
    if (self.requestedMaxCaptureWidth > 0) {
        hello[@"maxCaptureWidth"] = @(self.requestedMaxCaptureWidth);
    }
    NSData *json = [NSJSONSerialization dataWithJSONObject:hello options:0 error:nil];
    [self sendPacketType:LDMsgHello flags:0 payload:json tsMs:0];
}

- (void)sendPacketType:(uint8_t)type flags:(uint8_t)flags payload:(nullable NSData *)payload tsMs:(uint32_t)tsMs {
    [self sendPacketType:type flags:flags payload:payload tsMs:tsMs completion:nil];
}

- (void)sendPacketType:(uint8_t)type flags:(uint8_t)flags payload:(nullable NSData *)payload tsMs:(uint32_t)tsMs completion:(nullable void (^)(void))completionBlock {
    nw_connection_t conn = self.connection;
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

- (void)sendMouse:(const LDMousePayload *)mouse {
    uint8_t buf[LD_MOUSE_PAYLOAD_SIZE];
    ld_write_mouse(buf, mouse);
    NSData *d = [NSData dataWithBytes:buf length:sizeof(buf)];
    dispatch_async(self.netQueue, ^{
        if (self.isAuthenticated) {
            [self sendPacketType:LDMsgMouseEvent flags:0 payload:d tsMs:0];
        }
    });
}

- (void)sendKey:(const LDKeyPayload *)key {
    uint8_t buf[LD_KEY_PAYLOAD_SIZE];
    ld_write_key(buf, key);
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
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || !self.isAuthenticated) return;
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
            dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                [self.recvBuffer appendBytes:buffer length:size];
                return true;
            });
            [self drainPackets];
        }
        if (isComplete || error) {
            [self disconnectLockedWithReason:(error ? @"对端已断开连接" : nil) notify:YES];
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

- (void)handlePacket:(const LDFrameHeader *)hdr payload:(NSData *)payload {
    switch ((LDMsgType)hdr->type) {
        case LDMsgWelcome: {
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
            BOOL pendingApproval = [obj[@"pendingApproval"] boolValue];
            if (pendingApproval) {
                if (self.connectTimeoutTimer) {
                    dispatch_source_set_timer(self.connectTimeoutTimer,
                                              dispatch_time(DISPATCH_TIME_NOW, 35 * NSEC_PER_SEC),
                                              DISPATCH_TIME_FOREVER,
                                              200 * NSEC_PER_MSEC);
                }
                if (self.onWelcome) {
                    dispatch_async(dispatch_get_main_queue(), ^{
                        self.onWelcome(obj ?: @{});
                    });
                }
                break;
            }
            if (self.connectTimeoutTimer) {
                dispatch_source_cancel(self.connectTimeoutTimer);
                self.connectTimeoutTimer = nil;
            }
            BOOL ok = [obj[@"ok"] boolValue];
            self.isAuthenticated = ok;
            LDLogInfo(@"Welcome ok=%d dims=%@x%@ vd=%@ err=%@",
                      ok, obj[@"screenWidth"] ?: @0, obj[@"screenHeight"] ?: @0,
                      obj[@"virtualDisplayActive"] ?: @NO, obj[@"error"] ?: @"");
            NSString *newToken = obj[@"trustToken"];
            if (ok && [newToken isKindOfClass:NSString.class] && newToken.length > 0) {
                [self storeTrustToken:newToken forKey:self.currentEndpointKey];
            }
            if (ok) {
                int udpPort = [obj[@"udpPort"] intValue];
                uint32_t udpSid = [obj[@"udpSessionId"] unsignedIntValue];
                NSString *udpKeyB64 = [obj[@"udpKey"] isKindOfClass:NSString.class] ? obj[@"udpKey"] : nil;
                NSData *udpKeyData = udpKeyB64 ? [[NSData alloc] initWithBase64EncodedString:udpKeyB64 options:0] : nil;
                NSString *remoteHost = [self currentTCPRemoteHostString];
                if (remoteHost.length > 0 && udpPort > 0 && udpSid != 0 && udpKeyData.length == LD_UDP_KEY_SIZE) {
                    if (self.usingUDPTransport && self.expectedUdpSessionId == udpSid && self.expectedUdpPort == (uint16_t)udpPort) {
                        LDLogInfo(@"Reusing active UDP transport (sid=%u port=%d)", udpSid, udpPort);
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
                    self.onWelcome(obj ?: @{});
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
                [self enqueueVideoFramePayload:payload isKeyframe:isKey timestampMs:ts];
            }
            break;
        case LDMsgAudioPCM:
            if (self.onAudioPCM) {
                uint32_t ts = hdr->timestampMs;
                self.onAudioPCM(payload, ts);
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
                NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
                if ([obj isKindOfClass:NSDictionary.class]) {
                    NSString *ev = obj[@"event"];
                    LDLogInfo(@"Control event=%@", ev ?: obj[@"cmd"] ?: @"unknown");
                    if ([ev isEqualToString:@"transportMode"]) {
                        BOOL nowUDP = [obj[@"mode"] isEqualToString:@"udp"];
                        [self updateUsingUDP:nowUDP notify:YES];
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
            NSDictionary *obj = [NSJSONSerialization JSONObjectWithData:payload options:0 error:nil];
            NSString *tid = obj[@"id"] ?: @"";
            BOOL ok = [obj[@"ok"] boolValue];
            NSString *msg = ok ? (obj[@"savedName"] ?: @"已保存") : (obj[@"error"] ?: @"传输失败");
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

#pragma mark - File Transfer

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

        dispatch_sync(self.netQueue, ^{
            if (completionBlock) {
                self.fileCallbacks[tid] = completionBlock;
            }
            NSDictionary *beginObj = @{
                @"id": tid,
                @"name": displayName,
                @"size": @(fileSize),
                @"sha256": shaHex
            };
            NSData *beginJson = [NSJSONSerialization dataWithJSONObject:beginObj options:0 error:nil];
            [self sendPacketType:LDMsgFileBegin flags:0 payload:beginJson tsMs:0];
        });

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
                dispatch_sync(self.netQueue, ^{
                    [self sendPacketType:LDMsgFileChunk flags:0 payload:payload tsMs:0 completion:^{
                        dispatch_semaphore_signal(inflight);
                    }];
                });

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
        if (aborted) return;

        dispatch_sync(self.netQueue, ^{
            NSDictionary *endObj = @{ @"id": tid };
            NSData *endJson = [NSJSONSerialization dataWithJSONObject:endObj options:0 error:nil];
            [self sendPacketType:LDMsgFileEnd flags:0 payload:endJson tsMs:0];
        });
    });
}

#pragma mark - Encrypted UDP Video Lane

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
    NSTimeInterval now = NSDate.date.timeIntervalSince1970;
    uint32_t myEpoch = 0;
    BOOL shouldSendReq = NO;

    [self.videoGateLock lock];
    if (isKey) {
        self.waitingForKeyframe = NO;
        self.decodeEpoch += 1;
        myEpoch = self.decodeEpoch;
        self.activeDecodeFrames = 1;
        self.lastDropKeyframeReqAt = 0;
    } else {
        if (self.waitingForKeyframe) {
            if (now - self.lastDropKeyframeReqAt >= 0.6) {
                self.lastDropKeyframeReqAt = now;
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
            self.lastDropKeyframeReqAt = now;
            [self.videoGateLock unlock];
            [self sendControlJSON:@{@"cmd": @"requestKeyframe"}];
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

- (void)stopUDPTransportNotify:(BOOL)notify {
    atomic_fetch_add(&_udpGeneration, 1);
    [self updateUsingUDP:NO notify:notify];
    dispatch_async(self.udpQueue, ^{
        if (self.udpProbeTimer) {
            dispatch_source_cancel(self.udpProbeTimer);
            self.udpProbeTimer = nil;
        }
        if (self.udpConnection) {
            nw_connection_t uc = self.udpConnection;
            self.udpConnection = nil;
            nw_connection_cancel(uc);
        }
        self.udpSessionId = 0;
        self.udpKey = nil;
        self.udpProbeAttempts = 0;
        [self.udpAssembler reset];
    });
}

- (void)startUDPTransportToHost:(NSString *)host
                           port:(uint16_t)port
                      sessionId:(uint32_t)sessionId
                            key:(NSData *)key {
    uint32_t gen = atomic_fetch_add(&_udpGeneration, 1) + 1;
    [self updateUsingUDP:NO notify:NO];
    NSString *portStr = [NSString stringWithFormat:@"%u", port];
    LDLogInfo(@"Starting UDP video probe to %@:%@ (sid=%u)", host, portStr, sessionId);

    dispatch_async(self.udpQueue, ^{
        if (atomic_load(&self->_udpGeneration) != gen) return;
        if (self.udpProbeTimer) {
            dispatch_source_cancel(self.udpProbeTimer);
            self.udpProbeTimer = nil;
        }
        if (self.udpConnection) {
            nw_connection_cancel(self.udpConnection);
            self.udpConnection = nil;
        }

        self.udpSessionId = sessionId;
        self.udpKey = key;
        self.udpProbeAttempts = 0;
        self.udpProbeSeq = 0;
        [self.udpAssembler reset];

        nw_parameters_t params = nw_parameters_create_secure_udp(NW_PARAMETERS_DISABLE_PROTOCOL, NW_PARAMETERS_DEFAULT_CONFIGURATION);
        nw_endpoint_t ep = nw_endpoint_create_host(host.UTF8String, portStr.UTF8String);
        nw_connection_t uconn = nw_connection_create(ep, params);
        self.udpConnection = uconn;
        nw_connection_set_queue(uconn, self.udpQueue);

        __weak typeof(self) weakSelf = self;
        nw_connection_set_state_changed_handler(uconn, ^(nw_connection_state_t state, nw_error_t error) {
            __strong typeof(weakSelf) self = weakSelf;
            if (!self || atomic_load(&self->_udpGeneration) != gen || self.udpConnection != uconn) return;
            if (state == nw_connection_state_ready) {
                [self udpReadLoopForConnection:uconn generation:gen];
                [self startUDPProbeTimerForGeneration:gen];
            } else if (state == nw_connection_state_failed || state == nw_connection_state_cancelled) {
                if (error) {
                    LDLogError(@"UDP connection state=%d errno=%d; falling back to TCP", (int)state, nw_error_get_error_code(error));
                }
                BOOL wasUDP = self.usingUDPTransport;
                [self stopUDPTransportNotify:wasUDP];
                if (wasUDP && self.isAuthenticated) {
                    [self sendControlJSON:@{@"cmd": @"setVideoTransport", @"mode": @"tcp"}];
                }
            }
        });

        nw_connection_start(uconn);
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
        if (!self || atomic_load(&self->_udpGeneration) != gen || !self.udpConnection) return;

        if (!self.usingUDPTransport) {
            if (self.udpProbeAttempts >= 5) {
                LDLogInfo(@"UDP probe timed out after 5 attempts; staying on TCP");
                dispatch_source_cancel(t);
                self.udpProbeTimer = nil;
                return;
            }
            self.udpProbeAttempts += 1;
        } else {
            // Once active, send keepalive only once every 3s (15 * 200ms)
            self.udpProbeAttempts += 1;
            if (self.udpProbeAttempts % 15 != 0) {
                return;
            }
        }
        [self sendUDPProbeLocked];
    });
    dispatch_resume(t);
    self.udpProbeTimer = t;
}

- (void)sendUDPProbeLocked {
    if (!self.udpConnection || self.udpSessionId == 0 || self.udpKey.length != LD_UDP_KEY_SIZE) return;
    self.udpProbeSeq += 1;
    LDUdpHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.type = LDUdpHello;
    hdr.sessionId = self.udpSessionId;
    hdr.frameId = self.udpProbeSeq;
    hdr.shardCount = 1;

    uint8_t outBuf[LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE];
    size_t outLen = 0;
    if (!ld_udp_seal_packet((const uint8_t *)self.udpKey.bytes, &hdr, NULL, outBuf, sizeof(outBuf), &outLen)) {
        return;
    }
    dispatch_data_t ddata = dispatch_data_create(outBuf, outLen, self.udpQueue, DISPATCH_DATA_DESTRUCTOR_DEFAULT);
    nw_connection_send(self.udpConnection, ddata, NW_CONNECTION_DEFAULT_MESSAGE_CONTEXT, true, ^(nw_error_t error) {
        (void)error;
    });
}

- (void)udpReadLoopForConnection:(nw_connection_t)uconn generation:(uint32_t)gen {
    __weak typeof(self) weakSelf = self;
    nw_connection_receive_message(uconn, ^(dispatch_data_t content, nw_content_context_t ctx, bool isComplete, nw_error_t error) {
        __strong typeof(weakSelf) self = weakSelf;
        if (!self || atomic_load(&self->_udpGeneration) != gen || self.udpConnection != uconn) return;

        if (content && self.udpKey.length == LD_UDP_KEY_SIZE) {
            size_t totalLen = dispatch_data_get_size(content);
            if (totalLen >= LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE && totalLen <= LD_UDP_MAX_PACKET) {
                uint8_t rawBuf[LD_UDP_MAX_PACKET];
                uint8_t *rawPtr = rawBuf;
                __block size_t copied = 0;
                dispatch_data_apply(content, ^bool(dispatch_data_t region, size_t offset, const void *buffer, size_t size) {
                    size_t avail = MIN(size, (size_t)LD_UDP_MAX_PACKET - copied);
                    if (avail > 0) {
                        memcpy(rawPtr + copied, buffer, avail);
                        copied += avail;
                    }
                    return (copied < (size_t)LD_UDP_MAX_PACKET);
                });

                LDUdpHeader hdr;
                uint8_t plain[LD_UDP_MAX_CHUNK];
                if (ld_udp_open_packet((const uint8_t *)self.udpKey.bytes, rawBuf, copied, &hdr, plain, sizeof(plain)) &&
                    hdr.sessionId == self.udpSessionId) {
                    if (hdr.type == LDUdpAck) {
                        if (!self.usingUDPTransport) {
                            LDLogInfo(@"UDP video transport active (sessionId=%u)", self.udpSessionId);
                            [self updateUsingUDP:YES notify:YES];
                        }
                    } else if (hdr.type == LDUdpVideoConfig) {
                        if (hdr.payloadLen > 0 && self.onVideoConfig) {
                            NSData *cfg = [NSData dataWithBytes:plain length:hdr.payloadLen];
                            dispatch_async(self.videoQueue, ^{
                                if (self.onVideoConfig) {
                                    self.onVideoConfig(cfg);
                                }
                            });
                        }
                    } else if (hdr.type == LDUdpVideoChunk || hdr.type == LDUdpVideoFec) {
                        BOOL isKey = NO;
                        uint32_t tsMs = 0;
                        BOOL needKey = NO;
                        NSData *frame = [self.udpAssembler ingestHeader:&hdr
                                                                 payload:(hdr.payloadLen > 0 ? plain : NULL)
                                                           outIsKeyframe:&isKey
                                                          outTimestampMs:&tsMs
                                                         outNeedKeyframe:&needKey];
                        if (needKey) {
                            NSTimeInterval now = NSDate.date.timeIntervalSince1970;
                            if (now - self.lastUdpKeyframeReqAt > 0.30) {
                                self.lastUdpKeyframeReqAt = now;
                                [self sendControlJSON:@{@"cmd": @"requestKeyframe"}];
                            }
                        }
                        if (frame) {
                            [self enqueueVideoFramePayload:frame isKeyframe:isKey timestampMs:tsMs];
                        }
                    }
                }
            }
        }

        if (error) {
            BOOL wasUDP = self.usingUDPTransport;
            [self stopUDPTransportNotify:wasUDP];
            if (wasUDP && self.isAuthenticated) {
                [self sendControlJSON:@{@"cmd": @"setVideoTransport", @"mode": @"tcp"}];
            }
            return;
        }
        [self udpReadLoopForConnection:uconn generation:gen];
    });
}

@end
