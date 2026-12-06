#include "config_store.h"
#include "protocol_core.h"

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <windows.h>
#include <shlobj.h>
#include <bcrypt.h>

#include <cstdio>

namespace landesk {

namespace {

std::wstring getConfigDirW() {
    wchar_t appData[MAX_PATH]{};
    if (SUCCEEDED(SHGetFolderPathW(nullptr, CSIDL_APPDATA, nullptr, SHGFP_TYPE_CURRENT, appData))) {
        std::wstring dir = std::wstring(appData) + L"\\LanDesk";
        CreateDirectoryW(dir.c_str(), nullptr);
        return dir;
    }
    return L".";
}

std::wstring getConfigPathW() {
    return getConfigDirW() + L"\\config.json";
}

std::string generateUuid() {
    uint8_t b[16]{};
    if (BCryptGenRandom(nullptr, b, sizeof(b), BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
        DWORD t = GetTickCount();
        for (int i = 0; i < 16; ++i) b[i] = static_cast<uint8_t>((t >> (i % 4) * 8) ^ (i * 37));
    }
    b[6] = (b[6] & 0x0F) | 0x40;
    b[8] = (b[8] & 0x3F) | 0x80;
    char out[40];
    std::snprintf(
        out, sizeof(out),
        "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7],
        b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
    );
    return std::string(out);
}

} // namespace

ClientConfig ConfigStore::load() {
    ClientConfig cfg;
    std::wstring path = getConfigPathW();
    FILE* fp = nullptr;
    if (_wfopen_s(&fp, path.c_str(), L"rb") == 0 && fp) {
        std::string text;
        char buf[4096];
        while (true) {
            size_t n = std::fread(buf, 1, sizeof(buf), fp);
            if (n > 0) text.append(buf, n);
            if (n < sizeof(buf)) break;
        }
        std::fclose(fp);

        JsonValue root;
        if (JsonValue::parse(text, root) && root.isObject()) {
            cfg.clientId = root.getString("clientId", "");
            cfg.lastHost = root.getString("lastHost", "");
            cfg.lastPort = static_cast<uint16_t>(root.getInt("lastPort", 47890));
            cfg.bitrateMbps = static_cast<int>(root.getInt("bitrateMbps", 20));
            cfg.fps = static_cast<int>(root.getInt("fps", 60));
            cfg.audioEnabled = root.getBool("audioEnabled", true);
            cfg.swapCtrlCmd = root.getBool("swapCtrlCmd", true);
            cfg.trustThisDevice = root.getBool("trustThisDevice", true);
            if (const auto* toks = root.get("trustTokens"); toks && toks->isObject()) {
                for (const auto& kv : toks->objVal) {
                    if (kv.second.isString() && !kv.second.strVal.empty()) {
                        cfg.trustTokens[kv.first] = kv.second.strVal;
                    }
                }
            }
        }
    }
    if (cfg.clientId.empty()) {
        cfg.clientId = generateUuid();
        save(cfg);
    }
    return cfg;
}

void ConfigStore::save(const ClientConfig& cfg) {
    std::map<std::string, JsonValue> obj;
    obj["clientId"] = JsonValue::makeString(cfg.clientId);
    obj["lastHost"] = JsonValue::makeString(cfg.lastHost);
    obj["lastPort"] = JsonValue::makeNumber(cfg.lastPort);
    obj["bitrateMbps"] = JsonValue::makeNumber(cfg.bitrateMbps);
    obj["fps"] = JsonValue::makeNumber(cfg.fps);
    obj["audioEnabled"] = JsonValue::makeBool(cfg.audioEnabled);
    obj["swapCtrlCmd"] = JsonValue::makeBool(cfg.swapCtrlCmd);
    obj["trustThisDevice"] = JsonValue::makeBool(cfg.trustThisDevice);

    std::map<std::string, JsonValue> toks;
    for (const auto& kv : cfg.trustTokens) {
        toks[kv.first] = JsonValue::makeString(kv.second);
    }
    obj["trustTokens"] = JsonValue::makeObject(std::move(toks));

    std::string json = JsonValue::makeObject(std::move(obj)).dump();
    std::wstring path = getConfigPathW();
    FILE* fp = nullptr;
    if (_wfopen_s(&fp, path.c_str(), L"wb") == 0 && fp) {
        std::fwrite(json.data(), 1, json.size(), fp);
        std::fclose(fp);
    }
}

} // namespace landesk
