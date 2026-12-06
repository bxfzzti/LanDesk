#pragma once

#include <cstdint>
#include <cstddef>
#include <map>
#include <string>
#include <vector>

#include "../../Shared/LanDeskProtocol.h"

namespace landesk {

// Minimal dependency-free UTF-8 JSON DOM
struct JsonValue {
    enum class Type { Null, Bool, Number, String, Array, Object };

    Type type = Type::Null;
    bool boolVal = false;
    double numVal = 0.0;
    std::string strVal;
    std::vector<JsonValue> arrVal;
    std::map<std::string, JsonValue> objVal;

    static JsonValue makeNull() { return JsonValue{}; }
    static JsonValue makeBool(bool b) {
        JsonValue v; v.type = Type::Bool; v.boolVal = b; return v;
    }
    static JsonValue makeNumber(double n) {
        JsonValue v; v.type = Type::Number; v.numVal = n; return v;
    }
    static JsonValue makeString(std::string s) {
        JsonValue v; v.type = Type::String; v.strVal = std::move(s); return v;
    }
    static JsonValue makeArray(std::vector<JsonValue> a = {}) {
        JsonValue v; v.type = Type::Array; v.arrVal = std::move(a); return v;
    }
    static JsonValue makeObject(std::map<std::string, JsonValue> o = {}) {
        JsonValue v; v.type = Type::Object; v.objVal = std::move(o); return v;
    }

    bool isNull() const { return type == Type::Null; }
    bool isBool() const { return type == Type::Bool; }
    bool isNumber() const { return type == Type::Number; }
    bool isString() const { return type == Type::String; }
    bool isArray() const { return type == Type::Array; }
    bool isObject() const { return type == Type::Object; }

    const JsonValue* get(const std::string& key) const {
        if (type != Type::Object) return nullptr;
        auto it = objVal.find(key);
        return (it != objVal.end()) ? &it->second : nullptr;
    }

    bool getBool(const std::string& key, bool def = false) const {
        const auto* v = get(key);
        return (v && v->isBool()) ? v->boolVal : def;
    }

    int64_t getInt(const std::string& key, int64_t def = 0) const {
        const auto* v = get(key);
        return (v && v->isNumber()) ? static_cast<int64_t>(v->numVal) : def;
    }

    double getDouble(const std::string& key, double def = 0.0) const {
        const auto* v = get(key);
        return (v && v->isNumber()) ? v->numVal : def;
    }

    std::string getString(const std::string& key, const std::string& def = "") const {
        const auto* v = get(key);
        return (v && v->isString()) ? v->strVal : def;
    }

    std::string dump() const;
    static bool parse(const std::string& input, JsonValue& out);
};

struct DisplayInfo {
    uint32_t id = 0;
    std::string name;
    int width = 0;
    int height = 0;
    bool isMain = false;
};

struct WelcomeInfo {
    bool ok = false;
    bool pendingApproval = false;
    bool virtualDisplayActive = false;
    bool showRemoteCursor = true;
    bool accessibilityGranted = true;
    bool tlsEncrypted = false;
    std::string hostName;
    std::string error;
    std::string trustToken;
    int screenWidth = 0;
    int screenHeight = 0;
    double scaleFactor = 1.0;
    int fps = 60;
    int bitrateMbps = 20;
    uint32_t activeDisplayId = 0;
    std::vector<DisplayInfo> displays;
};

WelcomeInfo parseWelcomeJson(const std::string& jsonText);

// H.264 AVCC (Host VideoEncoder format) -> Annex-B (Media Foundation input)
bool parseVideoConfig(const uint8_t* data, size_t len, std::vector<uint8_t>& outSps, std::vector<uint8_t>& outPps);

std::vector<uint8_t> convertAvccFrameToAnnexB(
    const uint8_t* data,
    size_t len,
    bool isKeyframe,
    const std::vector<uint8_t>& sps,
    const std::vector<uint8_t>& pps,
    bool forceSpsPps = false
);

// macOS CGEventFlags constants matching Host/InputInjector.swift
constexpr uint64_t MAC_FLAG_ALPHA_SHIFT  = 0x00010000ULL;
constexpr uint64_t MAC_FLAG_SHIFT        = 0x00020000ULL;
constexpr uint64_t MAC_FLAG_CONTROL      = 0x00040000ULL;
constexpr uint64_t MAC_FLAG_ALTERNATE    = 0x00080000ULL;
constexpr uint64_t MAC_FLAG_COMMAND      = 0x00100000ULL;
constexpr uint64_t MAC_FLAG_SECONDARY_FN = 0x00800000ULL;

// Maps Windows Virtual-Key (VK_*) + extended flag to macOS CGKeyCode (returns 0xFFFF if unmapped)
uint16_t mapWinVkToMacKeyCode(uint32_t vk, uint32_t scanCode, bool isExtended, bool swapCtrlCmd);
bool isWindowsModifierVk(uint32_t vk);
uint64_t buildMacModifierMask(bool shift, bool ctrl, bool alt, bool win, bool caps, bool swapCtrlCmd);

} // namespace landesk
