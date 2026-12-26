#import "LDUDPAssembler.h"
#import <QuartzCore/QuartzCore.h>
#import <os/lock.h>
#import <stdlib.h>
#import <string.h>

#define LD_ASM_SLOT_COUNT    6
#define LD_ASM_FEC_GROUPS    (LD_UDP_MAX_CHUNKS / LD_UDP_FEC_GROUP) /* 64 */
#define LD_ASM_SLAB_BYTES    ((size_t)LD_UDP_MAX_CHUNKS * (size_t)LD_UDP_MAX_CHUNK) /* ~696 KB */
#define LD_ASM_SLAB_POOL_CAP 10

static os_unfair_lock gSlabPoolLock = OS_UNFAIR_LOCK_INIT;
static uint8_t *gSlabPool[LD_ASM_SLAB_POOL_CAP] = {0};
static int gSlabPoolCount = 0;

static uint8_t *ld_slab_acquire(void) {
    uint8_t *ptr = NULL;
    os_unfair_lock_lock(&gSlabPoolLock);
    if (gSlabPoolCount > 0) {
        gSlabPoolCount -= 1;
        ptr = gSlabPool[gSlabPoolCount];
        gSlabPool[gSlabPoolCount] = NULL;
    }
    os_unfair_lock_unlock(&gSlabPoolLock);
    if (!ptr) {
        ptr = (uint8_t *)malloc(LD_ASM_SLAB_BYTES);
    }
    return ptr;
}

static void ld_slab_release(uint8_t *ptr) {
    if (!ptr) return;
    bool pooled = false;
    os_unfair_lock_lock(&gSlabPoolLock);
    if (gSlabPoolCount < LD_ASM_SLAB_POOL_CAP) {
        gSlabPool[gSlabPoolCount] = ptr;
        gSlabPoolCount += 1;
        pooled = true;
    }
    os_unfair_lock_unlock(&gSlabPoolLock);
    if (!pooled) {
        free(ptr);
    }
}

typedef struct {
    BOOL           inUse;
    BOOL           completed;
    uint32_t       frameId;
    uint32_t       timestampMs;
    uint16_t       dataCount;
    uint16_t       receivedCount;
    BOOL           isKey;
    CFTimeInterval createdAt;
    uint8_t       *slab;
    uint64_t       receivedMask[8];
    uint16_t       shardLens[LD_UDP_MAX_CHUNKS];
    uint8_t       *fecBuf; /* LD_ASM_FEC_GROUPS * LD_UDP_MAX_CHUNK allocated once per slot */
    uint64_t       fecMask;
    uint16_t       fecGroupLen[LD_ASM_FEC_GROUPS];
    uint16_t       fecOrigLenXor[LD_ASM_FEC_GROUPS];
    uint16_t       fecPayloadLen[LD_ASM_FEC_GROUPS];
} LDUDPSlot;

static inline BOOL slot_has_shard(const LDUDPSlot *s, uint16_t idx) {
    return (s->receivedMask[idx >> 6] & (1ULL << (idx & 63))) != 0;
}

static inline void slot_set_shard(LDUDPSlot *s, uint16_t idx) {
    s->receivedMask[idx >> 6] |= (1ULL << (idx & 63));
}

@interface LDUDPAssembler () {
    LDUDPSlot _slots[LD_ASM_SLOT_COUNT];
}
@property (nonatomic, assign, readwrite) uint32_t lastDeliveredFrameId;
@property (nonatomic, assign, readwrite) uint32_t highestSeenFrameId;
@property (nonatomic, assign) uint32_t minAcceptedFrameId;
@property (nonatomic, assign) BOOL hasMinAcceptedFrameId;
@property (nonatomic, assign, readwrite) uint64_t fecRecoveredPackets;
@property (nonatomic, assign, readwrite) uint64_t droppedFrames;
@property (nonatomic, assign) CFTimeInterval waitingSince;
@end

static inline BOOL ld_seq_gt(uint32_t a, uint32_t b) {
    return (int32_t)(a - b) > 0;
}

static inline BOOL ld_seq_le(uint32_t a, uint32_t b) {
    return (int32_t)(a - b) <= 0;
}

static inline uint32_t ld_seq_next(uint32_t a) {
    uint32_t n = a + 1u;
    return (n == 0u) ? 1u : n;
}

@implementation LDUDPAssembler

- (instancetype)init {
    self = [super init];
    if (self) {
        memset(_slots, 0, sizeof(_slots));
    }
    return self;
}

- (void)dealloc {
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (_slots[i].slab) {
            ld_slab_release(_slots[i].slab);
            _slots[i].slab = NULL;
        }
        if (_slots[i].fecBuf) {
            free(_slots[i].fecBuf);
            _slots[i].fecBuf = NULL;
        }
    }
}

- (void)clearSlot:(LDUDPSlot *)s releaseSlab:(BOOL)releaseSlab {
    if (releaseSlab && s->slab) {
        ld_slab_release(s->slab);
    }
    uint8_t *keptFec = s->fecBuf;
    memset(s, 0, sizeof(*s));
    s->fecBuf = keptFec;
}

- (void)reset {
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        [self clearSlot:&_slots[i] releaseSlab:YES];
    }
    self.lastDeliveredFrameId = 0;
    self.highestSeenFrameId = 0;
    self.minAcceptedFrameId = 0;
    self.hasMinAcceptedFrameId = NO;
    self.waitingForKeyframe = NO;
    self.waitingSince = 0;
}

- (void)noteExternalKeyframeDelivered {
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (_slots[i].inUse) {
            [self clearSlot:&_slots[i] releaseSlab:YES];
        }
    }
    self.waitingForKeyframe = NO;
    self.waitingSince = 0;
    self.lastDeliveredFrameId = 0;
    if (self.highestSeenFrameId != 0) {
        self.minAcceptedFrameId = self.highestSeenFrameId;
        self.hasMinAcceptedFrameId = YES;
    } else {
        self.minAcceptedFrameId = 0;
        self.hasMinAcceptedFrameId = NO;
    }
}

- (void)tryRecoverGroup:(uint16_t)groupIdx inSlot:(LDUDPSlot *)slot {
    if (groupIdx >= LD_ASM_FEC_GROUPS || !slot->fecBuf || !slot->slab) return;
    if ((slot->fecMask & (1ULL << groupIdx)) == 0) return;

    uint16_t gStart = groupIdx * LD_UDP_FEC_GROUP;
    uint16_t gLen = slot->fecGroupLen[groupIdx];
    uint16_t origLenXor = slot->fecOrigLenXor[groupIdx];
    if (gLen == 0 || gLen > LD_UDP_FEC_GROUP) return;

    int missingCount = 0;
    uint16_t missingIdx = 0;
    uint16_t xorOtherLens = 0;
    uint16_t maxPresentLen = 0;
    for (uint16_t j = 0; j < gLen; j++) {
        uint16_t idx = gStart + j;
        if (!slot_has_shard(slot, idx)) {
            missingCount += 1;
            missingIdx = idx;
            if (missingCount > 1) return;
        } else {
            uint16_t sl = slot->shardLens[idx];
            xorOtherLens ^= sl;
            if (sl > maxPresentLen) maxPresentLen = sl;
        }
    }
    if (missingCount != 1) return;

    uint16_t recoveredLen = (uint16_t)(origLenXor ^ xorOtherLens);
    if (recoveredLen > LD_UDP_MAX_CHUNK) {
        return;
    }

    uint8_t *dst = slot->slab + (size_t)missingIdx * LD_UDP_MAX_CHUNK;
    const uint8_t *fecBytes = slot->fecBuf + (size_t)groupIdx * LD_UDP_MAX_CHUNK;
    uint16_t fecLen = slot->fecPayloadLen[groupIdx];
    if (recoveredLen > 0) {
        size_t copyLen = (recoveredLen < fecLen) ? recoveredLen : fecLen;
        if (copyLen > 0) {
            memcpy(dst, fecBytes, copyLen);
        }
        if (recoveredLen > copyLen) {
            memset(dst + copyLen, 0, recoveredLen - copyLen);
        }
        for (uint16_t j = 0; j < gLen; j++) {
            uint16_t idx = gStart + j;
            if (idx == missingIdx) continue;
            uint16_t sl = slot->shardLens[idx];
            size_t n = (recoveredLen < sl) ? recoveredLen : sl;
            if (n > 0) {
                const uint8_t *src = slot->slab + (size_t)idx * LD_UDP_MAX_CHUNK;
                ld_xor_bytes(dst, src, n);
            }
        }
    }

    slot_set_shard(slot, missingIdx);
    slot->shardLens[missingIdx] = recoveredLen;
    slot->receivedCount += 1;
    self.fecRecoveredPackets += 1;
}

- (nullable NSData *)finalizeAndClearSlot:(LDUDPSlot *)slot
                              outIsKeyframe:(BOOL *)outIsKey
                             outTimestampMs:(uint32_t *)outTsMs {
    uint32_t deliveredId = slot->frameId;
    BOOL deliveredKey = slot->isKey;
    uint32_t deliveredTs = slot->timestampMs;
    uint16_t count = slot->dataCount;

    size_t totalBytes = 0;
    BOOL fastContiguous = YES;
    for (uint16_t i = 0; i < count; i++) {
        if (!slot_has_shard(slot, i)) {
            [self clearSlot:slot releaseSlab:YES];
            if (!self.independentFrames) {
                self.waitingForKeyframe = YES;
                self.waitingSince = CACurrentMediaTime();
            }
            self.droppedFrames += 1;
            return nil;
        }
        uint16_t sl = slot->shardLens[i];
        if (i + 1 < count && sl != LD_UDP_MAX_CHUNK) {
            fastContiguous = NO;
        }
        totalBytes += sl;
    }

    uint8_t *slab = slot->slab;
    if (!fastContiguous && totalBytes > 0) {
        size_t writePos = 0;
        for (uint16_t i = 0; i < count; i++) {
            uint16_t sl = slot->shardLens[i];
            size_t srcOff = (size_t)i * LD_UDP_MAX_CHUNK;
            if (sl > 0 && writePos != srcOff) {
                memmove(slab + writePos, slab + srcOff, sl);
            }
            writePos += sl;
        }
    }

    // Detach slab ownership to zero-copy NSData
    [self clearSlot:slot releaseSlab:NO];
    if (!self.independentFrames) {
        for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
            if (_slots[i].inUse && ld_seq_le(_slots[i].frameId, deliveredId)) {
                [self clearSlot:&_slots[i] releaseSlab:YES];
            }
        }
        self.lastDeliveredFrameId = deliveredId;
        self.hasMinAcceptedFrameId = NO;
        self.waitingForKeyframe = NO;
        self.waitingSince = 0;
    }
    if (outIsKey) *outIsKey = deliveredKey;
    if (outTsMs) *outTsMs = deliveredTs;

    if (totalBytes == 0) {
        ld_slab_release(slab);
        return [NSData data];
    }
    return [[NSData alloc] initWithBytesNoCopy:slab
                                        length:totalBytes
                                   deallocator:^(void *bytes, NSUInteger length) {
        (void)length;
        ld_slab_release((uint8_t *)bytes);
    }];
}

- (nullable NSData *)popNextReadyFrameOutIsKeyframe:(BOOL *)outIsKey
                                    outTimestampMs:(uint32_t *)outTsMs {
    if (self.waitingForKeyframe || self.lastDeliveredFrameId == 0) {
        return nil;
    }
    uint32_t targetId = ld_seq_next(self.lastDeliveredFrameId);
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (_slots[i].inUse && _slots[i].completed && _slots[i].frameId == targetId) {
            return [self finalizeAndClearSlot:&_slots[i] outIsKeyframe:outIsKey outTimestampMs:outTsMs];
        }
    }
    return nil;
}

static inline CFTimeInterval ld_slot_max_age(const LDUDPSlot *s) {
    if (s->completed) return 0.150;
    return s->isKey ? 0.120 : 0.040;
}

- (BOOL)hasActiveRecoveryWork {
    if (!self.independentFrames && self.waitingForKeyframe) {
        return YES;
    }
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (_slots[i].inUse) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)expireStaleSlotsAtNow:(CFTimeInterval)now {
    BOOL needKey = NO;
    BOOL hasFreshInFlightKey = NO;
    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (!_slots[i].inUse) continue;
        CFTimeInterval maxAge = ld_slot_max_age(&_slots[i]);
        if ((now - _slots[i].createdAt) > maxAge) {
            uint32_t expiredId = _slots[i].frameId;
            BOOL wasCompleted = _slots[i].completed;
            BOOL afterLast = (self.lastDeliveredFrameId == 0) || ld_seq_gt(expiredId, self.lastDeliveredFrameId);
            BOOL expiredPending = (!self.independentFrames && afterLast);
            [self clearSlot:&_slots[i] releaseSlab:YES];
            self.droppedFrames += 1;
            if (expiredPending) {
                self.waitingForKeyframe = YES;
                self.waitingSince = now;
                needKey = YES;
                for (int j = 0; j < LD_ASM_SLOT_COUNT; j++) {
                    if (_slots[j].inUse && _slots[j].completed && !_slots[j].isKey && ld_seq_gt(_slots[j].frameId, expiredId)) {
                        [self clearSlot:&_slots[j] releaseSlab:YES];
                    }
                }
            }
            (void)wasCompleted;
        } else if (_slots[i].isKey && !_slots[i].completed) {
            hasFreshInFlightKey = YES;
        }
    }
    if (!needKey && !hasFreshInFlightKey && !self.independentFrames && self.waitingForKeyframe &&
        self.waitingSince > 0 && (now - self.waitingSince) >= 0.18) {
        self.waitingSince = now;
        needKey = YES;
    }
    return needKey;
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
    if (!self.independentFrames) {
        if (self.lastDeliveredFrameId != 0 && ld_seq_le(hdr->frameId, self.lastDeliveredFrameId)) return nil;
        if (self.hasMinAcceptedFrameId && ld_seq_le(hdr->frameId, self.minAcceptedFrameId)) return nil;
    }
    if (hdr->payloadLen > LD_UDP_MAX_CHUNK) return nil;
    if (hdr->payloadLen > 0 && !payload) return nil;

    CFTimeInterval now = CACurrentMediaTime();
    BOOL incomingIsKey = ((hdr->flags & 1) != 0);
    if (!self.independentFrames && self.waitingForKeyframe && !incomingIsKey) {
        if (self.waitingSince > 0 && (now - self.waitingSince) >= 0.18) {
            self.waitingSince = now;
            if (outNeedKeyframe) *outNeedKeyframe = YES;
        }
        return nil;
    }

    if (self.highestSeenFrameId == 0 || ld_seq_gt(hdr->frameId, self.highestSeenFrameId)) {
        self.highestSeenFrameId = hdr->frameId;
    }

    LDUDPSlot *slot = NULL;
    int freeIdx = -1;
    int oldestIdx = 0;
    uint32_t oldestId = 0;
    BOOL hasOldest = NO;
    int oldestNonKeyIdx = -1;
    uint32_t oldestNonKeyId = 0;

    for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
        if (!_slots[i].inUse) {
            if (freeIdx < 0) freeIdx = i;
            continue;
        }
        uint32_t seqWindow = (_slots[i].isKey || _slots[i].completed) ? 8u : 2u;
        int32_t seqAhead = (int32_t)(self.highestSeenFrameId - _slots[i].frameId);
        BOOL tooOldBySeq = (seqAhead > (int32_t)seqWindow);
        CFTimeInterval maxAge = ld_slot_max_age(&_slots[i]);
        BOOL tooOldByTime = ((now - _slots[i].createdAt) > maxAge);
        if (tooOldBySeq || tooOldByTime) {
            uint32_t expiredId = _slots[i].frameId;
            BOOL wasCompleted = _slots[i].completed;
            BOOL afterLast = (self.lastDeliveredFrameId == 0) || ld_seq_gt(expiredId, self.lastDeliveredFrameId);
            BOOL expiredPending = (!self.independentFrames && afterLast);
            [self clearSlot:&_slots[i] releaseSlab:YES];
            self.droppedFrames += 1;
            if (expiredPending) {
                self.waitingForKeyframe = YES;
                self.waitingSince = now;
                if (outNeedKeyframe) *outNeedKeyframe = YES;
                for (int j = 0; j < LD_ASM_SLOT_COUNT; j++) {
                    if (_slots[j].inUse && _slots[j].completed && !_slots[j].isKey && ld_seq_gt(_slots[j].frameId, expiredId)) {
                        [self clearSlot:&_slots[j] releaseSlab:YES];
                    }
                }
            }
            (void)wasCompleted;
            if (freeIdx < 0) freeIdx = i;
            continue;
        }
        if (_slots[i].frameId == hdr->frameId) {
            slot = &_slots[i];
        }
        if (!hasOldest || ld_seq_gt(oldestId, _slots[i].frameId)) {
            oldestId = _slots[i].frameId;
            oldestIdx = i;
            hasOldest = YES;
        }
        if (!_slots[i].isKey && (oldestNonKeyIdx < 0 || ld_seq_gt(oldestNonKeyId, _slots[i].frameId))) {
            oldestNonKeyId = _slots[i].frameId;
            oldestNonKeyIdx = i;
        }
    }

    if (!slot) {
        int useIdx = freeIdx;
        if (useIdx < 0) {
            int victimIdx = (oldestNonKeyIdx >= 0) ? oldestNonKeyIdx : oldestIdx;
            BOOL victimAfterLast = (self.lastDeliveredFrameId == 0) || ld_seq_gt(_slots[victimIdx].frameId, self.lastDeliveredFrameId);
            if (!self.independentFrames && victimAfterLast) {
                self.waitingForKeyframe = YES;
                self.waitingSince = now;
                if (outNeedKeyframe) *outNeedKeyframe = YES;
            }
            self.droppedFrames += 1;
            [self clearSlot:&_slots[victimIdx] releaseSlab:YES];
            useIdx = victimIdx;
        }
        slot = &_slots[useIdx];
        uint8_t *slab = ld_slab_acquire();
        if (!slab) return nil;
        slot->inUse = YES;
        slot->completed = NO;
        slot->frameId = hdr->frameId;
        slot->timestampMs = hdr->timestampMs;
        slot->isKey = incomingIsKey;
        slot->createdAt = now;
        slot->slab = slab;
        if (incomingIsKey && self.waitingForKeyframe) {
            self.waitingSince = now;
        }
    }

    if (slot->completed) {
        return nil;
    }

    if (hdr->type == LDUdpVideoChunk || hdr->type == LDUdpDirtyTileChunk) {
        if (hdr->shardCount == 0 || hdr->shardCount > LD_UDP_MAX_CHUNKS || hdr->shardIdx >= hdr->shardCount) {
            return nil;
        }
        if (slot->dataCount == 0) {
            slot->dataCount = hdr->shardCount;
        } else if (slot->dataCount != hdr->shardCount) {
            return nil;
        }
        if (!slot_has_shard(slot, hdr->shardIdx)) {
            if (hdr->payloadLen > 0) {
                memcpy(slot->slab + (size_t)hdr->shardIdx * LD_UDP_MAX_CHUNK, payload, hdr->payloadLen);
            }
            slot->shardLens[hdr->shardIdx] = hdr->payloadLen;
            slot_set_shard(slot, hdr->shardIdx);
            slot->receivedCount += 1;
            if (!self.independentFrames && slot->fecMask != 0) {
                uint16_t groupIdx = hdr->shardIdx / LD_UDP_FEC_GROUP;
                [self tryRecoverGroup:groupIdx inSlot:slot];
            }
        }
    } else if (hdr->type == LDUdpVideoFec) {
        uint16_t gStart = hdr->shardIdx;
        uint16_t gLen = hdr->shardCount;
        if (gLen == 0 || gLen > LD_UDP_FEC_GROUP || (gStart % LD_UDP_FEC_GROUP) != 0 || hdr->payloadLen == 0) {
            return nil;
        }
        uint16_t groupIdx = gStart / LD_UDP_FEC_GROUP;
        if (groupIdx >= LD_ASM_FEC_GROUPS || (uint32_t)gStart + (uint32_t)gLen > LD_UDP_MAX_CHUNKS) {
            return nil;
        }
        if (slot->dataCount == 0 && gLen < LD_UDP_FEC_GROUP) {
            slot->dataCount = (uint16_t)(gStart + gLen);
        }
        if ((slot->fecMask & (1ULL << groupIdx)) == 0) {
            if (!slot->fecBuf) {
                slot->fecBuf = (uint8_t *)malloc((size_t)LD_ASM_FEC_GROUPS * LD_UDP_MAX_CHUNK);
                if (!slot->fecBuf) return nil;
            }
            memcpy(slot->fecBuf + (size_t)groupIdx * LD_UDP_MAX_CHUNK, payload, hdr->payloadLen);
            slot->fecMask |= (1ULL << groupIdx);
            slot->fecGroupLen[groupIdx] = gLen;
            slot->fecOrigLenXor[groupIdx] = hdr->origLen;
            slot->fecPayloadLen[groupIdx] = hdr->payloadLen;
            [self tryRecoverGroup:groupIdx inSlot:slot];
        }
    } else {
        return nil;
    }

    if (slot->dataCount > 0 && slot->receivedCount >= slot->dataCount) {
        uint32_t deliveredId = slot->frameId;
        BOOL deliveredKey = slot->isKey;

        if (!self.independentFrames && !deliveredKey &&
            (self.waitingForKeyframe || (self.lastDeliveredFrameId != 0 && deliveredId != ld_seq_next(self.lastDeliveredFrameId)))) {
            BOOL hasPendingEarlierFrame = NO;
            if (!self.waitingForKeyframe) {
                for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
                    if (_slots[i].inUse && !_slots[i].completed && ld_seq_gt(deliveredId, _slots[i].frameId)) {
                        hasPendingEarlierFrame = YES;
                        break;
                    }
                }
            }
            if (hasPendingEarlierFrame) {
                slot->completed = YES;
                return nil;
            }
            [self clearSlot:slot releaseSlab:YES];
            for (int i = 0; i < LD_ASM_SLOT_COUNT; i++) {
                if (_slots[i].inUse && ld_seq_le(_slots[i].frameId, deliveredId)) {
                    [self clearSlot:&_slots[i] releaseSlab:YES];
                }
            }
            self.waitingForKeyframe = YES;
            self.waitingSince = now;
            self.droppedFrames += 1;
            if (outNeedKeyframe) *outNeedKeyframe = YES;
            return nil;
        }

        return [self finalizeAndClearSlot:slot outIsKeyframe:outIsKey outTimestampMs:outTsMs];
    }

    return nil;
}

@end
