#ifndef LANDESK_PROTOCOL_H
#define LANDESK_PROTOCOL_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#include <string.h>

#ifdef __cplusplus
extern "C" {
#endif

enum {
    LD_MAGIC = 0x4C44, /* 'LD' */
    LD_DEFAULT_PORT = 47890,
    LD_SHARE_PORT = 47891,
    LD_HEADER_SIZE = 12,
    LD_MAX_PAYLOAD = 67108864, /* 64 MB */
    LD_MOUSE_PAYLOAD_SIZE = 24,
    LD_KEY_PAYLOAD_SIZE = 12,
    LD_CURSOR_HEADER_SIZE = 20,
    LD_DIRTY_TILE_HEADER_SIZE = 16
};

#define LD_BONJOUR_TYPE     "_landesk._tcp"
#define LD_TLS_PSK_IDENTITY "landesk-v2"
#define LD_TLS_PSK_SECRET   "LanDesk-V2-AES128GCM-LAN-Transport-Key"
#define LD_TLS_CIPHERSUITE  0x00A8 /* TLS_PSK_WITH_AES_128_GCM_SHA256 */

typedef enum {
    LDMsgHello       = 0x01,
    LDMsgWelcome     = 0x02,
    LDMsgVideoConfig = 0x03,
    LDMsgVideoFrame  = 0x04,
    LDMsgAudioPCM    = 0x05,
    LDMsgAudioAAC    = 0x06,

    LDMsgMouseEvent  = 0x10,
    LDMsgKeyEvent    = 0x11,
    LDMsgClipboard   = 0x12,
    LDMsgControl     = 0x13,
    LDMsgPing        = 0x14,
    LDMsgPong        = 0x15,
    LDMsgCursorShape = 0x16,
    LDMsgDirtyTile   = 0x17,

    LDMsgFileBegin   = 0x20,
    LDMsgFileChunk   = 0x21,
    LDMsgFileEnd     = 0x22,
    LDMsgFileAck     = 0x23
} LDMsgType;

typedef enum {
    LDMouseMove      = 0,
    LDMouseLeftDown  = 1,
    LDMouseLeftUp    = 2,
    LDMouseRightDown = 3,
    LDMouseRightUp   = 4,
    LDMouseOtherDown = 5,
    LDMouseOtherUp   = 6,
    LDMouseLeftDrag  = 7,
    LDMouseRightDrag = 8,
    LDMouseOtherDrag = 9,
    LDMouseScroll    = 10
} LDMouseSubtype;

typedef enum {
    LDKeyDown         = 0,
    LDKeyUp           = 1,
    LDKeyFlagsChanged = 2
} LDKeySubtype;

typedef enum {
    LDClipboardText = 1,
    LDClipboardPNG  = 2
} LDClipboardKind;

typedef struct {
    uint8_t  type;
    uint8_t  flags;
    uint16_t reserved;
    uint32_t length;
    uint32_t timestampMs;
} LDFrameHeader;

typedef struct {
    uint8_t  subtype;
    uint8_t  clickCount;
    uint16_t buttonNumber;
    uint32_t scrollFlags;
    float    normX;
    float    normY;
    float    deltaX;
    float    deltaY;
} LDMousePayload;

typedef struct {
    uint8_t  subtype;
    uint8_t  isRepeat;
    uint16_t keyCode;
    uint64_t modifiers;
} LDKeyPayload;

typedef struct {
    uint32_t cursorId;
    uint16_t width;
    uint16_t height;
    uint16_t hotX;
    uint16_t hotY;
    uint8_t  visible;
    uint8_t  scaleX10;
    uint16_t reserved;
    uint32_t lz4Len;
} LDCursorHeader;

typedef struct {
    uint16_t x;
    uint16_t y;
    uint16_t width;
    uint16_t height;
    uint8_t  flags;
    uint8_t  reserved8;
    uint16_t reserved16;
    uint32_t rawLen;
} LDDirtyTileHeader;

static inline void ld_put_u16(uint8_t *dst, uint16_t v) {
    dst[0] = (uint8_t)((v >> 8) & 0xFF);
    dst[1] = (uint8_t)(v & 0xFF);
}

static inline uint16_t ld_get_u16(const uint8_t *src) {
    return (uint16_t)(((uint16_t)src[0] << 8) | (uint16_t)src[1]);
}

static inline void ld_put_u32(uint8_t *dst, uint32_t v) {
    dst[0] = (uint8_t)((v >> 24) & 0xFF);
    dst[1] = (uint8_t)((v >> 16) & 0xFF);
    dst[2] = (uint8_t)((v >> 8) & 0xFF);
    dst[3] = (uint8_t)(v & 0xFF);
}

static inline uint32_t ld_get_u32(const uint8_t *src) {
    return ((uint32_t)src[0] << 24) |
           ((uint32_t)src[1] << 16) |
           ((uint32_t)src[2] << 8)  |
           ((uint32_t)src[3]);
}

static inline void ld_put_u64(uint8_t *dst, uint64_t v) {
    ld_put_u32(dst, (uint32_t)(v >> 32));
    ld_put_u32(dst + 4, (uint32_t)(v & 0xFFFFFFFFULL));
}

static inline uint64_t ld_get_u64(const uint8_t *src) {
    return ((uint64_t)ld_get_u32(src) << 32) | (uint64_t)ld_get_u32(src + 4);
}

static inline void ld_put_f32(uint8_t *dst, float f) {
    uint32_t bits = 0;
    memcpy(&bits, &f, 4);
    ld_put_u32(dst, bits);
}

static inline float ld_get_f32(const uint8_t *src) {
    uint32_t bits = ld_get_u32(src);
    float f = 0.0f;
    memcpy(&f, &bits, 4);
    return f;
}

/* 12-byte big-endian header:
 * [0..1] magic (0x4C44)
 * [2]    type
 * [3]    flags
 * [4..7] payload length
 * [8..11] timestampMs
 */
static inline void ld_write_header(uint8_t *buf, uint8_t type, uint8_t flags, uint32_t length, uint32_t tsMs) {
    ld_put_u16(buf + 0, LD_MAGIC);
    buf[2] = type;
    buf[3] = flags;
    ld_put_u32(buf + 4, length);
    ld_put_u32(buf + 8, tsMs);
}

static inline bool ld_read_header(const uint8_t *buf, LDFrameHeader *out) {
    if (!buf || !out) return false;
    if (ld_get_u16(buf) != LD_MAGIC) return false;
    uint32_t len = ld_get_u32(buf + 4);
    if (len > LD_MAX_PAYLOAD) return false;
    out->type = buf[2];
    out->flags = buf[3];
    out->reserved = 0;
    out->length = len;
    out->timestampMs = ld_get_u32(buf + 8);
    return true;
}

/* 24-byte mouse payload */
static inline void ld_write_mouse(uint8_t *buf, const LDMousePayload *p) {
    buf[0] = p->subtype;
    buf[1] = p->clickCount;
    ld_put_u16(buf + 2, p->buttonNumber);
    ld_put_u32(buf + 4, p->scrollFlags);
    ld_put_f32(buf + 8, p->normX);
    ld_put_f32(buf + 12, p->normY);
    ld_put_f32(buf + 16, p->deltaX);
    ld_put_f32(buf + 20, p->deltaY);
}

static inline bool ld_read_mouse(const uint8_t *buf, size_t len, LDMousePayload *out) {
    if (!buf || !out || len < LD_MOUSE_PAYLOAD_SIZE) return false;
    out->subtype = buf[0];
    out->clickCount = buf[1];
    out->buttonNumber = ld_get_u16(buf + 2);
    out->scrollFlags = ld_get_u32(buf + 4);
    out->normX = ld_get_f32(buf + 8);
    out->normY = ld_get_f32(buf + 12);
    out->deltaX = ld_get_f32(buf + 16);
    out->deltaY = ld_get_f32(buf + 20);
    return true;
}

/* 12-byte key payload */
static inline void ld_write_key(uint8_t *buf, const LDKeyPayload *p) {
    buf[0] = p->subtype;
    buf[1] = p->isRepeat;
    ld_put_u16(buf + 2, p->keyCode);
    ld_put_u64(buf + 4, p->modifiers);
}

static inline bool ld_read_key(const uint8_t *buf, size_t len, LDKeyPayload *out) {
    if (!buf || !out || len < LD_KEY_PAYLOAD_SIZE) return false;
    out->subtype = buf[0];
    out->isRepeat = buf[1];
    out->keyCode = ld_get_u16(buf + 2);
    out->modifiers = ld_get_u64(buf + 4);
    return true;
}

/* 20-byte cursor header */
static inline void ld_write_cursor_header(uint8_t *buf, const LDCursorHeader *h) {
    ld_put_u32(buf + 0, h->cursorId);
    ld_put_u16(buf + 4, h->width);
    ld_put_u16(buf + 6, h->height);
    ld_put_u16(buf + 8, h->hotX);
    ld_put_u16(buf + 10, h->hotY);
    buf[12] = h->visible;
    buf[13] = h->scaleX10;
    ld_put_u16(buf + 14, h->reserved);
    ld_put_u32(buf + 16, h->lz4Len);
}

static inline bool ld_read_cursor_header(const uint8_t *buf, size_t len, LDCursorHeader *out) {
    if (!buf || !out || len < LD_CURSOR_HEADER_SIZE) return false;
    out->cursorId = ld_get_u32(buf + 0);
    out->width = ld_get_u16(buf + 4);
    out->height = ld_get_u16(buf + 6);
    out->hotX = ld_get_u16(buf + 8);
    out->hotY = ld_get_u16(buf + 10);
    out->visible = buf[12];
    out->scaleX10 = buf[13];
    out->reserved = ld_get_u16(buf + 14);
    out->lz4Len = ld_get_u32(buf + 16);
    return true;
}

/* 16-byte dirty tile header */
static inline void ld_write_dirty_tile_header(uint8_t *buf, const LDDirtyTileHeader *h) {
    ld_put_u16(buf + 0, h->x);
    ld_put_u16(buf + 2, h->y);
    ld_put_u16(buf + 4, h->width);
    ld_put_u16(buf + 6, h->height);
    buf[8] = h->flags;
    buf[9] = h->reserved8;
    ld_put_u16(buf + 10, h->reserved16);
    ld_put_u32(buf + 12, h->rawLen);
}

static inline bool ld_read_dirty_tile_header(const uint8_t *buf, size_t len, LDDirtyTileHeader *out) {
    if (!buf || !out || len < LD_DIRTY_TILE_HEADER_SIZE) return false;
    out->x = ld_get_u16(buf + 0);
    out->y = ld_get_u16(buf + 2);
    out->width = ld_get_u16(buf + 4);
    out->height = ld_get_u16(buf + 6);
    out->flags = buf[8];
    out->reserved8 = buf[9];
    out->reserved16 = ld_get_u16(buf + 10);
    out->rawLen = ld_get_u32(buf + 12);
    return true;
}

#ifdef __cplusplus
}
#endif

#endif /* LANDESK_PROTOCOL_H */
