#pragma once

#include <cstdint>
#include <map>
#include <string>

namespace landesk {

struct ClientConfig {
    std::string clientId;
    std::string lastHost;
    uint16_t lastPort = 47890;
    int bitrateMbps = 20;
    int fps = 60;
    bool audioEnabled = true;
    bool swapCtrlCmd = true;
    bool trustThisDevice = true;
    std::map<std::string, std::string> trustTokens;

    std::string trustTokenFor(const std::string& hostKey) const {
        auto it = trustTokens.find(hostKey);
        return (it != trustTokens.end()) ? it->second : "";
    }
};

class ConfigStore {
public:
    static ClientConfig load();
    static void save(const ClientConfig& cfg);
};

} // namespace landesk
