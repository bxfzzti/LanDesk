#include "protocol_core.h"

#include <cctype>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <iomanip>
#include <sstream>

namespace landesk {

namespace {

void appendEscapedString(std::string& out, const std::string& s) {
    out.push_back('"');
    for (unsigned char c : s) {
        switch (c) {
            case '"':  out += "\\\""; break;
            case '\\': out += "\\\\"; break;
            case '\b': out += "\\b"; break;
            case '\f': out += "\\f"; break;
            case '\n': out += "\\n"; break;
            case '\r': out += "\\r"; break;
            case '\t': out += "\\t"; break;
            default:
                if (c < 0x20) {
                    char buf[8];
                    std::snprintf(buf, sizeof(buf), "\\u%04x", static_cast<unsigned>(c));
                    out += buf;
                } else {
                    out.push_back(static_cast<char>(c));
                }
                break;
        }
    }
    out.push_back('"');
}

void dumpRecursive(std::string& out, const JsonValue& v) {
    switch (v.type) {
        case JsonValue::Type::Null:
            out += "null";
            break;
        case JsonValue::Type::Bool:
            out += (v.boolVal ? "true" : "false");
            break;
        case JsonValue::Type::Number: {
            if (!std::isfinite(v.numVal)) {
                out += "0";
            } else if (std::floor(v.numVal) == v.numVal && std::fabs(v.numVal) < 9e15) {
                char buf[32];
                std::snprintf(buf, sizeof(buf), "%lld", static_cast<long long>(v.numVal));
                out += buf;
            } else {
                std::ostringstream oss;
                oss << std::setprecision(12) << v.numVal;
                out += oss.str();
            }
            break;
        }
        case JsonValue::Type::String:
            appendEscapedString(out, v.strVal);
            break;
        case JsonValue::Type::Array:
            out.push_back('[');
            for (size_t i = 0; i < v.arrVal.size(); ++i) {
                if (i > 0) out.push_back(',');
                dumpRecursive(out, v.arrVal[i]);
            }
            out.push_back(']');
            break;
        case JsonValue::Type::Object:
            out.push_back('{');
            bool first = true;
            for (const auto& kv : v.objVal) {
                if (!first) out.push_back(',');
                first = false;
                appendEscapedString(out, kv.first);
                out.push_back(':');
                dumpRecursive(out, kv.second);
            }
            out.push_back('}');
            break;
    }
}

void appendUtf8Codepoint(std::string& out, uint32_t cp) {
    if (cp <= 0x7F) {
        out.push_back(static_cast<char>(cp));
    } else if (cp <= 0x7FF) {
        out.push_back(static_cast<char>(0xC0 | ((cp >> 6) & 0x1F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0xFFFF) {
        out.push_back(static_cast<char>(0xE0 | ((cp >> 12) & 0x0F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    } else if (cp <= 0x10FFFF) {
        out.push_back(static_cast<char>(0xF0 | ((cp >> 18) & 0x07)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 12) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | ((cp >> 6) & 0x3F)));
        out.push_back(static_cast<char>(0x80 | (cp & 0x3F)));
    }
}

class JsonParser {
public:
    explicit JsonParser(const std::string& src) : s_(src), pos_(0) {}

    bool parseRoot(JsonValue& out) {
        skipWs();
        if (!parseValue(out)) return false;
        skipWs();
        return pos_ == s_.size();
    }

private:
    const std::string& s_;
    size_t pos_;

    void skipWs() {
        while (pos_ < s_.size() && (s_[pos_] == ' ' || s_[pos_] == '\t' || s_[pos_] == '\r' || s_[pos_] == '\n')) {
            ++pos_;
        }
    }

    bool parseHex4(uint32_t& out) {
        if (pos_ + 4 > s_.size()) return false;
        uint32_t v = 0;
        for (int i = 0; i < 4; ++i) {
            char c = s_[pos_++];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= static_cast<uint32_t>(c - '0');
            else if (c >= 'a' && c <= 'f') v |= static_cast<uint32_t>(10 + c - 'a');
            else if (c >= 'A' && c <= 'F') v |= static_cast<uint32_t>(10 + c - 'A');
            else return false;
        }
        out = v;
        return true;
    }

    bool parseString(std::string& out) {
        if (pos_ >= s_.size() || s_[pos_] != '"') return false;
        ++pos_;
        out.clear();
        while (pos_ < s_.size()) {
            char c = s_[pos_++];
            if (c == '"') return true;
            if (c == '\\') {
                if (pos_ >= s_.size()) return false;
                char esc = s_[pos_++];
                switch (esc) {
                    case '"': out.push_back('"'); break;
                    case '\\': out.push_back('\\'); break;
                    case '/': out.push_back('/'); break;
                    case 'b': out.push_back('\b'); break;
                    case 'f': out.push_back('\f'); break;
                    case 'n': out.push_back('\n'); break;
                    case 'r': out.push_back('\r'); break;
                    case 't': out.push_back('\t'); break;
                    case 'u': {
                        uint32_t cp = 0;
                        if (!parseHex4(cp)) return false;
                        if (cp >= 0xD800 && cp <= 0xDBFF && pos_ + 2 <= s_.size() && s_[pos_] == '\\' && s_[pos_ + 1] == 'u') {
                            pos_ += 2;
                            uint32_t low = 0;
                            if (!parseHex4(low)) return false;
                            if (low >= 0xDC00 && low <= 0xDFFF) {
                                cp = 0x10000 + (((cp - 0xD800) << 10) | (low - 0xDC00));
                            }
                        }
                        appendUtf8Codepoint(out, cp);
                        break;
                    }
                    default:
                        return false;
                }
            } else {
                out.push_back(c);
            }
        }
        return false;
    }

    bool parseNumber(JsonValue& out) {
        size_t start = pos_;
        if (s_[pos_] == '-') ++pos_;
        if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) return false;
        while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        if (pos_ < s_.size() && s_[pos_] == '.') {
            ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) return false;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        if (pos_ < s_.size() && (s_[pos_] == 'e' || s_[pos_] == 'E')) {
            ++pos_;
            if (pos_ < s_.size() && (s_[pos_] == '+' || s_[pos_] == '-')) ++pos_;
            if (pos_ >= s_.size() || !std::isdigit(static_cast<unsigned char>(s_[pos_]))) return false;
            while (pos_ < s_.size() && std::isdigit(static_cast<unsigned char>(s_[pos_]))) ++pos_;
        }
        try {
            out = JsonValue::makeNumber(std::stod(s_.substr(start, pos_ - start)));
            return true;
        } catch (...) {
            return false;
        }
    }

    bool parseArray(JsonValue& out) {
        ++pos_; // '['
        out = JsonValue::makeArray();
        skipWs();
        if (pos_ < s_.size() && s_[pos_] == ']') { ++pos_; return true; }
        while (pos_ < s_.size()) {
            JsonValue elem;
            skipWs();
            if (!parseValue(elem)) return false;
            out.arrVal.push_back(std::move(elem));
            skipWs();
            if (pos_ >= s_.size()) return false;
            if (s_[pos_] == ']') { ++pos_; return true; }
            if (s_[pos_] != ',') return false;
            ++pos_;
        }
        return false;
    }

    bool parseObject(JsonValue& out) {
        ++pos_; // '{'
        out = JsonValue::makeObject();
        skipWs();
        if (pos_ < s_.size() && s_[pos_] == '}') { ++pos_; return true; }
        while (pos_ < s_.size()) {
            skipWs();
            std::string key;
            if (!parseString(key)) return false;
            skipWs();
            if (pos_ >= s_.size() || s_[pos_] != ':') return false;
            ++pos_;
            skipWs();
            JsonValue val;
            if (!parseValue(val)) return false;
            out.objVal[std::move(key)] = std::move(val);
            skipWs();
            if (pos_ >= s_.size()) return false;
            if (s_[pos_] == '}') { ++pos_; return true; }
            if (s_[pos_] != ',') return false;
            ++pos_;
        }
        return false;
    }

    bool parseValue(JsonValue& out) {
        if (pos_ >= s_.size()) return false;
        char c = s_[pos_];
        if (c == '"') {
            std::string str;
            if (!parseString(str)) return false;
            out = JsonValue::makeString(std::move(str));
            return true;
        }
        if (c == '{') return parseObject(out);
        if (c == '[') return parseArray(out);
        if (c == 't' && s_.compare(pos_, 4, "true") == 0) {
            pos_ += 4;
            out = JsonValue::makeBool(true);
            return true;
        }
        if (c == 'f' && s_.compare(pos_, 5, "false") == 0) {
            pos_ += 5;
            out = JsonValue::makeBool(false);
            return true;
        }
        if (c == 'n' && s_.compare(pos_, 4, "null") == 0) {
            pos_ += 4;
            out = JsonValue::makeNull();
            return true;
        }
        if (c == '-' || std::isdigit(static_cast<unsigned char>(c))) {
            return parseNumber(out);
        }
        return false;
    }
};

} // namespace

std::string JsonValue::dump() const {
    std::string out;
    out.reserve(128);
    dumpRecursive(out, *this);
    return out;
}

bool JsonValue::parse(const std::string& input, JsonValue& out) {
    JsonParser p(input);
    return p.parseRoot(out);
}

WelcomeInfo parseWelcomeJson(const std::string& jsonText) {
    WelcomeInfo info;
    JsonValue root;
    if (!JsonValue::parse(jsonText, root) || !root.isObject()) {
        return info;
    }
    info.ok = root.getBool("ok", false);
    info.pendingApproval = root.getBool("pendingApproval", false);
    info.virtualDisplayActive = root.getBool("virtualDisplayActive", false);
    info.showRemoteCursor = root.getBool("showRemoteCursor", true);
    info.accessibilityGranted = root.getBool("accessibilityGranted", true);
    info.tlsEncrypted = root.getBool("tlsEncrypted", false);
    info.hostName = root.getString("hostName", "");
    info.error = root.getString("error", "");
    info.trustToken = root.getString("trustToken", "");
    info.screenWidth = static_cast<int>(root.getInt("screenWidth", 0));
    info.screenHeight = static_cast<int>(root.getInt("screenHeight", 0));
    info.scaleFactor = root.getDouble("scaleFactor", 1.0);
    info.fps = static_cast<int>(root.getInt("fps", 60));
    info.bitrateMbps = static_cast<int>(root.getInt("bitrateMbps", 20));
    info.activeDisplayId = static_cast<uint32_t>(root.getInt("activeDisplayId", 0));

    if (const auto* dispArr = root.get("displays"); dispArr && dispArr->isArray()) {
        for (const auto& item : dispArr->arrVal) {
            if (!item.isObject()) continue;
            DisplayInfo d;
            d.id = static_cast<uint32_t>(item.getInt("id", 0));
            d.name = item.getString("name", "");
            d.width = static_cast<int>(item.getInt("width", 0));
            d.height = static_cast<int>(item.getInt("height", 0));
            d.isMain = item.getBool("isMain", false);
            info.displays.push_back(std::move(d));
        }
    }
    return info;
}

bool parseVideoConfig(const uint8_t* data, size_t len, std::vector<uint8_t>& outSps, std::vector<uint8_t>& outPps) {
    if (!data || len < 6) return false;
    uint16_t spsLen = ld_get_u16(data);
    if (spsLen == 0 || 2u + spsLen + 2u > len) return false;
    const uint8_t* spsPtr = data + 2;

    uint16_t ppsLen = ld_get_u16(data + 2 + spsLen);
    if (ppsLen == 0 || 4u + spsLen + ppsLen > len) return false;
    const uint8_t* ppsPtr = data + 4 + spsLen;

    outSps.assign(spsPtr, spsPtr + spsLen);
    outPps.assign(ppsPtr, ppsPtr + ppsLen);
    return true;
}

std::vector<uint8_t> convertAvccFrameToAnnexB(
    const uint8_t* data,
    size_t len,
    bool isKeyframe,
    const std::vector<uint8_t>& sps,
    const std::vector<uint8_t>& pps,
    bool forceSpsPps
) {
    static const uint8_t kStartCode[4] = { 0x00, 0x00, 0x00, 0x01 };
    std::vector<uint8_t> out;
    if (!data || len < 5) return out;

    // Check if NALUs already contain SPS/PPS inside the AVCC stream
    bool hasSps = false;
    bool hasPps = false;
    size_t scan = 0;
    while (scan + 4 <= len) {
        uint32_t naluLen = ld_get_u32(data + scan);
        scan += 4;
        if (naluLen == 0 || scan + naluLen > len) {
            return {};
        }
        uint8_t naluType = data[scan] & 0x1F;
        if (naluType == 7) hasSps = true;
        else if (naluType == 8) hasPps = true;
        scan += naluLen;
    }
    if (scan != len) {
        return {};
    }

    size_t extra = (isKeyframe || forceSpsPps) ? (8 + sps.size() + pps.size()) : 0;
    out.reserve(len + extra + 16);

    if ((isKeyframe || forceSpsPps) && (!hasSps || !hasPps) && !sps.empty() && !pps.empty()) {
        out.insert(out.end(), kStartCode, kStartCode + 4);
        out.insert(out.end(), sps.begin(), sps.end());
        out.insert(out.end(), kStartCode, kStartCode + 4);
        out.insert(out.end(), pps.begin(), pps.end());
    }

    size_t pos = 0;
    while (pos + 4 <= len) {
        uint32_t naluLen = ld_get_u32(data + pos);
        pos += 4;
        out.insert(out.end(), kStartCode, kStartCode + 4);
        out.insert(out.end(), data + pos, data + pos + naluLen);
        pos += naluLen;
    }
    return out;
}

bool isWindowsModifierVk(uint32_t vk) {
    switch (vk) {
        case 0x10: // VK_SHIFT
        case 0xA0: // VK_LSHIFT
        case 0xA1: // VK_RSHIFT
        case 0x11: // VK_CONTROL
        case 0xA2: // VK_LCONTROL
        case 0xA3: // VK_RCONTROL
        case 0x12: // VK_MENU (Alt)
        case 0xA4: // VK_LMENU
        case 0xA5: // VK_RMENU
        case 0x5B: // VK_LWIN
        case 0x5C: // VK_RWIN
        case 0x14: // VK_CAPITAL
            return true;
        default:
            return false;
    }
}

uint64_t buildMacModifierMask(bool shift, bool ctrl, bool alt, bool win, bool caps, bool swapCtrlCmd) {
    uint64_t flags = 0;
    if (caps)  flags |= MAC_FLAG_ALPHA_SHIFT;
    if (shift) flags |= MAC_FLAG_SHIFT;
    if (alt)   flags |= MAC_FLAG_ALTERNATE;
    if (swapCtrlCmd) {
        if (ctrl) flags |= MAC_FLAG_COMMAND;
        if (win)  flags |= MAC_FLAG_CONTROL;
    } else {
        if (ctrl) flags |= MAC_FLAG_CONTROL;
        if (win)  flags |= MAC_FLAG_COMMAND;
    }
    return flags;
}

uint16_t mapWinVkToMacKeyCode(uint32_t vk, uint32_t scanCode, bool isExtended, bool swapCtrlCmd) {
    (void)scanCode;
    // Handle modifier keys first (respecting swapCtrlCmd)
    switch (vk) {
        case 0x10: case 0xA0: return 0x38; // Shift / LShift
        case 0xA1: return 0x3C; // RShift
        case 0x12: case 0xA4: return 0x3A; // Option / LAlt
        case 0xA5: return 0x3D; // ROption
        case 0x14: return 0x39; // CapsLock
        case 0x11: case 0xA2: return swapCtrlCmd ? 0x37 : 0x3B; // LCtrl -> Command or Control
        case 0xA3:            return swapCtrlCmd ? 0x36 : 0x3E; // RCtrl -> RCommand or RControl
        case 0x5B:            return swapCtrlCmd ? 0x3B : 0x37; // LWin -> Control or Command
        case 0x5C:            return swapCtrlCmd ? 0x3E : 0x36; // RWin -> RControl or RCommand
        default: break;
    }

    // Enter vs Numpad Enter
    if (vk == 0x0D) {
        return isExtended ? 0x4C : 0x24;
    }

    switch (vk) {
        // Letters A-Z
        case 'A': return 0x00;
        case 'B': return 0x0B;
        case 'C': return 0x08;
        case 'D': return 0x02;
        case 'E': return 0x0E;
        case 'F': return 0x03;
        case 'G': return 0x05;
        case 'H': return 0x04;
        case 'I': return 0x22;
        case 'J': return 0x26;
        case 'K': return 0x28;
        case 'L': return 0x25;
        case 'M': return 0x2E;
        case 'N': return 0x2D;
        case 'O': return 0x1F;
        case 'P': return 0x23;
        case 'Q': return 0x0C;
        case 'R': return 0x0F;
        case 'S': return 0x01;
        case 'T': return 0x11;
        case 'U': return 0x20;
        case 'V': return 0x09;
        case 'W': return 0x0D;
        case 'X': return 0x07;
        case 'Y': return 0x10;
        case 'Z': return 0x06;

        // Top row digits 0-9
        case '0': return 0x1D;
        case '1': return 0x12;
        case '2': return 0x13;
        case '3': return 0x14;
        case '4': return 0x15;
        case '5': return 0x17;
        case '6': return 0x16;
        case '7': return 0x1A;
        case '8': return 0x1C;
        case '9': return 0x19;

        // OEM Punctuation (US QWERTY standard)
        case 0xBB: return 0x18; // VK_OEM_PLUS (=+)
        case 0xBD: return 0x1B; // VK_OEM_MINUS (-_)
        case 0xDB: return 0x21; // VK_OEM_4 ([{)
        case 0xDD: return 0x1E; // VK_OEM_6 (]})
        case 0xDC: return 0x2A; // VK_OEM_5 (\|)
        case 0xBA: return 0x29; // VK_OEM_1 (;:)
        case 0xDE: return 0x27; // VK_OEM_7 ('")
        case 0xBC: return 0x2B; // VK_OEM_COMMA (,<)
        case 0xBE: return 0x2F; // VK_OEM_PERIOD (.>)
        case 0xBF: return 0x2C; // VK_OEM_2 (/?)
        case 0xC0: return 0x32; // VK_OEM_3 (`~)

        // Control & Navigation
        case 0x08: return 0x33; // VK_BACK -> Mac Backspace/Delete
        case 0x09: return 0x30; // VK_TAB
        case 0x20: return 0x31; // VK_SPACE
        case 0x1B: return 0x35; // VK_ESCAPE
        case 0x2D: return 0x72; // VK_INSERT -> Help
        case 0x2E: return 0x75; // VK_DELETE -> ForwardDelete
        case 0x24: return 0x73; // VK_HOME
        case 0x23: return 0x77; // VK_END
        case 0x21: return 0x74; // VK_PRIOR (PageUp)
        case 0x22: return 0x79; // VK_NEXT (PageDown)
        case 0x25: return 0x7B; // VK_LEFT
        case 0x27: return 0x7C; // VK_RIGHT
        case 0x28: return 0x7D; // VK_DOWN
        case 0x26: return 0x7E; // VK_UP

        // Function Keys F1-F15
        case 0x70: return 0x7A; // F1
        case 0x71: return 0x78; // F2
        case 0x72: return 0x63; // F3
        case 0x73: return 0x76; // F4
        case 0x74: return 0x60; // F5
        case 0x75: return 0x61; // F6
        case 0x76: return 0x62; // F7
        case 0x77: return 0x64; // F8
        case 0x78: return 0x65; // F9
        case 0x79: return 0x6D; // F10
        case 0x7A: return 0x67; // F11
        case 0x7B: return 0x6F; // F12
        case 0x7C: return 0x69; // F13
        case 0x7D: return 0x6B; // F14
        case 0x7E: return 0x71; // F15

        // Numpad
        case 0x60: return 0x52; // Numpad 0
        case 0x61: return 0x53;
        case 0x62: return 0x54;
        case 0x63: return 0x55;
        case 0x64: return 0x56;
        case 0x65: return 0x57;
        case 0x66: return 0x58;
        case 0x67: return 0x59;
        case 0x68: return 0x5B;
        case 0x69: return 0x5C; // Numpad 9
        case 0x6A: return 0x43; // Multiply
        case 0x6B: return 0x45; // Add
        case 0x6D: return 0x4E; // Subtract
        case 0x6E: return 0x41; // Decimal
        case 0x6F: return 0x4B; // Divide
        case 0x90: return 0x47; // NumLock -> Clear

        // PrintScreen / Pause
        case 0x2C: return 0x69; // F13
        case 0x13: return 0x71; // F15

        default:
            return 0xFFFF;
    }
}

} // namespace landesk
