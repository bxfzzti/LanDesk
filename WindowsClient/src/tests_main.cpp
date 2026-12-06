#include <cassert>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <mutex>
#include <condition_variable>
#include <string>
#include <vector>

#include "protocol_core.h"
#include "tls_client.h"

#ifdef _WIN32
#  include <objbase.h>
#  include "video_decoder.h"
#endif

using namespace landesk;

namespace {

int g_failures = 0;

void check(bool cond, const char* msg) {
    if (!cond) {
        std::fprintf(stderr, "[FAIL] %s\n", msg);
        ++g_failures;
    } else {
        std::printf("[PASS] %s\n", msg);
    }
}

void testProtocolStructs() {
    uint8_t hbuf[LD_HEADER_SIZE]{};
    ld_write_header(hbuf, LDMsgVideoFrame, 1, 123456, 7890);
    LDFrameHeader hdr{};
    check(ld_read_header(hbuf, &hdr), "ld_read_header valid");
    check(hdr.type == LDMsgVideoFrame && hdr.flags == 1 && hdr.length == 123456 && hdr.timestampMs == 7890,
          "header round-trip fields");

    LDMousePayload m{};
    m.subtype = LDMouseScroll;
    m.clickCount = 1;
    m.buttonNumber = 0;
    m.scrollFlags = 2u | (1u << 16);
    m.normX = 0.25f;
    m.normY = 0.75f;
    m.deltaX = -12.5f;
    m.deltaY = 36.25f;
    uint8_t mbuf[LD_MOUSE_PAYLOAD_SIZE]{};
    ld_write_mouse(mbuf, &m);
    LDMousePayload m2{};
    check(ld_read_mouse(mbuf, sizeof(mbuf), &m2), "ld_read_mouse valid");
    check(m2.subtype == LDMouseScroll && m2.scrollFlags == m.scrollFlags &&
          std::fabs(m2.normX - 0.25f) < 1e-5f && std::fabs(m2.deltaY - 36.25f) < 1e-5f,
          "mouse payload round-trip");

    LDKeyPayload k{};
    k.subtype = LDKeyDown;
    k.isRepeat = 1;
    k.keyCode = 0x08; // 'C'
    k.modifiers = MAC_FLAG_COMMAND | MAC_FLAG_SHIFT;
    uint8_t kbuf[LD_KEY_PAYLOAD_SIZE]{};
    ld_write_key(kbuf, &k);
    LDKeyPayload k2{};
    check(ld_read_key(kbuf, sizeof(kbuf), &k2), "ld_read_key valid");
    check(k2.subtype == LDKeyDown && k2.isRepeat == 1 && k2.keyCode == 0x08 && k2.modifiers == k.modifiers,
          "key payload round-trip");
}

void testJsonAndWelcome() {
    std::string raw = R"({
        "ok": true,
        "hostName": "Mac-mini.local",
        "screenWidth": 2560,
        "screenHeight": 1600,
        "virtualDisplayActive": true,
        "tlsEncrypted": true,
        "trustToken": "tok_abc123",
        "activeDisplayId": 42,
        "displays": [
            {"id": 42, "name": "内建显示器 \"Retina\"", "width": 2560, "height": 1600, "isMain": true}
        ]
    })";
    WelcomeInfo w = parseWelcomeJson(raw);
    check(w.ok && w.hostName == "Mac-mini.local" && w.screenWidth == 2560 && w.screenHeight == 1600,
          "parseWelcomeJson core fields");
    check(w.virtualDisplayActive && w.tlsEncrypted && w.trustToken == "tok_abc123",
          "parseWelcomeJson flags and token");
    check(w.displays.size() == 1 && w.displays[0].id == 42 && w.displays[0].isMain &&
          w.displays[0].name == "内建显示器 \"Retina\"",
          "parseWelcomeJson UTF-8 escaped display array");

    std::map<std::string, JsonValue> obj;
    obj["cmd"] = JsonValue::makeString("setQuality");
    obj["bitrateMbps"] = JsonValue::makeNumber(30);
    obj["fps"] = JsonValue::makeNumber(60);
    std::string dumped = JsonValue::makeObject(std::move(obj)).dump();
    JsonValue parsed;
    check(JsonValue::parse(dumped, parsed) && parsed.getInt("bitrateMbps") == 30 &&
          parsed.getString("cmd") == "setQuality",
          "JSON dump + parse round-trip");
}

void testH264AvccToAnnexB() {
    const std::vector<uint8_t> sps = {
        0x67, 0x42, 0xc0, 0x1e, 0xd9, 0x04, 0x26, 0xc0, 0x44, 0x00, 0x00, 0x03,
        0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xc8, 0x3c, 0x58, 0xb9, 0x20
    };
    const std::vector<uint8_t> pps = { 0x68, 0xcb, 0x83, 0xcb, 0x20 };
    const std::vector<uint8_t> idr = {
        0x65, 0x88, 0x84, 0x0a, 0xf1, 0x18, 0xa0, 0x00, 0x27, 0xa7, 0x1c, 0x00,
        0x04, 0xbe, 0x23, 0x80, 0x00, 0x82, 0xec, 0x9c, 0x9c, 0x9d, 0x75, 0xd7,
        0x5d, 0x75, 0xd7, 0x5d, 0x75, 0xd7, 0x5e
    };

    std::vector<uint8_t> cfg(4 + sps.size() + pps.size());
    ld_put_u16(cfg.data(), static_cast<uint16_t>(sps.size()));
    std::memcpy(cfg.data() + 2, sps.data(), sps.size());
    ld_put_u16(cfg.data() + 2 + sps.size(), static_cast<uint16_t>(pps.size()));
    std::memcpy(cfg.data() + 4 + sps.size(), pps.data(), pps.size());

    std::vector<uint8_t> parsedSps, parsedPps;
    check(parseVideoConfig(cfg.data(), cfg.size(), parsedSps, parsedPps), "parseVideoConfig valid");
    check(parsedSps == sps && parsedPps == pps, "parseVideoConfig exact SPS/PPS bytes");

    std::vector<uint8_t> avcc(4 + idr.size());
    ld_put_u32(avcc.data(), static_cast<uint32_t>(idr.size()));
    std::memcpy(avcc.data() + 4, idr.data(), idr.size());

    std::vector<uint8_t> annexB = convertAvccFrameToAnnexB(avcc.data(), avcc.size(), true, parsedSps, parsedPps, false);
    const size_t expectedLen = 4 + sps.size() + 4 + pps.size() + 4 + idr.size();
    check(annexB.size() == expectedLen, "Annex-B keyframe length includes start codes + SPS + PPS + IDR");
    check(annexB[0] == 0 && annexB[1] == 0 && annexB[2] == 0 && annexB[3] == 1 && annexB[4] == 0x67,
          "Annex-B starts with SPS start code");
}

void testKeyboardMapping() {
    check(mapWinVkToMacKeyCode('C', 0, false, true) == 0x08, "VK_C -> macOS 0x08");
    check(mapWinVkToMacKeyCode(0x0D /* VK_RETURN */, 0, false, true) == 0x24, "Enter -> Return (0x24)");
    check(mapWinVkToMacKeyCode(0x0D /* VK_RETURN */, 0, true, true) == 0x4C, "Extended Enter -> KeypadEnter (0x4C)");
    check(mapWinVkToMacKeyCode(0xA2 /* VK_LCONTROL */, 0, false, true) == 0x37, "Ctrl -> Command when swap=true");
    check(mapWinVkToMacKeyCode(0xA2 /* VK_LCONTROL */, 0, false, false) == 0x3B, "Ctrl -> Control when swap=false");
    check(mapWinVkToMacKeyCode(0x5B /* VK_LWIN */, 0, true, true) == 0x3B, "Win -> Control when swap=true");
    check(buildMacModifierMask(true, true, false, false, false, true) == (MAC_FLAG_SHIFT | MAC_FLAG_COMMAND),
          "Shift+Ctrl -> Shift+Command when swap=true");
    check(buildMacModifierMask(false, true, true, false, false, false) == (MAC_FLAG_CONTROL | MAC_FLAG_ALTERNATE),
          "Ctrl+Alt -> Control+Option when swap=false");
}

void testLoopbackTlsPsk() {
    std::string details;
    bool ok = TLSClient::runLoopbackPskTest(details);
    std::printf("   TLS-PSK loopback details: %s\n", details.c_str());
    check(ok, "mbedTLS TLS 1.2 PSK (0x00A8) loopback handshake + data");
}

#ifdef _WIN32
void testWindowsMftDecoder() {
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    VideoDecoder dec;
    std::string err;
    bool inited = dec.init(nullptr, err);
    if (!inited) {
        std::fprintf(stderr, "   VideoDecoder::init err: %s\n", err.c_str());
    }
    check(inited, "Windows Media Foundation H.264 MFT init");
    if (inited) {
        const std::vector<uint8_t> sps = {
            0x67, 0x42, 0xc0, 0x1e, 0xd9, 0x04, 0x26, 0xc0, 0x44, 0x00, 0x00, 0x03,
            0x00, 0x04, 0x00, 0x00, 0x03, 0x00, 0xc8, 0x3c, 0x58, 0xb9, 0x20
        };
        const std::vector<uint8_t> pps = { 0x68, 0xcb, 0x83, 0xcb, 0x20 };
        const std::vector<uint8_t> idr = {
            0x65, 0x88, 0x84, 0x0a, 0xf1, 0x18, 0xa0, 0x00, 0x27, 0xa7, 0x1c, 0x00,
            0x04, 0xbe, 0x23, 0x80, 0x00, 0x82, 0xec, 0x9c, 0x9c, 0x9d, 0x75, 0xd7,
            0x5d, 0x75, 0xd7, 0x5d, 0x75, 0xd7, 0x5e
        };
        std::vector<uint8_t> cfg(4 + sps.size() + pps.size());
        ld_put_u16(cfg.data(), static_cast<uint16_t>(sps.size()));
        std::memcpy(cfg.data() + 2, sps.data(), sps.size());
        ld_put_u16(cfg.data() + 2 + sps.size(), static_cast<uint16_t>(pps.size()));
        std::memcpy(cfg.data() + 4 + sps.size(), pps.data(), pps.size());
        dec.applyConfig(cfg);

        std::vector<uint8_t> avcc(4 + idr.size());
        ld_put_u32(avcc.data(), static_cast<uint32_t>(idr.size()));
        std::memcpy(avcc.data() + 4, idr.data(), idr.size());

        int decodedCount = 0;
        UINT decW = 0, decH = 0;
        dec.onFrameDecoded = [&](UINT w, UINT h, bool hw) {
            (void)hw;
            ++decodedCount;
            decW = w;
            decH = h;
        };
        bool fed1 = dec.decodeFrame(avcc, true, 0);
        bool fed2 = dec.decodeFrame(avcc, true, 16);
        dec.flush();
        std::printf("   MFT decode stats: fed=(%d,%d) decodedCount=%d dims=%ux%u\n",
                    fed1 ? 1 : 0, fed2 ? 1 : 0, decodedCount, decW, decH);
        check(fed1 && fed2, "MFT ProcessInput on real H.264 IDR frames");
        check(decodedCount >= 1 && decW == 64 && decH == 64, "MFT decoded 64x64 NV12 frame");
    }
    dec.shutdown();
    CoUninitialize();
}
#endif

int runE2EAgainstHost(const std::string& host, uint16_t port, const std::string& pin) {
    std::printf("=== Cross-stack E2E test: mbedTLS -> macOS Host (%s:%u) ===\n", host.c_str(), port);
    const std::string clientId = "win-interop-test-001";

    // 1. Wrong PIN must be rejected
    {
        TLSClient c;
        std::mutex m;
        std::condition_variable cv;
        bool gotWelcome = false;
        WelcomeInfo w{};
        c.onWelcome = [&](const WelcomeInfo& info) {
            std::lock_guard<std::mutex> lk(m);
            w = info;
            gotWelcome = true;
            cv.notify_all();
        };
        ConnectOptions opts;
        opts.host = host;
        opts.port = port;
        opts.pin = "000000";
        opts.clientId = clientId;
        opts.clientName = "WindowsInterop";
        std::string err;
        check(c.connect(opts, err), ("Connect for wrong-PIN check (" + err + ")").c_str());
        std::unique_lock<std::mutex> lk(m);
        cv.wait_for(lk, std::chrono::seconds(5), [&]() { return gotWelcome; });
        check(gotWelcome && !w.ok, "Wrong PIN rejected cleanly by macOS Host");
        c.disconnect();
    }

    // 2. Right PIN + trustThisDevice -> receives trustToken
    std::string issuedToken;
    {
        TLSClient c;
        std::mutex m;
        std::condition_variable cv;
        bool gotWelcome = false;
        WelcomeInfo w{};
        c.onWelcome = [&](const WelcomeInfo& info) {
            std::lock_guard<std::mutex> lk(m);
            w = info;
            gotWelcome = true;
            cv.notify_all();
        };
        ConnectOptions opts;
        opts.host = host;
        opts.port = port;
        opts.pin = pin;
        opts.clientId = clientId;
        opts.clientName = "WindowsInterop";
        opts.trustThisDevice = true;
        std::string err;
        check(c.connect(opts, err), ("Connect with valid PIN (" + err + ")").c_str());
        std::unique_lock<std::mutex> lk(m);
        cv.wait_for(lk, std::chrono::seconds(5), [&]() { return gotWelcome; });
        check(gotWelcome && w.ok && w.tlsEncrypted && !w.trustToken.empty(),
              "Valid PIN authenticated + issued trustToken");
        issuedToken = w.trustToken;
        c.disconnect();
    }

    // 3. Reconnect with empty PIN + trustToken -> Ping/Pong + Clipboard + FileTransfer
    {
        TLSClient c;
        std::mutex m;
        std::condition_variable cv;
        bool gotWelcome = false;
        bool gotRtt = false;
        bool gotClip = false;
        double rttMs = -1.0;
        std::string rxClip;
        WelcomeInfo w{};

        c.onWelcome = [&](const WelcomeInfo& info) {
            std::lock_guard<std::mutex> lk(m);
            w = info;
            gotWelcome = true;
            cv.notify_all();
        };
        c.onRttUpdated = [&](double ms) {
            std::lock_guard<std::mutex> lk(m);
            rttMs = ms;
            gotRtt = true;
            cv.notify_all();
        };
        c.onClipboard = [&](uint8_t kind, const std::vector<uint8_t>& content) {
            if (kind == LDClipboardText) {
                std::lock_guard<std::mutex> lk(m);
                rxClip.assign(reinterpret_cast<const char*>(content.data()), content.size());
                gotClip = true;
                cv.notify_all();
            }
        };

        ConnectOptions opts;
        opts.host = host;
        opts.port = port;
        opts.pin = "";
        opts.clientId = clientId;
        opts.clientName = "WindowsInterop";
        opts.trustToken = issuedToken;
        std::string err;
        check(c.connect(opts, err), ("Trusted reconnect (" + err + ")").c_str());

        {
            std::unique_lock<std::mutex> lk(m);
            cv.wait_for(lk, std::chrono::seconds(5), [&]() { return gotWelcome; });
            check(gotWelcome && w.ok, "Empty-PIN trusted reconnect succeeded");
        }

        // Wait for Pong RTT
        {
            std::unique_lock<std::mutex> lk(m);
            cv.wait_for(lk, std::chrono::seconds(3), [&]() { return gotRtt; });
            std::printf("   E2E Ping/Pong RTT = %.2f ms\n", rttMs);
            check(gotRtt && rttMs >= 0.0, "Ping/Pong RTT received from macOS Host");
        }

        // Clipboard round-trip (Host selftest echoes LDMsgClipboard)
        const std::string clipText = "LanDesk Windows->Mac 中文剪贴板测试 2026";
        std::vector<uint8_t> clipBytes(clipText.begin(), clipText.end());
        c.sendClipboard(LDClipboardText, clipBytes);
        {
            std::unique_lock<std::mutex> lk(m);
            cv.wait_for(lk, std::chrono::seconds(3), [&]() { return gotClip; });
            check(gotClip && rxClip == clipText, "Clipboard UTF-8 round-trip");
        }

        // 512 KB File transfer SHA-256 verification
        std::string tmpPath = "/tmp/landesk_win_interop_512k.bin";
        FILE* fp = std::fopen(tmpPath.c_str(), "wb");
        if (fp) {
            std::vector<uint8_t> payload(512 * 1024);
            for (size_t i = 0; i < payload.size(); ++i) payload[i] = static_cast<uint8_t>((i * 131 + 7) & 0xFF);
            std::fwrite(payload.data(), 1, payload.size(), fp);
            std::fclose(fp);
        }
        std::string fileMsg;
        bool fileOk = c.sendFile(tmpPath, nullptr, fileMsg);
        std::remove(tmpPath.c_str());
        std::printf("   E2E File transfer result: ok=%d msg=%s\n", fileOk ? 1 : 0, fileMsg.c_str());
        check(fileOk, "512 KB file transfer SHA-256 verified by macOS Host");

        c.disconnect();
    }

    return g_failures == 0 ? 0 : 1;
}

} // namespace

int main(int argc, char** argv) {
    std::setvbuf(stdout, nullptr, _IONBF, 0);
    testProtocolStructs();
    testJsonAndWelcome();
    testH264AvccToAnnexB();
    testKeyboardMapping();
    testLoopbackTlsPsk();
#ifdef _WIN32
    testWindowsMftDecoder();
#endif

    if (argc >= 5 && std::string(argv[1]) == "--e2e-host") {
        std::string host = argv[2];
        uint16_t port = static_cast<uint16_t>(std::atoi(argv[3]));
        std::string pin = argv[4];
        runE2EAgainstHost(host, port, pin);
    }

    if (g_failures == 0) {
        std::printf("\nALL TESTS PASSED.\n");
        return 0;
    }
    std::fprintf(stderr, "\n%d TEST(S) FAILED.\n", g_failures);
    return 1;
}
