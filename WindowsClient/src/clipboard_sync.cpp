#include "clipboard_sync.h"
#include "tls_client.h"

#include <cstring>

namespace landesk {

ClipboardSync::~ClipboardSync() {
    detach();
}

void ClipboardSync::attach(HWND hwnd) {
    detach();
    hwnd_ = hwnd;
    if (hwnd_) {
        AddClipboardFormatListener(hwnd_);
    }
}

void ClipboardSync::detach() {
    if (hwnd_) {
        RemoveClipboardFormatListener(hwnd_);
        hwnd_ = nullptr;
    }
}

void ClipboardSync::handleClipboardUpdate() {
    if (!IsClipboardFormatAvailable(CF_UNICODETEXT)) return;
    if (!OpenClipboard(hwnd_)) return;

    std::string utf8;
    HANDLE hData = GetClipboardData(CF_UNICODETEXT);
    if (hData) {
        const wchar_t* wptr = static_cast<const wchar_t*>(GlobalLock(hData));
        if (wptr) {
            int len = WideCharToMultiByte(CP_UTF8, 0, wptr, -1, nullptr, 0, nullptr, nullptr);
            if (len > 1) {
                utf8.resize(static_cast<size_t>(len - 1));
                WideCharToMultiByte(CP_UTF8, 0, wptr, -1, utf8.data(), len - 1, nullptr, nullptr);
            }
            GlobalUnlock(hData);
        }
    }
    CloseClipboard();

    if (utf8.empty()) return;
    std::string h = TLSClient::sha256Hex(reinterpret_cast<const uint8_t*>(utf8.data()), utf8.size());
    if (h == lastHash_) return;
    lastHash_ = h;
    if (onLocalTextChanged) {
        onLocalTextChanged(utf8);
    }
}

void ClipboardSync::applyRemoteText(const std::string& utf8Text) {
    if (utf8Text.empty()) return;
    std::string h = TLSClient::sha256Hex(reinterpret_cast<const uint8_t*>(utf8Text.data()), utf8Text.size());
    if (h == lastHash_) return;
    lastHash_ = h;

    int wlen = MultiByteToWideChar(CP_UTF8, 0, utf8Text.c_str(), static_cast<int>(utf8Text.size()), nullptr, 0);
    if (wlen <= 0) return;

    HGLOBAL hMem = GlobalAlloc(GMEM_MOVEABLE, static_cast<size_t>(wlen + 1) * sizeof(wchar_t));
    if (!hMem) return;
    wchar_t* dst = static_cast<wchar_t*>(GlobalLock(hMem));
    if (!dst) {
        GlobalFree(hMem);
        return;
    }
    MultiByteToWideChar(CP_UTF8, 0, utf8Text.c_str(), static_cast<int>(utf8Text.size()), dst, wlen);
    dst[wlen] = L'\0';
    GlobalUnlock(hMem);

    if (OpenClipboard(hwnd_)) {
        EmptyClipboard();
        if (!SetClipboardData(CF_UNICODETEXT, hMem)) {
            GlobalFree(hMem);
        }
        CloseClipboard();
    } else {
        GlobalFree(hMem);
    }
}

} // namespace landesk
