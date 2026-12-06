#include "mdns_browser.h"

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <winsock2.h>
#include <ws2tcpip.h>
#include <iphlpapi.h>

#include <algorithm>
#include <cctype>
#include <chrono>
#include <cstring>

namespace landesk {

namespace {

int64_t nowMs() {
    using namespace std::chrono;
    return duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
}

std::string toLower(std::string s) {
    for (char& c : s) {
        c = static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    }
    return s;
}

bool readDnsName(const uint8_t* pkt, size_t len, size_t& offset, std::string& outName) {
    outName.clear();
    size_t pos = offset;
    bool jumped = false;
    int hops = 0;

    while (pos < len && hops < 24) {
        uint8_t l = pkt[pos];
        if (l == 0) {
            if (!jumped) offset = pos + 1;
            return true;
        }
        if ((l & 0xC0) == 0xC0) {
            if (pos + 1 >= len) return false;
            uint16_t ptr = static_cast<uint16_t>(((l & 0x3F) << 8) | pkt[pos + 1]);
            if (ptr >= len) return false;
            if (!jumped) offset = pos + 2;
            jumped = true;
            pos = ptr;
            ++hops;
            continue;
        }
        if ((l & 0xC0) != 0) return false;
        ++pos;
        if (pos + l > len) return false;
        if (!outName.empty()) outName.push_back('.');
        outName.append(reinterpret_cast<const char*>(pkt + pos), l);
        pos += l;
    }
    return false;
}

uint16_t rdU16(const uint8_t* p) {
    return static_cast<uint16_t>((static_cast<uint16_t>(p[0]) << 8) | p[1]);
}

std::vector<uint8_t> buildPtrQueryPacket(const char* serviceType) {
    std::vector<uint8_t> pkt(12, 0);
    // QDCOUNT = 1
    pkt[4] = 0;
    pkt[5] = 1;

    // Encode QNAME labels
    const char* p = serviceType;
    while (*p) {
        const char* dot = std::strchr(p, '.');
        size_t segLen = dot ? static_cast<size_t>(dot - p) : std::strlen(p);
        if (segLen > 0 && segLen < 64) {
            pkt.push_back(static_cast<uint8_t>(segLen));
            pkt.insert(pkt.end(), reinterpret_cast<const uint8_t*>(p), reinterpret_cast<const uint8_t*>(p + segLen));
        }
        if (!dot) break;
        p = dot + 1;
    }
    pkt.push_back(0);
    // QTYPE = PTR (12), QCLASS = IN (1)
    pkt.push_back(0); pkt.push_back(12);
    pkt.push_back(0); pkt.push_back(1);
    return pkt;
}

std::string trimInstanceName(const std::string& fqdn) {
    const std::string suffix = "._landesk._tcp.local";
    std::string low = toLower(fqdn);
    auto pos = low.rfind(suffix);
    if (pos != std::string::npos) {
        return fqdn.substr(0, pos);
    }
    return fqdn;
}

} // namespace

MdnsBrowser::~MdnsBrowser() {
    stop();
}

void MdnsBrowser::start() {
    if (running_.exchange(true)) return;
    queryNow_.store(true);
    worker_ = std::thread(&MdnsBrowser::runLoop, this);
}

void MdnsBrowser::stop() {
    if (!running_.exchange(false)) return;
    if (worker_.joinable()) {
        worker_.join();
    }
}

void MdnsBrowser::refreshNow() {
    queryNow_.store(true);
}

void MdnsBrowser::sendPtrQuery(uintptr_t sockVal) {
    SOCKET s = static_cast<SOCKET>(sockVal);
    auto pkt = buildPtrQueryPacket("_landesk._tcp.local");
    sockaddr_in dst{};
    dst.sin_family = AF_INET;
    dst.sin_port = htons(5353);
    inet_pton(AF_INET, "224.0.0.251", &dst.sin_addr);
    sendto(s, reinterpret_cast<const char*>(pkt.data()), static_cast<int>(pkt.size()), 0,
           reinterpret_cast<const sockaddr*>(&dst), sizeof(dst));
}

void MdnsBrowser::parsePacket(const uint8_t* data, size_t len) {
    if (len < 12) return;
    uint16_t flags = rdU16(data + 2);
    if ((flags & 0x8000) == 0) return; // Responses only

    uint16_t qdCount = rdU16(data + 4);
    uint16_t anCount = rdU16(data + 6);
    uint16_t nsCount = rdU16(data + 8);
    uint16_t arCount = rdU16(data + 10);

    size_t off = 12;
    for (uint16_t i = 0; i < qdCount; ++i) {
        std::string qname;
        if (!readDnsName(data, len, off, qname) || off + 4 > len) return;
        off += 4;
    }

    bool changed = false;
    int64_t ts = nowMs();
    uint32_t totalRRs = static_cast<uint32_t>(anCount) + nsCount + arCount;

    std::lock_guard<std::mutex> lk(mutex_);

    for (uint32_t i = 0; i < totalRRs; ++i) {
        std::string rrName;
        if (!readDnsName(data, len, off, rrName)) break;
        if (off + 10 > len) break;
        uint16_t rtype = rdU16(data + off);
        uint16_t rdlen = rdU16(data + off + 8);
        off += 10;
        if (off + rdlen > len) break;

        size_t rdataStart = off;
        std::string lowName = toLower(rrName);

        if (rtype == 12 /* PTR */ && lowName == "_landesk._tcp.local") {
            size_t ptrOff = rdataStart;
            std::string target;
            if (readDnsName(data, len, ptrOff, target) && !target.empty()) {
                std::string key = toLower(target);
                auto& entry = services_[key];
                std::string label = trimInstanceName(target);
                if (entry.serviceName != label) {
                    entry.serviceName = label;
                    changed = true;
                }
                entry.lastSeenMs = ts;
            }
        } else if (rtype == 33 /* SRV */ && lowName.find("._landesk._tcp.local") != std::string::npos) {
            if (rdlen >= 6) {
                uint16_t port = rdU16(data + rdataStart + 4);
                size_t tgtOff = rdataStart + 6;
                std::string hostTarget;
                if (readDnsName(data, len, tgtOff, hostTarget)) {
                    std::string key = toLower(rrName);
                    auto& entry = services_[key];
                    if (entry.serviceName.empty()) {
                        entry.serviceName = trimInstanceName(rrName);
                    }
                    std::string lowHost = toLower(hostTarget);
                    if (entry.hostTarget != hostTarget || entry.port != port) {
                        entry.hostTarget = hostTarget;
                        entry.port = port;
                        changed = true;
                    }
                    if (hostToIp_.count(lowHost) && entry.ipAddress != hostToIp_[lowHost]) {
                        entry.ipAddress = hostToIp_[lowHost];
                        changed = true;
                    }
                    entry.lastSeenMs = ts;
                }
            }
        } else if (rtype == 1 /* A */ && rdlen == 4) {
            char ipBuf[INET_ADDRSTRLEN]{};
            inet_ntop(AF_INET, data + rdataStart, ipBuf, sizeof(ipBuf));
            std::string ip(ipBuf);
            hostToIp_[lowName] = ip;
            for (auto& kv : services_) {
                if (toLower(kv.second.hostTarget) == lowName && kv.second.ipAddress != ip) {
                    kv.second.ipAddress = ip;
                    kv.second.lastSeenMs = ts;
                    changed = true;
                }
            }
        }

        off += rdlen;
    }

    if (changed && onHostsUpdated) {
        std::vector<DiscoveredMac> list;
        for (const auto& kv : services_) {
            if (!kv.second.hostTarget.empty() || !kv.second.ipAddress.empty()) {
                list.push_back(kv.second);
            }
        }
        std::sort(list.begin(), list.end(), [](const DiscoveredMac& a, const DiscoveredMac& b) {
            return a.serviceName < b.serviceName;
        });
        onHostsUpdated(list);
    }
}

void MdnsBrowser::runLoop() {
    WSADATA wsa{};
    WSAStartup(MAKEWORD(2, 2), &wsa);

    SOCKET sock = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);
    if (sock == INVALID_SOCKET) return;

    int reuse = 1;
    setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&reuse), sizeof(reuse));

    sockaddr_in bindAddr{};
    bindAddr.sin_family = AF_INET;
    bindAddr.sin_addr.s_addr = htonl(INADDR_ANY);
    bindAddr.sin_port = htons(5353);
    if (::bind(sock, reinterpret_cast<const sockaddr*>(&bindAddr), sizeof(bindAddr)) != 0) {
        // Fallback ephemeral port if 5353 is exclusively bound by another daemon
        bindAddr.sin_port = 0;
        ::bind(sock, reinterpret_cast<const sockaddr*>(&bindAddr), sizeof(bindAddr));
    }

    // Join multicast group 224.0.0.251 on default + active IPv4 adapters
    ip_mreq mreq{};
    inet_pton(AF_INET, "224.0.0.251", &mreq.imr_multiaddr);
    mreq.imr_interface.s_addr = htonl(INADDR_ANY);
    setsockopt(sock, IPPROTO_IP, IP_ADD_MEMBERSHIP, reinterpret_cast<const char*>(&mreq), sizeof(mreq));

    ULONG bufLen = 16384;
    std::vector<uint8_t> adaptBuf(bufLen);
    if (GetAdaptersAddresses(AF_INET, 0, nullptr, reinterpret_cast<IP_ADAPTER_ADDRESSES*>(adaptBuf.data()), &bufLen) == NO_ERROR) {
        for (auto* ad = reinterpret_cast<IP_ADAPTER_ADDRESSES*>(adaptBuf.data()); ad != nullptr; ad = ad->Next) {
            if (ad->OperStatus != IfOperStatusUp) continue;
            for (auto* ua = ad->FirstUnicastAddress; ua != nullptr; ua = ua->Next) {
                if (ua->Address.lpSockaddr && ua->Address.lpSockaddr->sa_family == AF_INET) {
                    auto* sin = reinterpret_cast<sockaddr_in*>(ua->Address.lpSockaddr);
                    ip_mreq m{};
                    m.imr_multiaddr = mreq.imr_multiaddr;
                    m.imr_interface = sin->sin_addr;
                    setsockopt(sock, IPPROTO_IP, IP_ADD_MEMBERSHIP, reinterpret_cast<const char*>(&m), sizeof(m));
                }
            }
        }
    }

    DWORD rcvTimeout = 250;
    setsockopt(sock, SOL_SOCKET, SO_RCVTIMEO, reinterpret_cast<const char*>(&rcvTimeout), sizeof(rcvTimeout));

    int64_t lastQueryMs = 0;
    uint8_t rx[8192];

    while (running_.load()) {
        int64_t now = nowMs();
        if (queryNow_.exchange(false) || (now - lastQueryMs >= 4000)) {
            sendPtrQuery(static_cast<uintptr_t>(sock));
            lastQueryMs = now;
        }

        sockaddr_in from{};
        int fromLen = sizeof(from);
        int n = recvfrom(sock, reinterpret_cast<char*>(rx), sizeof(rx), 0,
                         reinterpret_cast<sockaddr*>(&from), &fromLen);
        if (n > 0) {
            parsePacket(rx, static_cast<size_t>(n));
        }
    }

    closesocket(sock);
}

} // namespace landesk
