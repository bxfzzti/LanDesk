#pragma once

#include <atomic>
#include <condition_variable>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <queue>
#include <string>
#include <thread>
#include <vector>

#include "protocol_core.h"

namespace landesk {

struct ConnectOptions {
    std::string host;
    uint16_t port = LD_DEFAULT_PORT;
    std::string pin;
    std::string clientId;
    std::string clientName;
    std::string trustToken;
    bool trustThisDevice = false;
    int bitrateMbps = 20;
    int fps = 60;
    bool audioEnabled = true;
    int clientPixelWidth = 1920;
    int clientPixelHeight = 1080;
};

class TLSClient {
public:
    using WelcomeCallback = std::function<void(const WelcomeInfo&)>;
    using DisconnectedCallback = std::function<void(const std::string& reason)>;
    using VideoConfigCallback = std::function<void(const std::vector<uint8_t>&)>;
    using VideoFrameCallback = std::function<void(const std::vector<uint8_t>&, bool isKey, uint32_t tsMs)>;
    using AudioCallback = std::function<void(const std::vector<uint8_t>&, uint32_t tsMs)>;
    using ClipboardCallback = std::function<void(uint8_t kind, const std::vector<uint8_t>& content)>;
    using RttCallback = std::function<void(double ms)>;

    TLSClient();
    ~TLSClient();

    TLSClient(const TLSClient&) = delete;
    TLSClient& operator=(const TLSClient&) = delete;

    WelcomeCallback onWelcome;
    DisconnectedCallback onDisconnected;
    VideoConfigCallback onVideoConfig;
    VideoFrameCallback onVideoFrame;
    AudioCallback onAudioPCM;
    ClipboardCallback onClipboard;
    RttCallback onRttUpdated;

    bool connect(const ConnectOptions& opts, std::string& outError);
    void disconnect(const std::string& reason = "");

    bool isConnected() const { return connected_.load(); }
    bool isAuthenticated() const { return authenticated_.load(); }
    int queuedVideoFrames() const;

    bool sendMouse(const LDMousePayload& mouse);
    bool sendKey(const LDKeyPayload& key);
    bool sendClipboard(uint8_t kind, const std::vector<uint8_t>& content);
    bool sendControlJson(const JsonValue& obj);

    bool requestKeyframe();
    bool setQuality(int bitrateMbps, int fps);
    bool setAudioEnabled(bool enabled);
    bool setVirtualDisplayEnabled(bool enabled);
    bool setRemoteCursorEnabled(bool enabled);
    bool setResolutionMaxWidth(int maxWidth);
    bool selectDisplay(uint32_t displayId);

    // Blocking SHA-256 + chunked file transfer (call from worker thread)
    bool sendFile(
        const std::string& utf8Path,
        const std::function<void(uint64_t sent, uint64_t total)>& onProgress,
        std::string& outMessage
    );

    static bool runLoopbackPskTest(std::string& outDetails);
    static std::string sha256Hex(const uint8_t* data, size_t len);
    static std::string localHostName();

private:
    enum class VideoItemType { Config, Frame };
    struct VideoWorkItem {
        VideoItemType type = VideoItemType::Frame;
        std::vector<uint8_t> data;
        bool isKey = false;
        uint32_t tsMs = 0;
    };

    void runLoops(ConnectOptions opts);
    void pingLoop();
    void videoLoop();
    bool sendPacket(uint8_t type, uint8_t flags, const uint8_t* payload, size_t len, uint32_t tsMs);
    bool sendPacketVec(uint8_t type, uint8_t flags, const std::vector<uint8_t>& payload, uint32_t tsMs);
    void handlePacket(const LDFrameHeader& hdr, const std::vector<uint8_t>& payload);
    void cleanupSocketAndSsl();

    struct Impl;
    Impl* impl_ = nullptr;

    std::atomic<bool> stopRequested_{ false };
    std::atomic<bool> connected_{ false };
    std::atomic<bool> authenticated_{ false };
    std::atomic<bool> pendingApproval_{ false };

    std::mutex writeMutex_;
    std::mutex stateMutex_;

    std::thread netThread_;
    std::thread pingThread_;
    std::thread videoThread_;

    std::mutex videoMutex_;
    std::condition_variable videoCv_;
    std::queue<VideoWorkItem> videoQueue_;
    bool waitingForKeyframe_ = false;
    int64_t lastKeyframeReqMs_ = 0;

    std::mutex ackMutex_;
    std::condition_variable ackCv_;
    std::map<std::string, std::pair<bool, std::string>> fileAcks_;
};

} // namespace landesk
