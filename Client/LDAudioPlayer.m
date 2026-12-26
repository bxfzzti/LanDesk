#import "LDAudioPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <AudioToolbox/AudioToolbox.h>
#import <QuartzCore/QuartzCore.h>
#import <stdatomic.h>

typedef struct {
    const uint8_t *ptr;
    UInt32 len;
    BOOL consumed;
    AudioStreamPacketDescription pktDesc;
} LDAACInputCtx;

static OSStatus LDAACDecoderInputProc(AudioConverterRef conv,
                                      UInt32 *ioNumPackets,
                                      AudioBufferList *ioData,
                                      AudioStreamPacketDescription **outDesc,
                                      void *inUserData) {
    LDAACInputCtx *ctx = (LDAACInputCtx *)inUserData;
    if (!ctx || ctx->consumed || ctx->len == 0) {
        *ioNumPackets = 0;
        return -1;
    }
    ioData->mNumberBuffers = 1;
    ioData->mBuffers[0].mNumberChannels = 2;
    ioData->mBuffers[0].mData = (void *)ctx->ptr;
    ioData->mBuffers[0].mDataByteSize = ctx->len;
    ctx->pktDesc.mStartOffset = 0;
    ctx->pktDesc.mVariableFramesInPacket = 0;
    ctx->pktDesc.mDataByteSize = ctx->len;
    if (outDesc) {
        *outDesc = &ctx->pktDesc;
    }
    ctx->consumed = YES;
    *ioNumPackets = 1;
    return noErr;
}

@interface LDAudioPlayer ()
@property (nonatomic, strong) dispatch_queue_t audioQueue;
@property (nonatomic, strong, nullable) AVAudioEngine *engine;
@property (nonatomic, strong, nullable) AVAudioPlayerNode *playerNode;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, assign) AudioConverterRef aacDecoder;
@property (nonatomic, strong, nullable) NSData *aacCookie;
@property (nonatomic, assign) uint16_t lastAacSeq;
@property (nonatomic, assign) BOOL hasLastAacSeq;
@property (nonatomic, assign) BOOL enabled;
@property (nonatomic, assign) BOOL needsRestart;
@property (nonatomic, assign) CFTimeInterval lastAudioAt;
@property (nonatomic, strong, nullable) dispatch_source_t idleTimer;
@property (nonatomic, assign) atomic_int queuedBuffers;
@property (nonatomic, assign) atomic_uint engineGen;
@property (nonatomic, assign) int consecutiveAacErrors;
@end

@implementation LDAudioPlayer

- (void)setMuted:(BOOL)muted {
    BOOL unmuting = (_muted && !muted);
    _muted = muted;
    if (unmuting) {
        __weak typeof(self) weakSelf = self;
        dispatch_async(self.audioQueue, ^{
            __strong typeof(weakSelf) self = weakSelf;
            if (!self) return;
            self.hasLastAacSeq = NO;
            self.consecutiveAacErrors = 0;
            if (self->_aacDecoder) {
                AudioConverterReset(self->_aacDecoder);
            }
        });
    }
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _audioQueue = dispatch_queue_create("com.landesk.client.audio", DISPATCH_QUEUE_SERIAL);
        _format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000.0 channels:2];
        atomic_init(&_queuedBuffers, 0);
        atomic_init(&_engineGen, 1);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleConfigChange:)
                                                     name:AVAudioEngineConfigurationChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    _enabled = NO;
    if (_idleTimer) {
        dispatch_source_cancel(_idleTimer);
        _idleTimer = nil;
    }
    atomic_fetch_add(&_engineGen, 1);
    @try {
        [_playerNode stop];
        [_engine stop];
    } @catch (NSException *ex) {
        // Ignore teardown exceptions
    }
    _playerNode = nil;
    _engine = nil;
    if (_aacDecoder) {
        AudioConverterDispose(_aacDecoder);
        _aacDecoder = NULL;
    }
}

- (void)handleConfigChange:(NSNotification *)note {
    id obj = note.object;
    if (!obj) return;
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.audioQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self && self.engine && obj == self.engine && self.enabled) {
            self.needsRestart = YES;
        }
    });
}

- (void)start {
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.audioQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.enabled = YES;
        self.hasLastAacSeq = NO;
        self.consecutiveAacErrors = 0;
        self.lastAudioAt = CACurrentMediaTime();
        [self ensureIdleTimerLocked];
    });
}

- (void)ensureIdleTimerLocked {
    if (self.idleTimer) return;
    dispatch_source_t t = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, self.audioQueue);
    dispatch_source_set_timer(t, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC), 2 * NSEC_PER_SEC, 500 * NSEC_PER_MSEC);
    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(t, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        if (self.engine && self.engine.isRunning && (CACurrentMediaTime() - self.lastAudioAt) >= 30.0) {
            [self stopEngineLocked];
        }
    });
    dispatch_resume(t);
    self.idleTimer = t;
}

- (void)startEngineLocked {
    if (self.engine && self.engine.isRunning && !self.needsRestart) return;
    [self stopEngineLocked];
    self.needsRestart = NO;

    AVAudioEngine *eng = [[AVAudioEngine alloc] init];
    AVAudioPlayerNode *node = [[AVAudioPlayerNode alloc] init];
    [eng attachNode:node];
    [eng connect:node to:eng.mainMixerNode format:self.format];

    NSError *err = nil;
    @try {
        if (![eng startAndReturnError:&err]) {
            NSLog(@"LDAudioPlayer start failed: %@", err);
            return;
        }
        [node play];
    } @catch (NSException *ex) {
        NSLog(@"LDAudioPlayer start exception: %@", ex.reason);
        return;
    }
    self.engine = eng;
    self.playerNode = node;
}

- (void)stop {
    dispatch_sync(self.audioQueue, ^{
        self.enabled = NO;
        self.hasLastAacSeq = NO;
        self.lastAacSeq = 0;
        self.consecutiveAacErrors = 0;
        if (self.idleTimer) {
            dispatch_source_cancel(self.idleTimer);
            self.idleTimer = nil;
        }
        [self stopEngineLocked];
        if (self->_aacDecoder) {
            AudioConverterReset(self->_aacDecoder);
        }
    });
}

- (void)stopEngineLocked {
    self.needsRestart = NO;
    atomic_fetch_add(&_engineGen, 1);
    @try {
        [self.playerNode stop];
        [self.engine stop];
    } @catch (NSException *ex) {
        // Ignore teardown exceptions if audio device was removed mid-playback
    }
    self.playerNode = nil;
    self.engine = nil;
    atomic_store(&_queuedBuffers, 0);
}

- (void)enqueueInt16StereoPCM:(NSData *)pcmData {
    if (self.muted || pcmData.length < 4) return;
    if (atomic_load(&_queuedBuffers) >= 8) {
        // Drop packet rather than letting audio drift behind video
        return;
    }

    __weak typeof(self) weakOuter = self;
    dispatch_async(self.audioQueue, ^{
        __strong typeof(weakOuter) self = weakOuter;
        if (!self || !self.enabled || self.muted) return;
        self.lastAudioAt = CACurrentMediaTime();
        if (self.needsRestart || !self.engine || !self.engine.isRunning || !self.playerNode) {
            [self startEngineLocked];
            if (!self.engine || !self.engine.isRunning || !self.playerNode) return;
        }
        if (atomic_load(&_queuedBuffers) >= 8) return;

        AVAudioFrameCount frames = (AVAudioFrameCount)(pcmData.length / 4);
        AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:self.format frameCapacity:frames];
        if (!buf) return;
        buf.frameLength = frames;

        const int16_t *src = (const int16_t *)pcmData.bytes;
        float *left = buf.floatChannelData[0];
        float *right = buf.floatChannelData[1];
        const float inv = 1.0f / 32768.0f;
        for (AVAudioFrameCount i = 0; i < frames; i++) {
            left[i] = (float)src[i * 2] * inv;
            right[i] = (float)src[i * 2 + 1] * inv;
        }

        uint32_t gen = atomic_load(&self->_engineGen);
        atomic_fetch_add(&self->_queuedBuffers, 1);
        __weak typeof(self) weakSelf = self;
        @try {
            [self.playerNode scheduleBuffer:buf completionHandler:^{
                __strong typeof(weakSelf) self = weakSelf;
                if (self && atomic_load(&self->_engineGen) == gen) {
                    atomic_fetch_sub(&self->_queuedBuffers, 1);
                }
            }];
        } @catch (NSException *ex) {
            if (atomic_load(&self->_engineGen) == gen) {
                atomic_fetch_sub(&self->_queuedBuffers, 1);
            }
            self.needsRestart = YES;
        }
    });
}

- (void)configureAACELDWithMagicCookie:(NSData *)cookie {
    NSData *cookieCopy = [cookie copy];
    __weak typeof(self) weakSelf = self;
    dispatch_async(self.audioQueue, ^{
        __strong typeof(weakSelf) self = weakSelf;
        if (!self) return;
        self.hasLastAacSeq = NO;
        self.consecutiveAacErrors = 0;
        if (self->_aacDecoder != NULL && cookieCopy && [self.aacCookie isEqualToData:cookieCopy]) {
            AudioConverterReset(self->_aacDecoder);
            return;
        }
        self.aacCookie = cookieCopy;
        [self rebuildAACDecoderLocked];
    });
}

- (BOOL)rebuildAACDecoderLocked {
    if (_aacDecoder) {
        AudioConverterDispose(_aacDecoder);
        _aacDecoder = NULL;
    }
    AudioStreamBasicDescription inFmt;
    memset(&inFmt, 0, sizeof(inFmt));
    inFmt.mSampleRate = 48000.0;
    inFmt.mFormatID = kAudioFormatMPEG4AAC_ELD;
    inFmt.mChannelsPerFrame = 2;
    inFmt.mFramesPerPacket = 512;

    AudioConverterRef dec = NULL;
    OSStatus st = AudioConverterNew(&inFmt, self.format.streamDescription, &dec);
    if (st != noErr || !dec) {
        NSLog(@"LDAudioPlayer AudioConverterNew(AAC-ELD decode) failed: %d", (int)st);
        return NO;
    }
    if (self.aacCookie.length > 0) {
        AudioConverterSetProperty(dec, kAudioConverterDecompressionMagicCookie, (UInt32)self.aacCookie.length, self.aacCookie.bytes);
    }
    _aacDecoder = dec;
    return YES;
}

- (nullable AVAudioPCMBuffer *)decodeAACELDLocked:(NSData *)aacData {
    if (!_aacDecoder && ![self rebuildAACDecoderLocked]) {
        return nil;
    }
    AVAudioPCMBuffer *buf = [[AVAudioPCMBuffer alloc] initWithPCMFormat:self.format frameCapacity:512];
    if (!buf) return nil;
    buf.frameLength = 512;

    LDAACInputCtx ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.ptr = (const uint8_t *)aacData.bytes;
    ctx.len = (UInt32)aacData.length;
    ctx.consumed = NO;

    UInt32 outFrames = 512;
    AudioBufferList *abl = buf.mutableAudioBufferList;
    OSStatus st = AudioConverterFillComplexBuffer(_aacDecoder, LDAACDecoderInputProc, &ctx, &outFrames, abl, NULL);
    if (st != noErr || outFrames == 0) {
        self.consecutiveAacErrors += 1;
        if (self.consecutiveAacErrors >= 3 && _aacDecoder) {
            AudioConverterReset(_aacDecoder);
            self.consecutiveAacErrors = 0;
        }
        return nil;
    }
    self.consecutiveAacErrors = 0;
    buf.frameLength = outFrames;
    return buf;
}

- (nullable AVAudioPCMBuffer *)decodeAACELDFrameForTest:(NSData *)aacData {
    __block AVAudioPCMBuffer *outBuf = nil;
    dispatch_sync(self.audioQueue, ^{
        outBuf = [self decodeAACELDLocked:aacData];
    });
    return outBuf;
}

- (void)enqueueAACELDFrame:(NSData *)aacData sequence:(uint16_t)seq {
    if (self.muted || aacData.length == 0) return;
    if (atomic_load(&_queuedBuffers) >= 8) {
        return;
    }
    __weak typeof(self) weakOuter = self;
    dispatch_async(self.audioQueue, ^{
        __strong typeof(weakOuter) self = weakOuter;
        if (!self || !self.enabled || self.muted) return;
        CFTimeInterval now = CACurrentMediaTime();
        BOOL idleGap = (self.lastAudioAt > 0 && (now - self.lastAudioAt) >= 1.0);
        if (self.hasLastAacSeq && !idleGap) {
            int16_t delta = (int16_t)(seq - self.lastAacSeq);
            // Drop recent duplicates / small out-of-order reorders, but resync on large jumps (e.g. host reset)
            if (delta <= 0 && delta > -4096) {
                return;
            }
        }
        self.lastAacSeq = seq;
        self.hasLastAacSeq = YES;
        self.lastAudioAt = now;

        AVAudioPCMBuffer *buf = [self decodeAACELDLocked:aacData];
        if (!buf) return;

        if (self.needsRestart || !self.engine || !self.engine.isRunning || !self.playerNode) {
            [self startEngineLocked];
            if (!self.engine || !self.engine.isRunning || !self.playerNode) return;
        }
        if (atomic_load(&_queuedBuffers) >= 8) return;

        uint32_t gen = atomic_load(&self->_engineGen);
        atomic_fetch_add(&self->_queuedBuffers, 1);
        __weak typeof(self) weakSelf = self;
        @try {
            [self.playerNode scheduleBuffer:buf completionHandler:^{
                __strong typeof(weakSelf) self = weakSelf;
                if (self && atomic_load(&self->_engineGen) == gen) {
                    atomic_fetch_sub(&self->_queuedBuffers, 1);
                }
            }];
        } @catch (NSException *ex) {
            if (atomic_load(&self->_engineGen) == gen) {
                atomic_fetch_sub(&self->_queuedBuffers, 1);
            }
            self.needsRestart = YES;
        }
    });
}

@end
