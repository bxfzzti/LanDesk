#include "tls_client.h"

#include <chrono>
#include <cstdio>
#include <cstring>
#include <vector>

#ifdef _WIN32
#  ifndef WIN32_LEAN_AND_MEAN
#    define WIN32_LEAN_AND_MEAN
#  endif
#  ifndef NOMINMAX
#    define NOMINMAX
#  endif
#  include <winsock2.h>
#  include <ws2tcpip.h>
#  include <windows.h>
   using socket_t = SOCKET;
   constexpr socket_t kInvalidSocket = INVALID_SOCKET;
#else
#  include <arpa/inet.h>
#  include <errno.h>
#  include <fcntl.h>
#  include <netdb.h>
#  include <netinet/in.h>
#  include <netinet/tcp.h>
#  include <sys/select.h>
#  include <sys/socket.h>
#  include <sys/types.h>
#  include <unistd.h>
   using socket_t = int;
   constexpr socket_t kInvalidSocket = -1;
#endif

#include <mbedtls/ctr_drbg.h>
#include <mbedtls/entropy.h>
#include <mbedtls/error.h>
#include <mbedtls/sha256.h>
#include <mbedtls/ssl.h>
#include <mbedtls/version.h>

namespace landesk {

namespace {

int64_t steadyMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

uint64_t steadyNs() {
    using namespace std::chrono;
    return static_cast<uint64_t>(duration_cast<nanoseconds>(steady_clock::now().time_since_epoch()).count());
}

void ensureSocketsInit() {
#ifdef _WIN32
    static bool inited = []() {
        WSADATA wsa{};
        WSAStartup(MAKEWORD(2, 2), &wsa);
        return true;
    }();
    (void)inited;
#endif
}

void closeSock(socket_t s) {
    if (s == kInvalidSocket) return;
#ifdef _WIN32
    closesocket(s);
#else
    close(s);
#endif
}

bool setNonBlocking(socket_t s, bool nb) {
#ifdef _WIN32
    u_long mode = nb ? 1 : 0;
    return ioctlsocket(s, FIONBIO, &mode) == 0;
#else
    int flags = fcntl(s, F_GETFL, 0);
    if (flags < 0) return false;
    if (nb) flags |= O_NONBLOCK;
    else flags &= ~O_NONBLOCK;
    return fcntl(s, F_SETFL, flags) == 0;
#endif
}

int lastSockErr() {
#ifdef _WIN32
    return WSAGetLastError();
#else
    return errno;
#endif
}

bool isWouldBlock(int err) {
#ifdef _WIN32
    return err == WSAEWOULDBLOCK || err == WSAEINPROGRESS;
#else
    return err == EWOULDBLOCK || err == EAGAIN || err == EINPROGRESS;
#endif
}

void setSocketTimeouts(socket_t s, int recvMs, int sendMs) {
#ifdef _WIN32
    DWORD r = static_cast<DWORD>(recvMs);
    DWORD w = static_cast<DWORD>(sendMs);
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&r), sizeof(r));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, reinterpret_cast<const char*>(&w), sizeof(w));
#else
    struct timeval rtv{ recvMs / 1000, (recvMs % 1000) * 1000 };
    struct timeval wtv{ sendMs / 1000, (sendMs % 1000) * 1000 };
    setsockopt(s, SOL_SOCKET, SO_RCVTIMEO, &rtv, sizeof(rtv));
    setsockopt(s, SOL_SOCKET, SO_SNDTIMEO, &wtv, sizeof(wtv));
#endif
}

socket_t connectTcpWithTimeout(const std::string& host, uint16_t port, int timeoutMs, std::string& outErr) {
    ensureSocketsInit();
    struct addrinfo hints{};
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;

    char portStr[16];
    std::snprintf(portStr, sizeof(portStr), "%u", static_cast<unsigned>(port));

    struct addrinfo* res = nullptr;
    int gai = getaddrinfo(host.c_str(), portStr, &hints, &res);
    if (gai != 0 || !res) {
        outErr = "无法解析主机地址：" + host;
        return kInvalidSocket;
    }

    socket_t sock = kInvalidSocket;
    int lastErr = 0;

    for (struct addrinfo* rp = res; rp != nullptr; rp = rp->ai_next) {
        socket_t s = socket(rp->ai_family, rp->ai_socktype, rp->ai_protocol);
        if (s == kInvalidSocket) continue;

        int one = 1;
        setsockopt(s, IPPROTO_TCP, TCP_NODELAY, reinterpret_cast<const char*>(&one), sizeof(one));
        setsockopt(s, SOL_SOCKET, SO_KEEPALIVE, reinterpret_cast<const char*>(&one), sizeof(one));
        int rcvBuf = 4 * 1024 * 1024;
        setsockopt(s, SOL_SOCKET, SO_RCVBUF, reinterpret_cast<const char*>(&rcvBuf), sizeof(rcvBuf));

        setNonBlocking(s, true);
        int rc = ::connect(s, rp->ai_addr, static_cast<int>(rp->ai_addrlen));
        if (rc == 0) {
            setNonBlocking(s, false);
            sock = s;
            break;
        }
        int err = lastSockErr();
        if (!isWouldBlock(err)) {
            lastErr = err;
            closeSock(s);
            continue;
        }

        fd_set wfds;
        FD_ZERO(&wfds);
        FD_SET(s, &wfds);
        struct timeval tv{};
        tv.tv_sec = timeoutMs / 1000;
        tv.tv_usec = (timeoutMs % 1000) * 1000;
#ifdef _WIN32
        int sel = select(0, nullptr, &wfds, nullptr, &tv);
#else
        int sel = select(s + 1, nullptr, &wfds, nullptr, &tv);
#endif
        if (sel > 0) {
            int soErr = 0;
#ifdef _WIN32
            int soLen = sizeof(soErr);
            getsockopt(s, SOL_SOCKET, SO_ERROR, reinterpret_cast<char*>(&soErr), &soLen);
#else
            socklen_t soLen = sizeof(soErr);
            getsockopt(s, SOL_SOCKET, SO_ERROR, &soErr, &soLen);
#endif
            if (soErr == 0) {
                setNonBlocking(s, false);
                sock = s;
                break;
            }
            lastErr = soErr;
        } else {
            lastErr = err;
        }
        closeSock(s);
    }

    freeaddrinfo(res);
    if (sock == kInvalidSocket) {
        outErr = "TCP 连接失败（请确认被控端 Mac 已开启 LanDeskHost 且处于同一网络，code " + std::to_string(lastErr) + "）";
    }
    return sock;
}

int bioSend(void* ctx, const unsigned char* buf, size_t len) {
    socket_t s = *reinterpret_cast<socket_t*>(ctx);
    if (s == kInvalidSocket) return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
#ifdef _WIN32
    int n = ::send(s, reinterpret_cast<const char*>(buf), static_cast<int>(len), 0);
#else
    ssize_t n = ::send(s, buf, len, 0);
#endif
    if (n >= 0) return static_cast<int>(n);
    int err = lastSockErr();
    if (isWouldBlock(err)) return MBEDTLS_ERR_SSL_WANT_WRITE;
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

int bioRecv(void* ctx, unsigned char* buf, size_t len) {
    socket_t s = *reinterpret_cast<socket_t*>(ctx);
    if (s == kInvalidSocket) return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
#ifdef _WIN32
    int n = ::recv(s, reinterpret_cast<char*>(buf), static_cast<int>(len), 0);
#else
    ssize_t n = ::recv(s, buf, len, 0);
#endif
    if (n > 0) return static_cast<int>(n);
    if (n == 0) return MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY;
    int err = lastSockErr();
#ifdef _WIN32
    if (err == WSAETIMEDOUT || isWouldBlock(err)) return MBEDTLS_ERR_SSL_WANT_READ;
#else
    if (err == EAGAIN || err == EWOULDBLOCK || err == EINTR) return MBEDTLS_ERR_SSL_WANT_READ;
#endif
    return MBEDTLS_ERR_SSL_INTERNAL_ERROR;
}

std::string mbedErrStr(int code) {
    char buf[128];
    mbedtls_strerror(code, buf, sizeof(buf));
    return std::string(buf);
}

std::string baseNameFromPath(const std::string& utf8Path) {
    size_t pos = utf8Path.find_last_of("/\\");
    if (pos == std::string::npos) return utf8Path.empty() ? "file.bin" : utf8Path;
    std::string sub = utf8Path.substr(pos + 1);
    return sub.empty() ? "file.bin" : sub;
}

FILE* openFileReadUtf8(const std::string& utf8Path, uint64_t& outSize) {
#ifdef _WIN32
    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8Path.c_str(), -1, nullptr, 0);
    if (wlen <= 0) return nullptr;
    std::wstring wpath(static_cast<size_t>(wlen), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, utf8Path.c_str(), -1, wpath.data(), wlen);
    FILE* fp = nullptr;
    if (_wfopen_s(&fp, wpath.c_str(), L"rb") != 0 || !fp) return nullptr;
    _fseeki64(fp, 0, SEEK_END);
    __int64 sz = _ftelli64(fp);
    _fseeki64(fp, 0, SEEK_SET);
    outSize = (sz > 0) ? static_cast<uint64_t>(sz) : 0;
    return fp;
#else
    FILE* fp = std::fopen(utf8Path.c_str(), "rb");
    if (!fp) return nullptr;
    std::fseek(fp, 0, SEEK_END);
    long sz = std::ftell(fp);
    std::fseek(fp, 0, SEEK_SET);
    outSize = (sz > 0) ? static_cast<uint64_t>(sz) : 0;
    return fp;
#endif
}

} // namespace

struct TLSClient::Impl {
    socket_t sock = kInvalidSocket;
    mbedtls_ssl_context ssl{};
    mbedtls_ssl_config conf{};
    mbedtls_entropy_context entropy{};
    mbedtls_ctr_drbg_context ctr_drbg{};
    bool sslInited = false;
};

TLSClient::TLSClient() {
    impl_ = new Impl();
}

TLSClient::~TLSClient() {
    disconnect();
    delete impl_;
    impl_ = nullptr;
}

std::string TLSClient::sha256Hex(const uint8_t* data, size_t len) {
    uint8_t digest[32]{};
    mbedtls_sha256(data, len, digest, 0);
    static const char* kHex = "0123456789abcdef";
    std::string out(64, '0');
    for (int i = 0; i < 32; ++i) {
        out[i * 2] = kHex[(digest[i] >> 4) & 0xF];
        out[i * 2 + 1] = kHex[digest[i] & 0xF];
    }
    return out;
}

std::string TLSClient::localHostName() {
    ensureSocketsInit();
#ifdef _WIN32
    wchar_t buf[256]{};
    DWORD len = 256;
    if (GetComputerNameW(buf, &len)) {
        int u8Len = WideCharToMultiByte(CP_UTF8, 0, buf, static_cast<int>(len), nullptr, 0, nullptr, nullptr);
        if (u8Len > 0) {
            std::string s(static_cast<size_t>(u8Len), '\0');
            WideCharToMultiByte(CP_UTF8, 0, buf, static_cast<int>(len), s.data(), u8Len, nullptr, nullptr);
            return s;
        }
    }
    return "Windows-PC";
#else
    char buf[256]{};
    if (gethostname(buf, sizeof(buf) - 1) == 0 && buf[0] != '\0') {
        return std::string(buf);
    }
    return "UnixClient";
#endif
}

void TLSClient::cleanupSocketAndSsl() {
    std::lock_guard<std::mutex> lk(writeMutex_);
    if (impl_->sslInited) {
        mbedtls_ssl_free(&impl_->ssl);
        mbedtls_ssl_config_free(&impl_->conf);
        mbedtls_ctr_drbg_free(&impl_->ctr_drbg);
        mbedtls_entropy_free(&impl_->entropy);
        impl_->sslInited = false;
    }
    if (impl_->sock != kInvalidSocket) {
        closeSock(impl_->sock);
        impl_->sock = kInvalidSocket;
    }
}

bool TLSClient::connect(const ConnectOptions& opts, std::string& outError) {
    disconnect();

    stopRequested_.store(false);
    connected_.store(false);
    authenticated_.store(false);
    pendingApproval_.store(false);

    std::string tcpErr;
    socket_t sock = connectTcpWithTimeout(opts.host, opts.port, 6000, tcpErr);
    if (sock == kInvalidSocket) {
        outError = tcpErr;
        return false;
    }
    setSocketTimeouts(sock, 250, 5000);

    impl_->sock = sock;
    mbedtls_ssl_init(&impl_->ssl);
    mbedtls_ssl_config_init(&impl_->conf);
    mbedtls_entropy_init(&impl_->entropy);
    mbedtls_ctr_drbg_init(&impl_->ctr_drbg);
    impl_->sslInited = true;

    const char* pers = "landesk-win-client";
    int rc = mbedtls_ctr_drbg_seed(
        &impl_->ctr_drbg, mbedtls_entropy_func, &impl_->entropy,
        reinterpret_cast<const unsigned char*>(pers), std::strlen(pers)
    );
    if (rc != 0) {
        outError = "TLS 随机数初始化失败: " + mbedErrStr(rc);
        cleanupSocketAndSsl();
        return false;
    }

    rc = mbedtls_ssl_config_defaults(
        &impl_->conf,
        MBEDTLS_SSL_IS_CLIENT,
        MBEDTLS_SSL_TRANSPORT_STREAM,
        MBEDTLS_SSL_PRESET_DEFAULT
    );
    if (rc != 0) {
        outError = "TLS 配置失败: " + mbedErrStr(rc);
        cleanupSocketAndSsl();
        return false;
    }

    mbedtls_ssl_conf_min_tls_version(&impl_->conf, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_max_tls_version(&impl_->conf, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_authmode(&impl_->conf, MBEDTLS_SSL_VERIFY_NONE);
    mbedtls_ssl_conf_rng(&impl_->conf, mbedtls_ctr_drbg_random, &impl_->ctr_drbg);

    static const int kSuites[] = { MBEDTLS_TLS_PSK_WITH_AES_128_GCM_SHA256, 0 };
    mbedtls_ssl_conf_ciphersuites(&impl_->conf, kSuites);

    rc = mbedtls_ssl_conf_psk(
        &impl_->conf,
        reinterpret_cast<const unsigned char*>(LD_TLS_PSK_SECRET),
        std::strlen(LD_TLS_PSK_SECRET),
        reinterpret_cast<const unsigned char*>(LD_TLS_PSK_IDENTITY),
        std::strlen(LD_TLS_PSK_IDENTITY)
    );
    if (rc != 0) {
        outError = "TLS PSK 配置失败: " + mbedErrStr(rc);
        cleanupSocketAndSsl();
        return false;
    }

    rc = mbedtls_ssl_setup(&impl_->ssl, &impl_->conf);
    if (rc != 0) {
        outError = "TLS 会话创建失败: " + mbedErrStr(rc);
        cleanupSocketAndSsl();
        return false;
    }

    mbedtls_ssl_set_bio(&impl_->ssl, &impl_->sock, bioSend, bioRecv, nullptr);

    int64_t deadline = steadyMs() + 6000;
    while (!stopRequested_.load()) {
        rc = mbedtls_ssl_handshake(&impl_->ssl);
        if (rc == 0) break;
        if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) {
            if (steadyMs() > deadline) {
                outError = "TLS 1.2 握手超时";
                cleanupSocketAndSsl();
                return false;
            }
            continue;
        }
        outError = "TLS 1.2 握手失败: " + mbedErrStr(rc);
        cleanupSocketAndSsl();
        return false;
    }

    connected_.store(true);

    // Clear queue
    {
        std::lock_guard<std::mutex> vk(videoMutex_);
        std::queue<VideoWorkItem> empty;
        std::swap(videoQueue_, empty);
        waitingForKeyframe_ = false;
        lastKeyframeReqMs_ = 0;
    }

    videoThread_ = std::thread(&TLSClient::videoLoop, this);
    netThread_ = std::thread(&TLSClient::runLoops, this, opts);
    pingThread_ = std::thread(&TLSClient::pingLoop, this);
    return true;
}

void TLSClient::disconnect(const std::string& reason) {
    bool wasConnected = connected_.load();
    stopRequested_.store(true);
    {
        std::lock_guard<std::mutex> vk(videoMutex_);
        videoCv_.notify_all();
    }
    {
        std::lock_guard<std::mutex> ak(ackMutex_);
        ackCv_.notify_all();
    }

    // Close socket to immediately unblock recv if needed
    if (impl_ && impl_->sock != kInvalidSocket) {
        socket_t s = impl_->sock;
        impl_->sock = kInvalidSocket;
        closeSock(s);
    }

    if (netThread_.joinable() && netThread_.get_id() != std::this_thread::get_id()) {
        netThread_.join();
    }
    if (pingThread_.joinable() && pingThread_.get_id() != std::this_thread::get_id()) {
        pingThread_.join();
    }
    if (videoThread_.joinable() && videoThread_.get_id() != std::this_thread::get_id()) {
        videoThread_.join();
    }

    cleanupSocketAndSsl();
    connected_.store(false);
    authenticated_.store(false);
    pendingApproval_.store(false);

    if (wasConnected && !reason.empty() && onDisconnected) {
        onDisconnected(reason);
    }
}

int TLSClient::queuedVideoFrames() const {
    std::lock_guard<std::mutex> vk(const_cast<std::mutex&>(videoMutex_));
    return static_cast<int>(videoQueue_.size());
}

bool TLSClient::sendPacket(uint8_t type, uint8_t flags, const uint8_t* payload, size_t len, uint32_t tsMs) {
    if (!connected_.load() || stopRequested_.load()) return false;
    std::vector<uint8_t> pkt(LD_HEADER_SIZE + len);
    ld_write_header(pkt.data(), type, flags, static_cast<uint32_t>(len), tsMs);
    if (len > 0 && payload) {
        std::memcpy(pkt.data() + LD_HEADER_SIZE, payload, len);
    }

    std::lock_guard<std::mutex> lk(writeMutex_);
    if (!impl_->sslInited || impl_->sock == kInvalidSocket) return false;

    size_t sent = 0;
    while (sent < pkt.size() && !stopRequested_.load()) {
        int rc = mbedtls_ssl_write(&impl_->ssl, pkt.data() + sent, pkt.size() - sent);
        if (rc > 0) {
            sent += static_cast<size_t>(rc);
        } else if (rc == MBEDTLS_ERR_SSL_WANT_WRITE || rc == MBEDTLS_ERR_SSL_WANT_READ) {
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        } else {
            return false;
        }
    }
    return sent == pkt.size();
}

bool TLSClient::sendPacketVec(uint8_t type, uint8_t flags, const std::vector<uint8_t>& payload, uint32_t tsMs) {
    return sendPacket(type, flags, payload.empty() ? nullptr : payload.data(), payload.size(), tsMs);
}

void TLSClient::runLoops(ConnectOptions opts) {
    // Send LDMsgHello
    std::map<std::string, JsonValue> hello;
    hello["pin"] = JsonValue::makeString(opts.pin);
    hello["clientId"] = JsonValue::makeString(opts.clientId);
    hello["clientName"] = JsonValue::makeString(opts.clientName.empty() ? localHostName() : opts.clientName);
    hello["trustThisDevice"] = JsonValue::makeBool(opts.trustThisDevice);
    hello["bitrateMbps"] = JsonValue::makeNumber(opts.bitrateMbps);
    hello["fps"] = JsonValue::makeNumber(opts.fps);
    hello["audioEnabled"] = JsonValue::makeBool(opts.audioEnabled);
    if (!opts.trustToken.empty()) {
        hello["trustToken"] = JsonValue::makeString(opts.trustToken);
    }
    if (opts.clientPixelWidth > 0 && opts.clientPixelHeight > 0) {
        hello["clientPixelWidth"] = JsonValue::makeNumber(opts.clientPixelWidth);
        hello["clientPixelHeight"] = JsonValue::makeNumber(opts.clientPixelHeight);
    }
    std::string helloStr = JsonValue::makeObject(std::move(hello)).dump();
    sendPacket(LDMsgHello, 0, reinterpret_cast<const uint8_t*>(helloStr.data()), helloStr.size(), 0);

    int64_t authDeadline = steadyMs() + 6000;
    std::vector<uint8_t> rxBuf;
    rxBuf.reserve(512 * 1024);
    size_t rxOffset = 0;
    uint8_t tmp[65536];
    std::string disconnectReason;

    while (!stopRequested_.load()) {
        if (!authenticated_.load()) {
            int64_t deadline = pendingApproval_.load() ? (authDeadline + 29000) : authDeadline;
            if (steadyMs() > deadline) {
                disconnectReason = "认证超时：请确认被控端 Mac 已点击允许或核对配对码";
                break;
            }
        }

        int rc = mbedtls_ssl_read(&impl_->ssl, tmp, sizeof(tmp));
        if (rc > 0) {
            rxBuf.insert(rxBuf.end(), tmp, tmp + rc);
            while (rxBuf.size() - rxOffset >= LD_HEADER_SIZE) {
                LDFrameHeader hdr{};
                if (!ld_read_header(rxBuf.data() + rxOffset, &hdr)) {
                    disconnectReason = "协议头校验失败";
                    stopRequested_.store(true);
                    break;
                }
                size_t totalLen = LD_HEADER_SIZE + hdr.length;
                if (rxBuf.size() - rxOffset < totalLen) {
                    break;
                }
                std::vector<uint8_t> payload;
                if (hdr.length > 0) {
                    payload.assign(
                        rxBuf.data() + rxOffset + LD_HEADER_SIZE,
                        rxBuf.data() + rxOffset + totalLen
                    );
                }
                rxOffset += totalLen;
                handlePacket(hdr, payload);
            }
            if (rxOffset == rxBuf.size()) {
                rxBuf.clear();
                rxOffset = 0;
            } else if (rxOffset >= 131072) {
                rxBuf.erase(rxBuf.begin(), rxBuf.begin() + static_cast<ptrdiff_t>(rxOffset));
                rxOffset = 0;
            }
        } else if (rc == MBEDTLS_ERR_SSL_WANT_READ || rc == MBEDTLS_ERR_SSL_WANT_WRITE) {
            continue;
        } else if (rc == MBEDTLS_ERR_SSL_PEER_CLOSE_NOTIFY || rc == 0) {
            disconnectReason = "对端已关闭连接";
            break;
        } else {
            if (!stopRequested_.load()) {
                disconnectReason = "网络连接中断 (" + mbedErrStr(rc) + ")";
            }
            break;
        }
    }

    bool hadStop = stopRequested_.exchange(true);
    connected_.store(false);
    authenticated_.store(false);
    {
        std::lock_guard<std::mutex> vk(videoMutex_);
        videoCv_.notify_all();
    }
    {
        std::lock_guard<std::mutex> ak(ackMutex_);
        ackCv_.notify_all();
    }
    if (!hadStop && !disconnectReason.empty() && onDisconnected) {
        onDisconnected(disconnectReason);
    }
}

void TLSClient::pingLoop() {
    while (!stopRequested_.load()) {
        if (authenticated_.load()) {
            uint64_t now = steadyNs();
            uint8_t buf[8];
            ld_put_u64(buf, now);
            sendPacket(LDMsgPing, 0, buf, sizeof(buf), 0);
        }
        for (int i = 0; i < 10 && !stopRequested_.load(); ++i) {
            std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
    }
}

void TLSClient::videoLoop() {
    while (true) {
        VideoWorkItem item;
        {
            std::unique_lock<std::mutex> lk(videoMutex_);
            videoCv_.wait(lk, [&]() {
                return stopRequested_.load() || !videoQueue_.empty();
            });
            if (stopRequested_.load() && videoQueue_.empty()) break;
            if (videoQueue_.empty()) continue;
            item = std::move(videoQueue_.front());
            videoQueue_.pop();
        }
        if (item.type == VideoItemType::Config) {
            if (onVideoConfig) onVideoConfig(item.data);
        } else {
            if (onVideoFrame) onVideoFrame(item.data, item.isKey, item.tsMs);
        }
    }
}

void TLSClient::handlePacket(const LDFrameHeader& hdr, const std::vector<uint8_t>& payload) {
    switch (static_cast<LDMsgType>(hdr.type)) {
        case LDMsgWelcome: {
            std::string jsonStr(reinterpret_cast<const char*>(payload.data()), payload.size());
            WelcomeInfo info = parseWelcomeJson(jsonStr);
            if (info.pendingApproval) {
                pendingApproval_.store(true);
                if (onWelcome) onWelcome(info);
                break;
            }
            authenticated_.store(info.ok);
            if (onWelcome) onWelcome(info);
            break;
        }
        case LDMsgVideoConfig: {
            std::lock_guard<std::mutex> lk(videoMutex_);
            VideoWorkItem item;
            item.type = VideoItemType::Config;
            item.data = payload;
            videoQueue_.push(std::move(item));
            videoCv_.notify_one();
            break;
        }
        case LDMsgVideoFrame: {
            bool isKey = (hdr.flags & 1) != 0;
            bool needKey = false;
            {
                std::lock_guard<std::mutex> lk(videoMutex_);
                if (isKey) {
                    waitingForKeyframe_ = false;
                } else if (waitingForKeyframe_ || videoQueue_.size() >= 3) {
                    waitingForKeyframe_ = true;
                    int64_t now = steadyMs();
                    if (now - lastKeyframeReqMs_ > 400) {
                        lastKeyframeReqMs_ = now;
                        needKey = true;
                    }
                    break;
                }
                VideoWorkItem item;
                item.type = VideoItemType::Frame;
                item.data = payload;
                item.isKey = isKey;
                item.tsMs = hdr.timestampMs;
                videoQueue_.push(std::move(item));
                videoCv_.notify_one();
            }
            if (needKey) {
                requestKeyframe();
            }
            break;
        }
        case LDMsgAudioPCM:
            if (onAudioPCM) onAudioPCM(payload, hdr.timestampMs);
            break;
        case LDMsgClipboard:
            if (payload.size() >= 2 && onClipboard) {
                uint8_t kind = payload[0];
                std::vector<uint8_t> content(payload.begin() + 1, payload.end());
                onClipboard(kind, content);
            }
            break;
        case LDMsgPong:
            if (payload.size() >= 8 && onRttUpdated) {
                uint64_t sent = ld_get_u64(payload.data());
                uint64_t now = steadyNs();
                if (now >= sent) {
                    double ms = static_cast<double>(now - sent) / 1e6;
                    onRttUpdated(ms);
                }
            }
            break;
        case LDMsgFileAck: {
            std::string jsonStr(reinterpret_cast<const char*>(payload.data()), payload.size());
            JsonValue root;
            if (JsonValue::parse(jsonStr, root) && root.isObject()) {
                std::string id = root.getString("id", "");
                bool ok = root.getBool("ok", false);
                std::string msg = ok
                    ? root.getString("savedName", "已保存")
                    : root.getString("error", "传输失败");
                std::lock_guard<std::mutex> ak(ackMutex_);
                fileAcks_[id] = { ok, msg };
                ackCv_.notify_all();
            }
            break;
        }
        default:
            break;
    }
}

bool TLSClient::sendMouse(const LDMousePayload& mouse) {
    if (!authenticated_.load()) return false;
    uint8_t buf[LD_MOUSE_PAYLOAD_SIZE];
    ld_write_mouse(buf, &mouse);
    return sendPacket(LDMsgMouseEvent, 0, buf, sizeof(buf), 0);
}

bool TLSClient::sendKey(const LDKeyPayload& key) {
    if (!authenticated_.load()) return false;
    uint8_t buf[LD_KEY_PAYLOAD_SIZE];
    ld_write_key(buf, &key);
    return sendPacket(LDMsgKeyEvent, 0, buf, sizeof(buf), 0);
}

bool TLSClient::sendClipboard(uint8_t kind, const std::vector<uint8_t>& content) {
    if (!authenticated_.load() || content.empty()) return false;
    std::vector<uint8_t> payload(1 + content.size());
    payload[0] = kind;
    std::memcpy(payload.data() + 1, content.data(), content.size());
    return sendPacketVec(LDMsgClipboard, 0, payload, 0);
}

bool TLSClient::sendControlJson(const JsonValue& obj) {
    if (!authenticated_.load()) return false;
    std::string s = obj.dump();
    return sendPacket(LDMsgControl, 0, reinterpret_cast<const uint8_t*>(s.data()), s.size(), 0);
}

bool TLSClient::requestKeyframe() {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("requestKeyframe");
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::setQuality(int bitrateMbps, int fps) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("setQuality");
    m["bitrateMbps"] = JsonValue::makeNumber(bitrateMbps);
    m["fps"] = JsonValue::makeNumber(fps);
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::setAudioEnabled(bool enabled) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("setAudio");
    m["enabled"] = JsonValue::makeBool(enabled);
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::setVirtualDisplayEnabled(bool enabled) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("setVirtualDisplay");
    m["enabled"] = JsonValue::makeBool(enabled);
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::setRemoteCursorEnabled(bool enabled) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("setRemoteCursor");
    m["enabled"] = JsonValue::makeBool(enabled);
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::setResolutionMaxWidth(int maxWidth) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("setResolution");
    m["maxWidth"] = JsonValue::makeNumber(maxWidth);
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::selectDisplay(uint32_t displayId) {
    std::map<std::string, JsonValue> m;
    m["cmd"] = JsonValue::makeString("selectDisplay");
    m["displayId"] = JsonValue::makeNumber(static_cast<double>(displayId));
    return sendControlJson(JsonValue::makeObject(std::move(m)));
}

bool TLSClient::sendFile(
    const std::string& utf8Path,
    const std::function<void(uint64_t sent, uint64_t total)>& onProgress,
    std::string& outMessage
) {
    if (!authenticated_.load()) {
        outMessage = "尚未连接认证";
        return false;
    }

    uint64_t totalSize = 0;
    FILE* fp = openFileReadUtf8(utf8Path, totalSize);
    if (!fp) {
        outMessage = "无法打开文件: " + utf8Path;
        return false;
    }

    // Stream once to calculate SHA-256 without loading huge files into RAM
    mbedtls_sha256_context shaCtx;
    mbedtls_sha256_init(&shaCtx);
    mbedtls_sha256_starts(&shaCtx, 0);

    std::vector<uint8_t> buf(65536);
    while (true) {
        size_t n = std::fread(buf.data(), 1, buf.size(), fp);
        if (n > 0) {
            mbedtls_sha256_update(&shaCtx, buf.data(), n);
        }
        if (n < buf.size()) break;
    }
    uint8_t digest[32]{};
    mbedtls_sha256_finish(&shaCtx, digest);
    mbedtls_sha256_free(&shaCtx);

    static const char* kHex = "0123456789abcdef";
    std::string shaHex(64, '0');
    for (int i = 0; i < 32; ++i) {
        shaHex[i * 2] = kHex[(digest[i] >> 4) & 0xF];
        shaHex[i * 2 + 1] = kHex[digest[i] & 0xF];
    }

#ifdef _WIN32
    _fseeki64(fp, 0, SEEK_SET);
#else
    std::fseek(fp, 0, SEEK_SET);
#endif

    char idBuf[40];
    std::snprintf(idBuf, sizeof(idBuf), "w%llx", static_cast<unsigned long long>(steadyNs()));
    std::string transferId(idBuf);
    std::string name = baseNameFromPath(utf8Path);

    // 1. LDMsgFileBegin
    {
        std::map<std::string, JsonValue> beginObj;
        beginObj["id"] = JsonValue::makeString(transferId);
        beginObj["name"] = JsonValue::makeString(name);
        beginObj["size"] = JsonValue::makeNumber(static_cast<double>(totalSize));
        beginObj["sha256"] = JsonValue::makeString(shaHex);
        std::string s = JsonValue::makeObject(std::move(beginObj)).dump();
        if (!sendPacket(LDMsgFileBegin, 0, reinterpret_cast<const uint8_t*>(s.data()), s.size(), 0)) {
            std::fclose(fp);
            outMessage = "发送文件头失败";
            return false;
        }
    }

    // 2. LDMsgFileChunk ([1B idLen][idBytes][chunk])
    std::vector<uint8_t> chunkPacket;
    chunkPacket.reserve(1 + transferId.size() + 65536);
    uint64_t sentBytes = 0;
    while (!stopRequested_.load()) {
        size_t n = std::fread(buf.data(), 1, buf.size(), fp);
        if (n == 0) break;
        chunkPacket.resize(1 + transferId.size() + n);
        chunkPacket[0] = static_cast<uint8_t>(transferId.size());
        std::memcpy(chunkPacket.data() + 1, transferId.data(), transferId.size());
        std::memcpy(chunkPacket.data() + 1 + transferId.size(), buf.data(), n);
        if (!sendPacketVec(LDMsgFileChunk, 0, chunkPacket, 0)) {
            std::fclose(fp);
            outMessage = "文件分片发送失败";
            return false;
        }
        sentBytes += n;
        if (onProgress) onProgress(sentBytes, totalSize);
    }
    std::fclose(fp);

    // 3. LDMsgFileEnd
    {
        std::map<std::string, JsonValue> endObj;
        endObj["id"] = JsonValue::makeString(transferId);
        std::string s = JsonValue::makeObject(std::move(endObj)).dump();
        if (!sendPacket(LDMsgFileEnd, 0, reinterpret_cast<const uint8_t*>(s.data()), s.size(), 0)) {
            outMessage = "发送结束包失败";
            return false;
        }
    }

    // 4. Wait for LDMsgFileAck
    std::unique_lock<std::mutex> ak(ackMutex_);
    bool got = ackCv_.wait_for(ak, std::chrono::seconds(20), [&]() {
        return stopRequested_.load() || fileAcks_.count(transferId) > 0;
    });
    if (!got || fileAcks_.count(transferId) == 0) {
        outMessage = "等待被控端确认超时";
        return false;
    }
    auto res = fileAcks_[transferId];
    fileAcks_.erase(transferId);
    outMessage = res.second;
    return res.first;
}

bool TLSClient::runLoopbackPskTest(std::string& outDetails) {
    ensureSocketsInit();
    socket_t listenSock = socket(AF_INET, SOCK_STREAM, IPPROTO_TCP);
    if (listenSock == kInvalidSocket) {
        outDetails = "socket() failed";
        return false;
    }
    int one = 1;
    setsockopt(listenSock, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&one), sizeof(one));

    sockaddr_in addr{};
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (::bind(listenSock, reinterpret_cast<sockaddr*>(&addr), sizeof(addr)) != 0 ||
        ::listen(listenSock, 1) != 0) {
        closeSock(listenSock);
        outDetails = "bind/listen failed";
        return false;
    }
#ifdef _WIN32
    int alen = sizeof(addr);
#else
    socklen_t alen = sizeof(addr);
#endif
    getsockname(listenSock, reinterpret_cast<sockaddr*>(&addr), &alen);
    uint16_t port = ntohs(addr.sin_port);

    std::string srvErr;
    bool srvOk = false;
    std::string echoed;

    std::thread srvThread([&]() {
        socket_t cli = ::accept(listenSock, nullptr, nullptr);
        closeSock(listenSock);
        if (cli == kInvalidSocket) { srvErr = "accept failed"; return; }
        setSocketTimeouts(cli, 3000, 3000);

        mbedtls_ssl_context ssl{};
        mbedtls_ssl_config conf{};
        mbedtls_entropy_context ent{};
        mbedtls_ctr_drbg_context drbg{};
        mbedtls_ssl_init(&ssl);
        mbedtls_ssl_config_init(&conf);
        mbedtls_entropy_init(&ent);
        mbedtls_ctr_drbg_init(&drbg);

        mbedtls_ctr_drbg_seed(&drbg, mbedtls_entropy_func, &ent, reinterpret_cast<const unsigned char*>("srv"), 3);
        mbedtls_ssl_config_defaults(&conf, MBEDTLS_SSL_IS_SERVER, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
        mbedtls_ssl_conf_min_tls_version(&conf, MBEDTLS_SSL_VERSION_TLS1_2);
        mbedtls_ssl_conf_max_tls_version(&conf, MBEDTLS_SSL_VERSION_TLS1_2);
        mbedtls_ssl_conf_rng(&conf, mbedtls_ctr_drbg_random, &drbg);
        static const int kSuites[] = { MBEDTLS_TLS_PSK_WITH_AES_128_GCM_SHA256, 0 };
        mbedtls_ssl_conf_ciphersuites(&conf, kSuites);
        mbedtls_ssl_conf_psk(
            &conf,
            reinterpret_cast<const unsigned char*>(LD_TLS_PSK_SECRET), std::strlen(LD_TLS_PSK_SECRET),
            reinterpret_cast<const unsigned char*>(LD_TLS_PSK_IDENTITY), std::strlen(LD_TLS_PSK_IDENTITY)
        );
        mbedtls_ssl_setup(&ssl, &conf);
        mbedtls_ssl_set_bio(&ssl, &cli, bioSend, bioRecv, nullptr);

        int rc = 0;
        while ((rc = mbedtls_ssl_handshake(&ssl)) != 0) {
            if (rc != MBEDTLS_ERR_SSL_WANT_READ && rc != MBEDTLS_ERR_SSL_WANT_WRITE) {
                srvErr = "server handshake failed: " + mbedErrStr(rc);
                break;
            }
        }
        if (rc == 0) {
            uint8_t buf[64]{};
            int n = mbedtls_ssl_read(&ssl, buf, sizeof(buf));
            if (n > 0) {
                echoed.assign(reinterpret_cast<const char*>(buf), static_cast<size_t>(n));
                mbedtls_ssl_write(&ssl, buf, static_cast<size_t>(n));
                srvOk = true;
            }
        }
        mbedtls_ssl_free(&ssl);
        mbedtls_ssl_config_free(&conf);
        mbedtls_ctr_drbg_free(&drbg);
        mbedtls_entropy_free(&ent);
        closeSock(cli);
    });

    std::string cliErr;
    socket_t cliSock = connectTcpWithTimeout("127.0.0.1", port, 3000, cliErr);
    if (cliSock == kInvalidSocket) {
        srvThread.join();
        outDetails = cliErr;
        return false;
    }
    setSocketTimeouts(cliSock, 3000, 3000);

    mbedtls_ssl_context ssl{};
    mbedtls_ssl_config conf{};
    mbedtls_entropy_context ent{};
    mbedtls_ctr_drbg_context drbg{};
    mbedtls_ssl_init(&ssl);
    mbedtls_ssl_config_init(&conf);
    mbedtls_entropy_init(&ent);
    mbedtls_ctr_drbg_init(&drbg);

    mbedtls_ctr_drbg_seed(&drbg, mbedtls_entropy_func, &ent, reinterpret_cast<const unsigned char*>("cli"), 3);
    mbedtls_ssl_config_defaults(&conf, MBEDTLS_SSL_IS_CLIENT, MBEDTLS_SSL_TRANSPORT_STREAM, MBEDTLS_SSL_PRESET_DEFAULT);
    mbedtls_ssl_conf_min_tls_version(&conf, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_max_tls_version(&conf, MBEDTLS_SSL_VERSION_TLS1_2);
    mbedtls_ssl_conf_authmode(&conf, MBEDTLS_SSL_VERIFY_NONE);
    mbedtls_ssl_conf_rng(&conf, mbedtls_ctr_drbg_random, &drbg);
    static const int kSuites[] = { MBEDTLS_TLS_PSK_WITH_AES_128_GCM_SHA256, 0 };
    mbedtls_ssl_conf_ciphersuites(&conf, kSuites);
    mbedtls_ssl_conf_psk(
        &conf,
        reinterpret_cast<const unsigned char*>(LD_TLS_PSK_SECRET), std::strlen(LD_TLS_PSK_SECRET),
        reinterpret_cast<const unsigned char*>(LD_TLS_PSK_IDENTITY), std::strlen(LD_TLS_PSK_IDENTITY)
    );
    mbedtls_ssl_setup(&ssl, &conf);
    mbedtls_ssl_set_bio(&ssl, &cliSock, bioSend, bioRecv, nullptr);

    bool cliOk = false;
    int rc = 0;
    while ((rc = mbedtls_ssl_handshake(&ssl)) != 0) {
        if (rc != MBEDTLS_ERR_SSL_WANT_READ && rc != MBEDTLS_ERR_SSL_WANT_WRITE) {
            outDetails = "client handshake failed: " + mbedErrStr(rc);
            break;
        }
    }
    std::string cipherName;
    if (rc == 0) {
        cipherName = mbedtls_ssl_get_ciphersuite(&ssl);
        const char* msg = "LANDESK_TLS_PSK_OK";
        mbedtls_ssl_write(&ssl, reinterpret_cast<const unsigned char*>(msg), std::strlen(msg));
        uint8_t rx[64]{};
        int n = mbedtls_ssl_read(&ssl, rx, sizeof(rx));
        if (n == static_cast<int>(std::strlen(msg)) && std::memcmp(rx, msg, static_cast<size_t>(n)) == 0) {
            cliOk = true;
        } else {
            outDetails = "echo mismatch";
        }
    }
    mbedtls_ssl_free(&ssl);
    mbedtls_ssl_config_free(&conf);
    mbedtls_ctr_drbg_free(&drbg);
    mbedtls_entropy_free(&ent);
    closeSock(cliSock);
    srvThread.join();

    if (cliOk && srvOk) {
        outDetails = "cipher=" + cipherName + " mbedtls=" + MBEDTLS_VERSION_STRING;
        return true;
    }
    if (outDetails.empty()) outDetails = srvErr;
    return false;
}

} // namespace landesk
