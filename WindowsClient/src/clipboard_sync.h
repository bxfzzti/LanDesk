#pragma once

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <windows.h>

namespace landesk {

class ClipboardSync {
public:
    using TextChangedCallback = std::function<void(const std::string& utf8Text)>;

    ClipboardSync() = default;
    ~ClipboardSync();

    void attach(HWND hwnd);
    void detach();

    // Call from WM_CLIPBOARDUPDATE
    void handleClipboardUpdate();
    // Apply text received from remote macOS Host
    void applyRemoteText(const std::string& utf8Text);

    TextChangedCallback onLocalTextChanged;

private:
    HWND hwnd_ = nullptr;
    std::string lastHash_;
};

} // namespace landesk
