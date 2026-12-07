#ifndef LANDESK_UDP_H
#define LANDESK_UDP_H

#include <CommonCrypto/CommonCryptor.h>
#include <CommonCrypto/CommonHMAC.h>
#include "LanDeskProtocol.h"

#ifdef __cplusplus
extern "C" {
#endif

enum {
    LD_UDP_MAGIC       = 0x4C55, /* 'LU' */
    LD_UDP_KEY_SIZE    = 32,     /* 16B AES-128-CTR + 16B HMAC-SHA256 */
    LD_UDP_HEADER_SIZE = 24,
    LD_UDP_TAG_SIZE    = 16,
    LD_UDP_MAX_CHUNK   = 1180,
    LD_UDP_MAX_CHUNKS  = 512,
    LD_UDP_FEC_GROUP   = 8,
    LD_UDP_MAX_PACKET  = LD_UDP_HEADER_SIZE + LD_UDP_MAX_CHUNK + LD_UDP_TAG_SIZE /* 1220 */
};

typedef enum {
    LDUdpHello       = 0x01,
    LDUdpAck         = 0x02,
    LDUdpVideoChunk  = 0x03,
    LDUdpVideoFec    = 0x04,
    LDUdpVideoConfig = 0x05
} LDUdpPacketType;

typedef struct {
    uint8_t  type;
    uint8_t  flags;
    uint32_t sessionId;
    uint32_t frameId;
    uint16_t shardIdx;
    uint16_t shardCount;
    uint32_t timestampMs;
    uint16_t payloadLen;
    uint16_t origLen;
} LDUdpHeader;

/* 24-byte big-endian UDP packet header:
 * [0..1]   magic (0x4C55)
 * [2]      type
 * [3]      flags (bit0: keyframe)
 * [4..7]   sessionId
 * [8..11]  frameId
 * [12..13] shardIdx (for FEC: groupStart)
 * [14..15] shardCount (for FEC: groupLen)
 * [16..19] timestampMs
 * [20..21] payloadLen
 * [22..23] origLen (for FEC: XOR of shard lengths in group)
 */
static inline void ld_udp_write_header(uint8_t *dst, const LDUdpHeader *hdr) {
    ld_put_u16(dst + 0, LD_UDP_MAGIC);
    dst[2] = hdr->type;
    dst[3] = hdr->flags;
    ld_put_u32(dst + 4, hdr->sessionId);
    ld_put_u32(dst + 8, hdr->frameId);
    ld_put_u16(dst + 12, hdr->shardIdx);
    ld_put_u16(dst + 14, hdr->shardCount);
    ld_put_u32(dst + 16, hdr->timestampMs);
    ld_put_u16(dst + 20, hdr->payloadLen);
    ld_put_u16(dst + 22, hdr->origLen);
}

static inline bool ld_udp_read_header(const uint8_t *src, size_t len, LDUdpHeader *out) {
    if (!src || !out || len < LD_UDP_HEADER_SIZE) return false;
    if (ld_get_u16(src) != LD_UDP_MAGIC) return false;
    out->type = src[2];
    out->flags = src[3];
    out->sessionId = ld_get_u32(src + 4);
    out->frameId = ld_get_u32(src + 8);
    out->shardIdx = ld_get_u16(src + 12);
    out->shardCount = ld_get_u16(src + 14);
    out->timestampMs = ld_get_u32(src + 16);
    out->payloadLen = ld_get_u16(src + 20);
    out->origLen = ld_get_u16(src + 22);
    return true;
}

static inline void ld_udp_build_iv(const LDUdpHeader *hdr, uint8_t iv[16]) {
    ld_put_u32(iv + 0, hdr->sessionId);
    ld_put_u32(iv + 4, hdr->frameId);
    iv[8] = hdr->type;
    iv[9] = hdr->flags;
    ld_put_u16(iv + 10, hdr->shardIdx);
    ld_put_u16(iv + 12, hdr->shardCount);
    iv[14] = 0;
    iv[15] = 0;
}

static inline bool ld_udp_crypt_ctr(const uint8_t encKey[16],
                                      const uint8_t iv[16],
                                      const uint8_t *in,
                                      uint8_t *out,
                                      size_t len) {
    if (len == 0) return true;
    if (!encKey || !iv || !in || !out) return false;
    CCCryptorRef ref = NULL;
    CCCryptorStatus st = CCCryptorCreateWithMode(
        kCCEncrypt,
        kCCModeCTR,
        kCCAlgorithmAES,
        ccNoPadding,
        iv,
        encKey,
        16,
        NULL,
        0,
        0,
        kCCModeOptionCTR_BE,
        &ref
    );
    if (st != kCCSuccess || !ref) return false;
    size_t dataOutMoved = 0;
    st = CCCryptorUpdate(ref, in, len, out, len, &dataOutMoved);
    CCCryptorRelease(ref);
    return (st == kCCSuccess && dataOutMoved == len);
}

static inline bool ld_udp_seal_packet(const uint8_t key[LD_UDP_KEY_SIZE],
                                      const LDUdpHeader *hdr,
                                      const uint8_t *plaintext,
                                      uint8_t *outBuf,
                                      size_t outCap,
                                      size_t *outLen) {
    if (!key || !hdr || !outBuf || !outLen) return false;
    size_t plen = (size_t)hdr->payloadLen;
    size_t total = LD_UDP_HEADER_SIZE + plen + LD_UDP_TAG_SIZE;
    if (plen > LD_UDP_MAX_CHUNK || outCap < total) return false;
    if (plen > 0 && !plaintext) return false;

    ld_udp_write_header(outBuf, hdr);
    if (plen > 0) {
        uint8_t iv[16];
        ld_udp_build_iv(hdr, iv);
        if (!ld_udp_crypt_ctr(key, iv, plaintext, outBuf + LD_UDP_HEADER_SIZE, plen)) {
            return false;
        }
    }

    uint8_t fullMac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256,
           key + 16,
           16,
           outBuf,
           LD_UDP_HEADER_SIZE + plen,
           fullMac);
    memcpy(outBuf + LD_UDP_HEADER_SIZE + plen, fullMac, LD_UDP_TAG_SIZE);
    *outLen = total;
    return true;
}

static inline bool ld_udp_open_packet(const uint8_t key[LD_UDP_KEY_SIZE],
                                      const uint8_t *inBuf,
                                      size_t inLen,
                                      LDUdpHeader *outHdr,
                                      uint8_t *outPlain,
                                      size_t plainCap) {
    if (!key || !inBuf || !outHdr) return false;
    if (inLen < LD_UDP_HEADER_SIZE + LD_UDP_TAG_SIZE) return false;

    LDUdpHeader hdr;
    if (!ld_udp_read_header(inBuf, inLen, &hdr)) return false;
    size_t plen = (size_t)hdr.payloadLen;
    if (plen > LD_UDP_MAX_CHUNK) return false;
    if (inLen != LD_UDP_HEADER_SIZE + plen + LD_UDP_TAG_SIZE) return false;
    if (plen > 0 && (!outPlain || plainCap < plen)) return false;

    uint8_t fullMac[CC_SHA256_DIGEST_LENGTH];
    CCHmac(kCCHmacAlgSHA256,
           key + 16,
           16,
           inBuf,
           LD_UDP_HEADER_SIZE + plen,
           fullMac);

    const uint8_t *inTag = inBuf + LD_UDP_HEADER_SIZE + plen;
    uint8_t diff = 0;
    for (size_t i = 0; i < LD_UDP_TAG_SIZE; i++) {
        diff |= (uint8_t)(fullMac[i] ^ inTag[i]);
    }
    if (diff != 0) return false;

    if (plen > 0) {
        uint8_t iv[16];
        ld_udp_build_iv(&hdr, iv);
        if (!ld_udp_crypt_ctr(key, iv, inBuf + LD_UDP_HEADER_SIZE, outPlain, plen)) {
            return false;
        }
    }

    *outHdr = hdr;
    return true;
}

#ifdef __cplusplus
}
#endif

#endif /* LANDESK_UDP_H */
