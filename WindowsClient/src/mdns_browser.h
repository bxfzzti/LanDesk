#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace landesk {

struct DiscoveredMac {
    std::string serviceName;
    std::string hostTarget;
    std::string ipAddress;
    uint16_t port = 47890;
    int64_t lastSeenMs = 0;

    std::string displayLabel() const {
        if (!ipAddress.empty()) {
            return serviceName + " (" + ipAddress + ":" + std::to_string(port) + ")";
        }
        return serviceName + " (" + hostTarget + ":" + std::to_string(port) + ")";
    }

    std::string connectHost() const {
        return !ipAddress.empty() ? ipAddress : hostTarget;
    }
};

class MdnsBrowser {
public:
    using HostsCallback = std::function<void(const std::vector<DiscoveredMac>&)>;

    MdnsBrowser() = default;
    ~MdnsBrowser();

    MdnsBrowser(const MdnsBrowser&) = delete;
    MdnsBrowser& operator=(const MdnsBrowser&) = delete;

    HostsCallback onHostsUpdated;

    void start();
    void stop();
    void refreshNow();

private:
    void runLoop();
    void sendPtrQuery(uintptr_t sock);
    void parsePacket(const uint8_t* data, size_t len);

    std::atomic<bool> running_{ false };
    std::atomic<bool> queryNow_{ false };
    std::thread worker_;
    std::mutex mutex_;
    std::map<std::string, DiscoveredMac> services_;
    std::map<std::string, std::string> hostToIp_;
};

} // namespace landesk
