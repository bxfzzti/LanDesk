#import "LDAudioPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>

@interface LDAudioPlayer ()
@property (nonatomic, strong) dispatch_queue_t audioQueue;
@property (nonatomic, strong, nullable) AVAudioEngine *engine;
@property (nonatomic, strong, nullable) AVAudioPlayerNode *playerNode;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) BOOL needsRestart;
@property (nonatomic, assign) atomic_int queuedBuffers;
@end

@implementation LDAudioPlayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _audioQueue = dispatch_queue_create("com.landesk.client.audio", DISPATCH_QUEUE_SERIAL);
        _format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000.0 channels:2];
        atomic_init(&_queuedBuffers, 0);
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(handleConfigChange:)
                                                     name:AVAudioEngineConfigurationChangeNotification
                                                   object:nil];
    }
    return self;
}

- (void)dealloc {
    [[NSNotificationCenter defaultCenter] removeObserver:self];
    [self stop];
}

- (void)handleConfigChange:(NSNotification *)note {
    if (self.engine && note.object == self.engine) {
        dispatch_async(self.audioQueue, ^{
            if (self.running) {
                self.needsRestart = YES;
            }
        });
    }
}

- (void)start {
    dispatch_async(self.audioQueue, ^{
        [self startLocked];
    });
}

- (void)startLocked {
    if (self.running && self.engine.isRunning && !self.needsRestart) return;
    [self stopLockedKeepingRunningFlag:NO];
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
    self.running = YES;
}

- (void)stop {
    dispatch_sync(self.audioQueue, ^{
        [self stopLockedKeepingRunningFlag:NO];
    });
}

- (void)stopLockedKeepingRunningFlag:(BOOL)keepRunning {
    if (!keepRunning) {
        self.running = NO;
    }
    self.needsRestart = NO;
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
    if (atomic_load(&_queuedBuffers) >= 4) {
        // Drop packet rather than letting audio drift behind video
        return;
    }

    dispatch_async(self.audioQueue, ^{
        if (!self.running || self.muted) return;
        if (self.needsRestart || !self.engine || !self.engine.isRunning || !self.playerNode) {
            [self startLocked];
            if (!self.running || !self.engine.isRunning || !self.playerNode) return;
        }
        if (atomic_load(&_queuedBuffers) >= 4) return;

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

        atomic_fetch_add(&self->_queuedBuffers, 1);
        __weak typeof(self) weakSelf = self;
        @try {
            [self.playerNode scheduleBuffer:buf completionHandler:^{
                __strong typeof(weakSelf) self = weakSelf;
                if (self) {
                    atomic_fetch_sub(&self->_queuedBuffers, 1);
                }
            }];
        } @catch (NSException *ex) {
            atomic_fetch_sub(&self->_queuedBuffers, 1);
            self.needsRestart = YES;
        }
    });
}

@end
