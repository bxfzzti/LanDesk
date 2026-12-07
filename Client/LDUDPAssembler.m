#import "LDUDPAssembler.h"
#import <QuartzCore/QuartzCore.h>

@interface LDUDPFrameSlot : NSObject
@property (nonatomic, assign) uint32_t frameId;
@property (nonatomic, assign) uint32_t timestampMs;
@property (nonatomic, assign) uint16_t dataCount;
@property (nonatomic, assign) uint16_t receivedCount;
@property (nonatomic, assign) BOOL isKey;
@property (nonatomic, assign) CFTimeInterval createdAt;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSData *> *shards;
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, NSDictionary *> *fecGroups;
@end

@implementation LDUDPFrameSlot
- (instancetype)init {
    self = [super init];
    if (self) {
        _shards = [NSMutableDictionary dictionary];
        _fecGroups = [NSMutableDictionary dictionary];
        _createdAt = CACurrentMediaTime();
    }
    return self;
}
@end

@interface LDUDPAssembler ()
@property (nonatomic, strong) NSMutableDictionary<NSNumber *, LDUDPFrameSlot *> *slots;
@property (nonatomic, assign, readwrite) uint32_t lastDeliveredFrameId;
@property (nonatomic, assign, readwrite) uint32_t highestSeenFrameId;
@property (nonatomic, assign, readwrite) uint64_t fecRecoveredPackets;
@property (nonatomic, assign, readwrite) uint64_t droppedFrames;
@end

@implementation LDUDPAssembler

- (instancetype)init {
    self = [super init];
    if (self) {
        _slots = [NSMutableDictionary dictionary];
    }
    return self;
}

- (void)reset {
    [self.slots removeAllObjects];
    self.lastDeliveredFrameId = 0;
    self.highestSeenFrameId = 0;
    self.waitingForKeyframe = NO;
}

- (void)tryRecoverGroup:(uint16_t)groupIdx inSlot:(LDUDPFrameSlot *)slot {
    NSDictionary *fec = slot.fecGroups[@(groupIdx)];
    if (!fec) return;

    uint16_t gStart = groupIdx * LD_UDP_FEC_GROUP;
    uint16_t gLen = [fec[@"gLen"] unsignedShortValue];
    uint16_t origLenXor = [fec[@"origLen"] unsignedShortValue];
    NSData *fecData = fec[@"data"];
    if (gLen == 0 || gLen > LD_UDP_FEC_GROUP || !fecData.length) return;

    int missingCount = 0;
    uint16_t missingIdx = 0;
    uint16_t xorOtherLens = 0;
    for (uint16_t j = 0; j < gLen; j++) {
        uint16_t idx = gStart + j;
        NSData *shard = slot.shards[@(idx)];
        if (!shard) {
            missingCount += 1;
            missingIdx = idx;
            if (missingCount > 1) return;
        } else {
            xorOtherLens ^= (uint16_t)shard.length;
        }
    }
    if (missingCount != 1) return;

    uint16_t recoveredLen = (uint16_t)(origLenXor ^ xorOtherLens);
    if (recoveredLen > fecData.length || recoveredLen > LD_UDP_MAX_CHUNK) {
        return;
    }

    NSMutableData *recovered = [NSMutableData dataWithLength:recoveredLen];
    uint8_t *outBytes = (uint8_t *)recovered.mutableBytes;
    const uint8_t *fecBytes = (const uint8_t *)fecData.bytes;
    if (recoveredLen > 0) {
        memcpy(outBytes, fecBytes, recoveredLen);
        for (uint16_t j = 0; j < gLen; j++) {
            uint16_t idx = gStart + j;
            if (idx == missingIdx) continue;
            NSData *shard = slot.shards[@(idx)];
            const uint8_t *sBytes = (const uint8_t *)shard.bytes;
            size_t n = MIN((size_t)recoveredLen, shard.length);
            for (size_t b = 0; b < n; b++) {
                outBytes[b] ^= sBytes[b];
            }
        }
    }

    slot.shards[@(missingIdx)] = recovered;
    slot.receivedCount += 1;
    self.fecRecoveredPackets += 1;
}

- (nullable NSData *)ingestHeader:(const LDUdpHeader *)hdr
                          payload:(nullable const uint8_t *)payload
                    outIsKeyframe:(BOOL *)outIsKey
                   outTimestampMs:(uint32_t *)outTsMs
                  outNeedKeyframe:(BOOL *)outNeedKeyframe {
    if (outIsKey) *outIsKey = NO;
    if (outTsMs) *outTsMs = 0;
    if (outNeedKeyframe) *outNeedKeyframe = NO;
    if (!hdr || hdr->frameId == 0) return nil;
    if (hdr->frameId <= self.lastDeliveredFrameId) return nil;
    if (hdr->payloadLen > LD_UDP_MAX_CHUNK) return nil;
    if (hdr->payloadLen > 0 && !payload) return nil;

    if (hdr->frameId > self.highestSeenFrameId) {
        self.highestSeenFrameId = hdr->frameId;
    }

    CFTimeInterval now = CACurrentMediaTime();
    NSArray<NSNumber *> *keys = [self.slots.allKeys copy];
    for (NSNumber *k in keys) {
        LDUDPFrameSlot *existing = self.slots[k];
        BOOL tooOldBySeq = (existing.frameId + 3 < self.highestSeenFrameId);
        BOOL tooOldByTime = ((now - existing.createdAt) > 0.060);
        if (tooOldBySeq || tooOldByTime) {
            if (existing.frameId > self.lastDeliveredFrameId && !self.waitingForKeyframe) {
                self.waitingForKeyframe = YES;
                if (outNeedKeyframe) *outNeedKeyframe = YES;
            }
            self.droppedFrames += 1;
            [self.slots removeObjectForKey:k];
        }
    }

    NSNumber *fKey = @(hdr->frameId);
    LDUDPFrameSlot *slot = self.slots[fKey];
    if (!slot) {
        if (self.slots.count >= 4) {
            NSNumber *oldestKey = nil;
            uint32_t oldestId = UINT32_MAX;
            for (NSNumber *k in self.slots) {
                if (k.unsignedIntValue < oldestId) {
                    oldestId = k.unsignedIntValue;
                    oldestKey = k;
                }
            }
            if (oldestKey) {
                if (oldestId > self.lastDeliveredFrameId && !self.waitingForKeyframe) {
                    self.waitingForKeyframe = YES;
                    if (outNeedKeyframe) *outNeedKeyframe = YES;
                }
                self.droppedFrames += 1;
                [self.slots removeObjectForKey:oldestKey];
            }
        }
        slot = [[LDUDPFrameSlot alloc] init];
        slot.frameId = hdr->frameId;
        slot.timestampMs = hdr->timestampMs;
        slot.isKey = ((hdr->flags & 1) != 0);
        slot.createdAt = now;
        self.slots[fKey] = slot;
    }

    if (hdr->type == LDUdpVideoChunk) {
        if (hdr->shardCount == 0 || hdr->shardCount > LD_UDP_MAX_CHUNKS || hdr->shardIdx >= hdr->shardCount) {
            return nil;
        }
        if (slot.dataCount == 0) {
            slot.dataCount = hdr->shardCount;
        } else if (slot.dataCount != hdr->shardCount) {
            return nil;
        }
        if (!slot.shards[@(hdr->shardIdx)]) {
            NSData *d = (hdr->payloadLen > 0)
                ? [NSData dataWithBytes:payload length:hdr->payloadLen]
                : [NSData data];
            slot.shards[@(hdr->shardIdx)] = d;
            slot.receivedCount += 1;
            uint16_t groupIdx = hdr->shardIdx / LD_UDP_FEC_GROUP;
            [self tryRecoverGroup:groupIdx inSlot:slot];
        }
    } else if (hdr->type == LDUdpVideoFec) {
        uint16_t gStart = hdr->shardIdx;
        uint16_t gLen = hdr->shardCount;
        if (gLen == 0 || gLen > LD_UDP_FEC_GROUP || (gStart % LD_UDP_FEC_GROUP) != 0 || hdr->payloadLen == 0) {
            return nil;
        }
        if (slot.dataCount == 0 && gLen < LD_UDP_FEC_GROUP) {
            slot.dataCount = (uint16_t)(gStart + gLen);
        }
        uint16_t groupIdx = gStart / LD_UDP_FEC_GROUP;
        if (!slot.fecGroups[@(groupIdx)]) {
            NSData *fecData = [NSData dataWithBytes:payload length:hdr->payloadLen];
            slot.fecGroups[@(groupIdx)] = @{
                @"gLen": @(gLen),
                @"origLen": @(hdr->origLen),
                @"data": fecData
            };
            [self tryRecoverGroup:groupIdx inSlot:slot];
        }
    } else {
        return nil;
    }

    if (slot.dataCount > 0 && slot.receivedCount >= slot.dataCount) {
        [self.slots removeObjectForKey:fKey];
        NSArray<NSNumber *> *remKeys = [self.slots.allKeys copy];
        for (NSNumber *k in remKeys) {
            if (k.unsignedIntValue <= slot.frameId) {
                [self.slots removeObjectForKey:k];
            }
        }

        if (!slot.isKey && (self.waitingForKeyframe || (self.lastDeliveredFrameId != 0 && slot.frameId != self.lastDeliveredFrameId + 1))) {
            self.waitingForKeyframe = YES;
            self.droppedFrames += 1;
            if (outNeedKeyframe) *outNeedKeyframe = YES;
            return nil;
        }

        NSMutableData *assembled = [NSMutableData data];
        for (uint16_t i = 0; i < slot.dataCount; i++) {
            NSData *part = slot.shards[@(i)];
            if (!part) {
                self.waitingForKeyframe = YES;
                self.droppedFrames += 1;
                if (outNeedKeyframe) *outNeedKeyframe = YES;
                return nil;
            }
            if (part.length > 0) {
                [assembled appendData:part];
            }
        }

        self.lastDeliveredFrameId = slot.frameId;
        self.waitingForKeyframe = NO;
        if (outIsKey) *outIsKey = slot.isKey;
        if (outTsMs) *outTsMs = slot.timestampMs;
        return assembled;
    }

    return nil;
}

@end
