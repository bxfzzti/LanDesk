#import "LDAudioPlayer.h"
#import <AVFoundation/AVFoundation.h>
#import <stdatomic.h>

@interface LDAudioPlayer ()
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *playerNode;
@property (nonatomic, strong) AVAudioFormat *format;
@property (nonatomic, assign) BOOL running;
@property (nonatomic, assign) atomic_int queuedBuffers;
@end

@implementation LDAudioPlayer

- (instancetype)init {
    self = [super init];
    if (self) {
        _format = [[AVAudioFormat alloc] initStandardFormatWithSampleRate:48000.0 channels:2];
        atomic_init(&_queuedBuffers, 0);
    }
    return self;
}

- (void)dealloc {
    [self stop];
}

- (void)start {
    if (self.running) return;
    AVAudioEngine *eng = [[AVAudioEngine alloc] init];
    AVAudioPlayerNode *node = [[AVAudioPlayerNode alloc] init];
    [eng attachNode:node];
    [eng connect:node to:eng.mainMixerNode format:self.format];

    NSError *err = nil;
    if (![eng startAndReturnError:&err]) {
        NSLog(@"LDAudioPlayer start failed: %@", err);
        return;
    }
    [node play];
    self.engine = eng;
    self.playerNode = node;
    self.running = YES;
}

- (void)stop {
    if (!self.running) return;
    self.running = NO;
    [self.playerNode stop];
    [self.engine stop];
    self.playerNode = nil;
    self.engine = nil;
    atomic_store(&_queuedBuffers, 0);
}

- (void)enqueueInt16StereoPCM:(NSData *)pcmData {
    if (!self.running || self.muted || pcmData.length < 4) return;
    if (atomic_load(&_queuedBuffers) >= 4) {
        // Drop packet rather than letting audio drift behind video
        return;
    }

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

    atomic_fetch_add(&_queuedBuffers, 1);
    __weak typeof(self) weakSelf = self;
    [self.playerNode scheduleBuffer:buf completionHandler:^{
        __strong typeof(weakSelf) self = weakSelf;
        if (self) {
            atomic_fetch_sub(&self->_queuedBuffers, 1);
        }
    }];
}

@end
