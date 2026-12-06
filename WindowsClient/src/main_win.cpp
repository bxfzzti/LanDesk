#ifndef UNICODE
#  define UNICODE
#endif
#ifndef _UNICODE
#  define _UNICODE
#endif
#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif

#include <winsock2.h>
#include <windows.h>
#include <windowsx.h>
#include <commctrl.h>
#include <dwmapi.h>
#include <shellapi.h>
#include <objbase.h>

#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include "audio_player.h"
#include "clipboard_sync.h"
#include "config_store.h"
#include "d3d11_renderer.h"
#include "mdns_browser.h"
#include "protocol_core.h"
#include "tls_client.h"
#include "video_decoder.h"

namespace {

using namespace landesk;

constexpr int kAppIconId = 101;

// Custom window messages (posted cleanly from background threads to UI thread)
enum : UINT {
    WM_APP_HOSTS_UPDATED = WM_APP + 1,
    WM_APP_WELCOME       = WM_APP + 2,
    WM_APP_DISCONNECTED  = WM_APP + 3,
    WM_APP_CLIPBOARD_RX  = WM_APP + 4,
    WM_APP_STATS_TICK    = WM_APP + 5,
    WM_APP_TRANSFER_MSG  = WM_APP + 6,
};

// Control IDs
enum : int {
    IDC_HOST_LIST = 1001,
    IDC_BTN_REFRESH,
    IDC_EDIT_HOST,
    IDC_EDIT_PORT,
    IDC_EDIT_PIN,
    IDC_CHK_TRUST,
    IDC_COMBO_BITRATE,
    IDC_COMBO_FPS,
    IDC_CHK_AUDIO,
    IDC_CHK_SWAP_CMD,
    IDC_BTN_CONNECT,
    IDC_LBL_STATUS,

    IDC_HUD_STATUS = 2001,
    IDC_HUD_BITRATE,
    IDC_HUD_DISPLAY,
    IDC_HUD_CHK_VDISP,
    IDC_HUD_CHK_SWAP,
    IDC_HUD_CHK_FILL,
    IDC_HUD_BTN_FULL,
    IDC_HUD_BTN_DISC,
};

const int kBitrates[] = { 8, 15, 20, 30, 45 };
const wchar_t* kBitrateLabels[] = {
    L"8 Mbps (外网)",
    L"15 Mbps",
    L"20 Mbps (推荐)",
    L"30 Mbps",
    L"45 Mbps (极清)"
};

std::wstring utf8ToWide(const std::string& s) {
    if (s.empty()) return L"";
    int n = MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), nullptr, 0);
    if (n <= 0) return L"";
    std::wstring w(static_cast<size_t>(n), L'\0');
    MultiByteToWideChar(CP_UTF8, 0, s.data(), static_cast<int>(s.size()), w.data(), n);
    return w;
}

std::string wideToUtf8(const std::wstring& w) {
    if (w.empty()) return "";
    int n = WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), nullptr, 0, nullptr, nullptr);
    if (n <= 0) return "";
    std::string s(static_cast<size_t>(n), '\0');
    WideCharToMultiByte(CP_UTF8, 0, w.data(), static_cast<int>(w.size()), s.data(), n, nullptr, nullptr);
    return s;
}

std::wstring getWindowTextW(HWND h) {
    int len = GetWindowTextLengthW(h);
    std::wstring buf(static_cast<size_t>(len + 1), L'\0');
    GetWindowTextW(h, buf.data(), len + 1);
    buf.resize(static_cast<size_t>(len));
    return buf;
}

struct AppState {
    HINSTANCE hInst = nullptr;
    HFONT uiFont = nullptr;
    HFONT hudFont = nullptr;
    HICON appIcon = nullptr;

    HWND launcherHwnd = nullptr;
    HWND sessionHwnd = nullptr;
    HWND videoHwnd = nullptr;

    // Launcher controls
    HWND lblDiscovered = nullptr;
    HWND listHosts = nullptr;
    HWND btnRefresh = nullptr;
    HWND lblAddress = nullptr;
    HWND editHost = nullptr;
    HWND editPort = nullptr;
    HWND lblPin = nullptr;
    HWND editPin = nullptr;
    HWND chkTrust = nullptr;
    HWND lblQuality = nullptr;
    HWND comboBitrate = nullptr;
    HWND comboFps = nullptr;
    HWND chkAudio = nullptr;
    HWND chkSwapCmd = nullptr;
    HWND btnConnect = nullptr;
    HWND lblStatus = nullptr;

    // Session HUD controls
    HWND hudStatus = nullptr;
    HWND hudBitrate = nullptr;
    HWND hudDisplay = nullptr;
    HWND hudChkVDisp = nullptr;
    HWND hudChkSwap = nullptr;
    HWND hudChkFill = nullptr;
    HWND hudBtnFull = nullptr;
    HWND hudBtnDisc = nullptr;

    ClientConfig config;
    std::vector<DiscoveredMac> discovered;
    std::vector<DisplayInfo> displays;

    MdnsBrowser mdns;
    std::unique_ptr<TLSClient> client;
    std::unique_ptr<D3D11Renderer> renderer;
    std::unique_ptr<VideoDecoder> decoder;
    std::unique_ptr<AudioPlayer> audio;
    ClipboardSync clipboard;

    std::string activeHostKey;
    std::string connectedHostName;
    bool swapCtrlCmd = true;
    int currentBitrateMbps = 20;
    int currentFps = 60;
    bool fullscreen = false;
    WINDOWPLACEMENT prevPlacement{ sizeof(WINDOWPLACEMENT) };

    // Live telemetry
    std::atomic<int> decodedFrames{ 0 };
    std::atomic<uint64_t> rxBytes{ 0 };
    std::atomic<int> lastFps{ 0 };
    std::atomic<double> lastMbps{ 0.0 };
    std::atomic<int> lastRttMs{ 0 };
    std::atomic<bool> lastHwDecode{ false };
    std::string transferToast;
    int64_t lastMotionSentMs = 0;
};

AppState g;

int scaleDpi(int px, HWND hwnd) {
    UINT dpi = hwnd ? GetDpiForWindow(hwnd) : 96;
    if (dpi == 0) dpi = 96;
    return MulDiv(px, static_cast<int>(dpi), 96);
}

int bitrateIndexFromMbps(int mbps) {
    int best = 2; // 20 Mbps default
    int bestDiff = 9999;
    for (int i = 0; i < static_cast<int>(std::size(kBitrates)); ++i) {
        int d = std::abs(kBitrates[i] - mbps);
        if (d < bestDiff) {
            bestDiff = d;
            best = i;
        }
    }
    return best;
}

void setLauncherConnectingUi(bool connecting, const std::wstring& statusText) {
    if (!g.launcherHwnd) return;
    EnableWindow(g.btnConnect, connecting ? FALSE : TRUE);
    SetWindowTextW(g.btnConnect, connecting ? L"连接中..." : L"连接 Mac");
    if (!statusText.empty()) {
        SetWindowTextW(g.lblStatus, statusText.c_str());
    }
}

void updateHudTelemetryText() {
    if (!g.hudStatus) return;
    wchar_t buf[256];
    std::wstring hostW = utf8ToWide(g.connectedHostName.empty() ? "Mac" : g.connectedHostName);
    const wchar_t* decMode = g.lastHwDecode.load() ? L"HW" : L"SW";
    if (!g.transferToast.empty()) {
        std::wstring toastW = utf8ToWide(g.transferToast);
        std::swprintf(buf, std::size(buf), L"🔒 %ls | %d ms | %d fps | %.1f Mbps | %ls | %ls",
                      hostW.c_str(), g.lastRttMs.load(), g.lastFps.load(), g.lastMbps.load(), decMode, toastW.c_str());
    } else {
        std::swprintf(buf, std::size(buf), L"🔒 %ls | %d ms | %d fps | %.1f Mbps | %ls",
                      hostW.c_str(), g.lastRttMs.load(), g.lastFps.load(), g.lastMbps.load(), decMode);
    }
    SetWindowTextW(g.hudStatus, buf);
}

void layoutLauncherControls(HWND hwnd) {
    RECT rc{};
    GetClientRect(hwnd, &rc);
    int w = rc.right - rc.left;
    int m = scaleDpi(18, hwnd);
    int innerW = std::max(200, w - m * 2);
    int y = scaleDpi(14, hwnd);

    int hLbl = scaleDpi(20, hwnd);
    int hBtn = scaleDpi(28, hwnd);
    int hList = scaleDpi(104, hwnd);
    int hRow = scaleDpi(26, hwnd);
    int gap = scaleDpi(10, hwnd);

    MoveWindow(g.lblDiscovered, m, y + scaleDpi(4, hwnd), innerW - scaleDpi(114, hwnd), hLbl, TRUE);
    MoveWindow(g.btnRefresh, w - m - scaleDpi(108, hwnd), y, scaleDpi(108, hwnd), hBtn, TRUE);
    y += hBtn + scaleDpi(6, hwnd);
    MoveWindow(g.listHosts, m, y, innerW, hList, TRUE);
    y += hList + gap;

    MoveWindow(g.lblAddress, m, y, innerW, hLbl, TRUE);
    y += hLbl + scaleDpi(4, hwnd);
    int portW = scaleDpi(82, hwnd);
    MoveWindow(g.editHost, m, y, innerW - portW - scaleDpi(8, hwnd), hRow, TRUE);
    MoveWindow(g.editPort, w - m - portW, y, portW, hRow, TRUE);
    y += hRow + gap;

    MoveWindow(g.lblPin, m, y, innerW, hLbl, TRUE);
    y += hLbl + scaleDpi(4, hwnd);
    int trustW = scaleDpi(150, hwnd);
    MoveWindow(g.editPin, m, y, innerW - trustW - scaleDpi(10, hwnd), hRow, TRUE);
    MoveWindow(g.chkTrust, w - m - trustW, y, trustW, hRow, TRUE);
    y += hRow + gap;

    MoveWindow(g.lblQuality, m, y, innerW, hLbl, TRUE);
    y += hLbl + scaleDpi(4, hwnd);
    int third = (innerW - scaleDpi(16, hwnd)) / 3;
    MoveWindow(g.comboBitrate, m, y, third, hRow * 5, TRUE);
    MoveWindow(g.comboFps, m + third + scaleDpi(8, hwnd), y, third, hRow * 4, TRUE);
    MoveWindow(g.chkAudio, m + (third + scaleDpi(8, hwnd)) * 2, y, third, hRow, TRUE);
    y += hRow + gap;

    MoveWindow(g.chkSwapCmd, m, y, innerW, hRow, TRUE);
    y += hRow + scaleDpi(12, hwnd);

    int bigBtnH = scaleDpi(38, hwnd);
    MoveWindow(g.btnConnect, m, y, innerW, bigBtnH, TRUE);
    y += bigBtnH + gap;

    MoveWindow(g.lblStatus, m, y, innerW, scaleDpi(38, hwnd), TRUE);
}

void layoutSessionControls(HWND hwnd) {
    RECT rc{};
    GetClientRect(hwnd, &rc);
    int w = rc.right - rc.left;
    int h = rc.bottom - rc.top;
    int hudH = scaleDpi(40, hwnd);
    int pad = scaleDpi(8, hwnd);
    int cy = (hudH - scaleDpi(26, hwnd)) / 2;
    int ch = scaleDpi(26, hwnd);

    int btnDiscW = scaleDpi(74, hwnd);
    int btnFullW = scaleDpi(54, hwnd);
    int chkFillW = scaleDpi(54, hwnd);
    int chkSwapW = scaleDpi(78, hwnd);
    int chkVDispW = scaleDpi(66, hwnd);
    int dispW = scaleDpi(136, hwnd);
    int rateW = scaleDpi(118, hwnd);

    int rx = w - pad;
    rx -= btnDiscW; MoveWindow(g.hudBtnDisc, rx, cy, btnDiscW, ch, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= btnFullW; MoveWindow(g.hudBtnFull, rx, cy, btnFullW, ch, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= chkFillW; MoveWindow(g.hudChkFill, rx, cy, chkFillW, ch, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= chkSwapW; MoveWindow(g.hudChkSwap, rx, cy, chkSwapW, ch, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= chkVDispW; MoveWindow(g.hudChkVDisp, rx, cy, chkVDispW, ch, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= dispW; MoveWindow(g.hudDisplay, rx, cy, dispW, ch * 6, TRUE); rx -= scaleDpi(6, hwnd);
    rx -= rateW; MoveWindow(g.hudBitrate, rx, cy, rateW, ch * 6, TRUE); rx -= scaleDpi(8, hwnd);

    int statusW = std::max(80, rx - pad);
    MoveWindow(g.hudStatus, pad, cy + scaleDpi(4, hwnd), statusW, scaleDpi(20, hwnd), TRUE);

    if (g.videoHwnd) {
        int vidH = std::max(1, h - hudH);
        MoveWindow(g.videoHwnd, 0, hudH, std::max(1, w), vidH, TRUE);
        if (g.renderer) {
            g.renderer->resize(std::max(1, w), vidH);
        }
    }
}

void toggleFullscreen() {
    HWND hwnd = g.sessionHwnd;
    if (!hwnd) return;
    if (!g.fullscreen) {
        GetWindowPlacement(hwnd, &g.prevPlacement);
        LONG style = GetWindowLongW(hwnd, GWL_STYLE);
        SetWindowLongW(hwnd, GWL_STYLE, style & ~WS_OVERLAPPEDWINDOW);
        MONITORINFO mi{ sizeof(MONITORINFO) };
        GetMonitorInfoW(MonitorFromWindow(hwnd, MONITOR_DEFAULTTOPRIMARY), &mi);
        SetWindowPos(
            hwnd, HWND_TOP,
            mi.rcMonitor.left, mi.rcMonitor.top,
            mi.rcMonitor.right - mi.rcMonitor.left,
            mi.rcMonitor.bottom - mi.rcMonitor.top,
            SWP_NOOWNERZORDER | SWP_FRAMECHANGED
        );
        g.fullscreen = true;
        SetWindowTextW(g.hudBtnFull, L"窗口");
    } else {
        LONG style = GetWindowLongW(hwnd, GWL_STYLE);
        SetWindowLongW(hwnd, GWL_STYLE, style | WS_OVERLAPPEDWINDOW);
        SetWindowPlacement(hwnd, &g.prevPlacement);
        SetWindowPos(hwnd, nullptr, 0, 0, 0, 0,
                     SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
        g.fullscreen = false;
        SetWindowTextW(g.hudBtnFull, L"全屏");
    }
    SetFocus(g.videoHwnd);
}

void populateSessionDisplays(const WelcomeInfo& info) {
    g.displays = info.displays;
    SendMessageW(g.hudDisplay, CB_RESETCONTENT, 0, 0);
    int selIdx = 0;
    if (info.virtualDisplayActive) {
        SendMessageW(g.hudDisplay, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"虚拟屏 (自适应)"));
        selIdx = 0;
    }
    for (const auto& d : info.displays) {
        std::wstring label = utf8ToWide(d.name) + L" (" + std::to_wstring(d.width) + L"×" + std::to_wstring(d.height) + L")";
        int idx = static_cast<int>(SendMessageW(g.hudDisplay, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(label.c_str())));
        if (!info.virtualDisplayActive && d.id == info.activeDisplayId) {
            selIdx = idx;
        }
    }
    if (SendMessageW(g.hudDisplay, CB_GETCOUNT, 0, 0) == 0) {
        SendMessageW(g.hudDisplay, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"主显示器"));
    }
    SendMessageW(g.hudDisplay, CB_SETCURSEL, selIdx, 0);
}

void teardownSession(bool showLauncher, const std::wstring& statusMessage) {
    g.clipboard.detach();
    if (g.audio) {
        g.audio->stop();
        g.audio.reset();
    }
    if (g.client) {
        g.client->disconnect();
        g.client.reset();
    }
    if (g.decoder) {
        g.decoder->shutdown();
        g.decoder.reset();
    }
    if (g.renderer) {
        g.renderer->shutdown();
        g.renderer.reset();
    }
    if (g.sessionHwnd) {
        KillTimer(g.sessionHwnd, 1);
        DestroyWindow(g.sessionHwnd);
        g.sessionHwnd = nullptr;
        g.videoHwnd = nullptr;
        g.hudStatus = nullptr;
    }
    g.fullscreen = false;
    g.transferToast.clear();

    if (showLauncher && g.launcherHwnd) {
        ShowWindow(g.launcherHwnd, SW_SHOW);
        SetForegroundWindow(g.launcherHwnd);
        setLauncherConnectingUi(false, statusMessage);
    }
}

void sendCurrentModifierState(uint16_t triggerMacKey) {
    if (!g.client || !g.client->isAuthenticated()) return;
    bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
    bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
    bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
    bool win = ((GetKeyState(VK_LWIN) & 0x8000) != 0) || ((GetKeyState(VK_RWIN) & 0x8000) != 0);
    bool caps = (GetKeyState(VK_CAPITAL) & 0x0001) != 0;

    LDKeyPayload p{};
    p.subtype = LDKeyFlagsChanged;
    p.isRepeat = 0;
    p.keyCode = triggerMacKey;
    p.modifiers = buildMacModifierMask(shift, ctrl, alt, win, caps, g.swapCtrlCmd);
    g.client->sendKey(p);
}

void sendMouseFromMsg(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam, LDMouseSubtype subtype) {
    if (!g.client || !g.client->isAuthenticated() || !g.renderer) return;

    int x = GET_X_LPARAM(lParam);
    int y = GET_Y_LPARAM(lParam);
    if (subtype == LDMouseScroll) {
        POINT pt{ x, y };
        ScreenToClient(hwnd, &pt);
        x = pt.x;
        y = pt.y;
    }

    bool isMotion = (subtype == LDMouseMove || subtype == LDMouseLeftDrag ||
                     subtype == LDMouseRightDrag || subtype == LDMouseOtherDrag);
    if (isMotion) {
        using namespace std::chrono;
        int64_t now = duration_cast<milliseconds>(steady_clock::now().time_since_epoch()).count();
        if (now - g.lastMotionSentMs < 8) return;
        g.lastMotionSentMs = now;
    }

    RECT vr{};
    g.renderer->getVideoRect(vr);
    float vw = static_cast<float>(std::max(1L, vr.right - vr.left));
    float vh = static_cast<float>(std::max(1L, vr.bottom - vr.top));
    float nx = static_cast<float>(x - vr.left) / vw;
    float ny = static_cast<float>(y - vr.top) / vh;
    nx = std::max(0.0f, std::min(1.0f, nx));
    ny = std::max(0.0f, std::min(1.0f, ny));

    LDMousePayload p{};
    p.subtype = static_cast<uint8_t>(subtype);
    p.normX = nx;
    p.normY = ny;

    if (subtype == LDMouseScroll) {
        short delta = GET_WHEEL_DELTA_WPARAM(wParam);
        float px = (static_cast<float>(delta) / 120.0f) * 36.0f;
        if (msg == WM_MOUSEHWHEEL) {
            p.deltaX = -px; // Windows +right vs macOS +left
        } else {
            p.deltaY = px;  // Windows +up == macOS +up
        }
        bool precise = (std::abs(delta) < 120);
        // Send continuous pixel scroll with scrollPhase=2 (Changed) when delta!=0
        p.scrollFlags = 2u | (precise ? (1u << 16) : 0u);
    } else if (subtype != LDMouseMove) {
        p.clickCount = (msg == WM_LBUTTONDBLCLK || msg == WM_RBUTTONDBLCLK || msg == WM_MBUTTONDBLCLK) ? 2 : 1;
        if (subtype == LDMouseOtherDown || subtype == LDMouseOtherUp || subtype == LDMouseOtherDrag) {
            if (msg == WM_XBUTTONDOWN || msg == WM_XBUTTONUP) {
                p.buttonNumber = (GET_XBUTTON_WPARAM(wParam) == XBUTTON1) ? 3 : 4;
            } else {
                p.buttonNumber = 2;
            }
        }
    }
    g.client->sendMouse(p);
}

LRESULT CALLBACK VideoWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
        case WM_MOUSEMOVE: {
            if ((wParam & MK_LBUTTON) != 0) {
                sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseLeftDrag);
            } else if ((wParam & MK_RBUTTON) != 0) {
                sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseRightDrag);
            } else if ((wParam & (MK_MBUTTON | MK_XBUTTON1 | MK_XBUTTON2)) != 0) {
                sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseOtherDrag);
            } else {
                sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseMove);
            }
            return 0;
        }
        case WM_LBUTTONDOWN:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseLeftDown);
            return 0;
        case WM_LBUTTONDBLCLK:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseLeftDown);
            return 0;
        case WM_LBUTTONUP:
            ReleaseCapture();
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseLeftUp);
            return 0;
        case WM_RBUTTONDOWN:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseRightDown);
            return 0;
        case WM_RBUTTONDBLCLK:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseRightDown);
            return 0;
        case WM_RBUTTONUP:
            ReleaseCapture();
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseRightUp);
            return 0;
        case WM_MBUTTONDOWN:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseOtherDown);
            return 0;
        case WM_MBUTTONUP:
            ReleaseCapture();
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseOtherUp);
            return 0;
        case WM_XBUTTONDOWN:
            SetFocus(hwnd);
            SetCapture(hwnd);
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseOtherDown);
            return TRUE;
        case WM_XBUTTONUP:
            ReleaseCapture();
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseOtherUp);
            return TRUE;
        case WM_MOUSEWHEEL:
        case WM_MOUSEHWHEEL:
            sendMouseFromMsg(hwnd, msg, wParam, lParam, LDMouseScroll);
            return 0;

        case WM_KEYDOWN:
        case WM_SYSKEYDOWN:
        case WM_KEYUP:
        case WM_SYSKEYUP: {
            bool isUp = (msg == WM_KEYUP || msg == WM_SYSKEYUP);
            uint32_t rawVk = static_cast<uint32_t>(wParam);
            uint32_t scan = (static_cast<uint32_t>(lParam) >> 16) & 0xFF;
            bool isExt = (lParam & (1LL << 24)) != 0;
            bool isRepeat = (!isUp) && ((lParam & (1LL << 30)) != 0);

            // Ctrl + Alt + Enter toggles local fullscreen without leaking to Mac
            if (!isUp && rawVk == VK_RETURN &&
                (GetKeyState(VK_CONTROL) & 0x8000) != 0 &&
                (GetKeyState(VK_MENU) & 0x8000) != 0) {
                toggleFullscreen();
                return 0;
            }
            // Let Alt+F4 close window normally on Windows
            if (msg == WM_SYSKEYDOWN && rawVk == VK_F4) {
                return DefWindowProcW(hwnd, msg, wParam, lParam);
            }

            // Resolve specific Left/Right modifier VK using scan code
            uint32_t vk = rawVk;
            if (rawVk == VK_SHIFT || rawVk == VK_CONTROL || rawVk == VK_MENU) {
                UINT mapped = MapVirtualKeyW(scan, MAPVK_VSC_TO_VK_EX);
                if (mapped != 0) vk = mapped;
                if (rawVk == VK_CONTROL && isExt) vk = VK_RCONTROL;
                if (rawVk == VK_MENU && isExt) vk = VK_RMENU;
            }

            uint16_t macCode = mapWinVkToMacKeyCode(vk, scan, isExt, g.swapCtrlCmd);
            if (macCode == 0xFFFF) {
                return (msg == WM_SYSKEYDOWN || msg == WM_SYSKEYUP) ? 0 : DefWindowProcW(hwnd, msg, wParam, lParam);
            }

            if (isWindowsModifierVk(vk)) {
                sendCurrentModifierState(macCode);
                return 0;
            }

            bool shift = (GetKeyState(VK_SHIFT) & 0x8000) != 0;
            bool ctrl = (GetKeyState(VK_CONTROL) & 0x8000) != 0;
            bool alt = (GetKeyState(VK_MENU) & 0x8000) != 0;
            bool win = ((GetKeyState(VK_LWIN) & 0x8000) != 0) || ((GetKeyState(VK_RWIN) & 0x8000) != 0);
            bool caps = (GetKeyState(VK_CAPITAL) & 0x0001) != 0;

            LDKeyPayload kp{};
            kp.subtype = static_cast<uint8_t>(isUp ? LDKeyUp : LDKeyDown);
            kp.isRepeat = isRepeat ? 1 : 0;
            kp.keyCode = macCode;
            kp.modifiers = buildMacModifierMask(shift, ctrl, alt, win, caps, g.swapCtrlCmd);
            if (g.client) g.client->sendKey(kp);
            return 0;
        }

        case WM_KILLFOCUS: {
            if (g.client && g.client->isAuthenticated()) {
                LDKeyPayload reset{};
                reset.subtype = LDKeyFlagsChanged;
                reset.keyCode = 0x37;
                reset.modifiers = 0;
                g.client->sendKey(reset);
            }
            return 0;
        }

        case WM_DROPFILES: {
            HDROP drop = reinterpret_cast<HDROP>(wParam);
            UINT count = DragQueryFileW(drop, 0xFFFFFFFF, nullptr, 0);
            std::vector<std::string> paths;
            for (UINT i = 0; i < count; ++i) {
                UINT len = DragQueryFileW(drop, i, nullptr, 0);
                std::wstring wp(len + 1, L'\0');
                DragQueryFileW(drop, i, wp.data(), len + 1);
                wp.resize(len);
                DWORD attrs = GetFileAttributesW(wp.c_str());
                if (attrs != INVALID_FILE_ATTRIBUTES && (attrs & FILE_ATTRIBUTE_DIRECTORY) == 0) {
                    paths.push_back(wideToUtf8(wp));
                }
            }
            DragFinish(drop);

            if (!paths.empty() && g.client && g.client->isAuthenticated()) {
                HWND ses = g.sessionHwnd;
                std::thread([paths = std::move(paths), ses]() {
                    for (const auto& p : paths) {
                        if (!g.client || !g.client->isAuthenticated()) break;
                        auto postMsg = [ses](const std::string& m) {
                            if (ses) PostMessageW(ses, WM_APP_TRANSFER_MSG, 0, reinterpret_cast<LPARAM>(new std::string(m)));
                        };
                        postMsg("正在发送文件...");
                        std::string resMsg;
                        bool ok = g.client->sendFile(p, [&](uint64_t sent, uint64_t total) {
                            (void)sent; (void)total;
                        }, resMsg);
                        postMsg(ok ? ("已传至 Mac: " + resMsg) : ("传输失败: " + resMsg));
                    }
                }).detach();
            }
            return 0;
        }

        case WM_PAINT: {
            PAINTSTRUCT ps{};
            BeginPaint(hwnd, &ps);
            EndPaint(hwnd, &ps);
            return 0;
        }
        default:
            return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

LRESULT CALLBACK SessionWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
        case WM_CREATE: {
            BOOL dark = TRUE;
            DwmSetWindowAttribute(hwnd, 20 /* DWMWA_USE_IMMERSIVE_DARK_MODE */, &dark, sizeof(dark));

            g.hudStatus = CreateWindowW(L"STATIC", L"正在建立媒体流...",
                                        WS_CHILD | WS_VISIBLE | SS_LEFT | SS_ENDELLIPSIS,
                                        0, 0, 100, 20, hwnd, reinterpret_cast<HMENU>(IDC_HUD_STATUS), g.hInst, nullptr);
            g.hudBitrate = CreateWindowW(L"COMBOBOX", nullptr,
                                         WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST | WS_VSCROLL,
                                         0, 0, 100, 160, hwnd, reinterpret_cast<HMENU>(IDC_HUD_BITRATE), g.hInst, nullptr);
            for (const auto* lbl : kBitrateLabels) {
                SendMessageW(g.hudBitrate, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl));
            }
            SendMessageW(g.hudBitrate, CB_SETCURSEL, bitrateIndexFromMbps(g.currentBitrateMbps), 0);

            g.hudDisplay = CreateWindowW(L"COMBOBOX", nullptr,
                                         WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST | WS_VSCROLL,
                                         0, 0, 120, 180, hwnd, reinterpret_cast<HMENU>(IDC_HUD_DISPLAY), g.hInst, nullptr);

            g.hudChkVDisp = CreateWindowW(L"BUTTON", L"虚拟屏", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                          0, 0, 60, 24, hwnd, reinterpret_cast<HMENU>(IDC_HUD_CHK_VDISP), g.hInst, nullptr);
            g.hudChkSwap = CreateWindowW(L"BUTTON", L"Ctrl↔⌘", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                         0, 0, 74, 24, hwnd, reinterpret_cast<HMENU>(IDC_HUD_CHK_SWAP), g.hInst, nullptr);
            SendMessageW(g.hudChkSwap, BM_SETCHECK, g.swapCtrlCmd ? BST_CHECKED : BST_UNCHECKED, 0);

            g.hudChkFill = CreateWindowW(L"BUTTON", L"铺满", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                         0, 0, 50, 24, hwnd, reinterpret_cast<HMENU>(IDC_HUD_CHK_FILL), g.hInst, nullptr);

            g.hudBtnFull = CreateWindowW(L"BUTTON", L"全屏", WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                         0, 0, 50, 24, hwnd, reinterpret_cast<HMENU>(IDC_HUD_BTN_FULL), g.hInst, nullptr);
            g.hudBtnDisc = CreateWindowW(L"BUTTON", L"断开", WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                         0, 0, 70, 24, hwnd, reinterpret_cast<HMENU>(IDC_HUD_BTN_DISC), g.hInst, nullptr);

            g.videoHwnd = CreateWindowExW(
                0, L"LanDeskVideoCanvas", L"",
                WS_CHILD | WS_VISIBLE | WS_CLIPSIBLINGS,
                0, 40, 1280, 720, hwnd, nullptr, g.hInst, nullptr
            );
            DragAcceptFiles(g.videoHwnd, TRUE);

            for (HWND c : { g.hudStatus, g.hudBitrate, g.hudDisplay, g.hudChkVDisp, g.hudChkSwap, g.hudChkFill, g.hudBtnFull, g.hudBtnDisc }) {
                SendMessageW(c, WM_SETFONT, reinterpret_cast<WPARAM>(g.hudFont), TRUE);
            }

            SetTimer(hwnd, 1, 1000, nullptr);
            return 0;
        }

        case WM_SIZE:
            layoutSessionControls(hwnd);
            return 0;

        case WM_CTLCOLORSTATIC:
        case WM_CTLCOLORBTN: {
            HDC hdc = reinterpret_cast<HDC>(wParam);
            SetTextColor(hdc, RGB(236, 240, 245));
            SetBkColor(hdc, RGB(24, 28, 36));
            static HBRUSH darkBrush = CreateSolidBrush(RGB(24, 28, 36));
            return reinterpret_cast<LRESULT>(darkBrush);
        }

        case WM_ERASEBKGND: {
            RECT rc{};
            GetClientRect(hwnd, &rc);
            static HBRUSH darkBrush = CreateSolidBrush(RGB(24, 28, 36));
            FillRect(reinterpret_cast<HDC>(wParam), &rc, darkBrush);
            return 1;
        }

        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == IDC_HUD_BITRATE && code == CBN_SELCHANGE) {
                int idx = static_cast<int>(SendMessageW(g.hudBitrate, CB_GETCURSEL, 0, 0));
                if (idx >= 0 && idx < static_cast<int>(std::size(kBitrates)) && g.client) {
                    g.currentBitrateMbps = kBitrates[idx];
                    g.config.bitrateMbps = g.currentBitrateMbps;
                    ConfigStore::save(g.config);
                    g.client->setQuality(g.currentBitrateMbps, g.currentFps);
                }
                SetFocus(g.videoHwnd);
            } else if (id == IDC_HUD_DISPLAY && code == CBN_SELCHANGE) {
                int idx = static_cast<int>(SendMessageW(g.hudDisplay, CB_GETCURSEL, 0, 0));
                bool vActive = (SendMessageW(g.hudChkVDisp, BM_GETCHECK, 0, 0) == BST_CHECKED);
                int dispIdx = vActive ? (idx - 1) : idx;
                if (g.client && dispIdx >= 0 && dispIdx < static_cast<int>(g.displays.size())) {
                    g.client->selectDisplay(g.displays[static_cast<size_t>(dispIdx)].id);
                } else if (g.client && vActive && idx == 0) {
                    g.client->setVirtualDisplayEnabled(true);
                }
                SetFocus(g.videoHwnd);
            } else if (id == IDC_HUD_CHK_VDISP) {
                bool on = (SendMessageW(g.hudChkVDisp, BM_GETCHECK, 0, 0) == BST_CHECKED);
                if (g.client) g.client->setVirtualDisplayEnabled(on);
                SetFocus(g.videoHwnd);
            } else if (id == IDC_HUD_CHK_SWAP) {
                g.swapCtrlCmd = (SendMessageW(g.hudChkSwap, BM_GETCHECK, 0, 0) == BST_CHECKED);
                g.config.swapCtrlCmd = g.swapCtrlCmd;
                ConfigStore::save(g.config);
                SetFocus(g.videoHwnd);
            } else if (id == IDC_HUD_CHK_FILL) {
                bool fill = (SendMessageW(g.hudChkFill, BM_GETCHECK, 0, 0) == BST_CHECKED);
                if (g.renderer) g.renderer->setFillScreen(fill);
                SetFocus(g.videoHwnd);
            } else if (id == IDC_HUD_BTN_FULL) {
                toggleFullscreen();
            } else if (id == IDC_HUD_BTN_DISC) {
                teardownSession(true, L"已主动断开连接");
            }
            return 0;
        }

        case WM_TIMER:
            if (wParam == 1) {
                g.lastFps.store(g.decodedFrames.exchange(0));
                uint64_t b = g.rxBytes.exchange(0);
                g.lastMbps.store(static_cast<double>(b) * 8.0 / 1000000.0);
                updateHudTelemetryText();
            }
            return 0;

        case WM_CLIPBOARDUPDATE:
            g.clipboard.handleClipboardUpdate();
            return 0;

        case WM_APP_CLIPBOARD_RX: {
            std::unique_ptr<std::string> txt(reinterpret_cast<std::string*>(lParam));
            if (txt) g.clipboard.applyRemoteText(*txt);
            return 0;
        }

        case WM_APP_TRANSFER_MSG: {
            std::unique_ptr<std::string> msgTxt(reinterpret_cast<std::string*>(lParam));
            if (msgTxt) {
                g.transferToast = *msgTxt;
                updateHudTelemetryText();
            }
            return 0;
        }

        case WM_APP_WELCOME: {
            std::unique_ptr<WelcomeInfo> info(reinterpret_cast<WelcomeInfo*>(lParam));
            if (!info) return 0;
            g.connectedHostName = info->hostName;
            std::wstring title = L"LanDesk · " + utf8ToWide(info->hostName);
            SetWindowTextW(hwnd, title.c_str());
            SendMessageW(g.hudChkVDisp, BM_SETCHECK, info->virtualDisplayActive ? BST_CHECKED : BST_UNCHECKED, 0);
            populateSessionDisplays(*info);
            if (g.renderer && info->screenWidth > 0 && info->screenHeight > 0) {
                g.renderer->setRemoteResolution(static_cast<UINT>(info->screenWidth), static_cast<UINT>(info->screenHeight));
            }
            updateHudTelemetryText();
            return 0;
        }

        case WM_APP_DISCONNECTED: {
            std::unique_ptr<std::string> reason(reinterpret_cast<std::string*>(lParam));
            std::wstring msgW = (reason && !reason->empty()) ? utf8ToWide(*reason) : L"对端已断开连接";
            teardownSession(true, msgW);
            return 0;
        }

        case WM_CLOSE:
            teardownSession(true, L"连接已关闭");
            return 0;

        default:
            return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

void startConnectFlow() {
    std::string host = wideToUtf8(getWindowTextW(g.editHost));
    while (!host.empty() && host.back() == ' ') host.pop_back();
    while (!host.empty() && host.front() == ' ') host.erase(host.begin());
    if (host.empty()) {
        SetWindowTextW(g.lblStatus, L"请输入 Mac 的局域网 IP / .local 主机名，或从上方列表双击选择");
        return;
    }

    int portInt = _wtoi(getWindowTextW(g.editPort).c_str());
    if (portInt <= 0 || portInt > 65535) portInt = LD_DEFAULT_PORT;
    uint16_t port = static_cast<uint16_t>(portInt);

    std::string pin = wideToUtf8(getWindowTextW(g.editPin));
    bool trust = (SendMessageW(g.chkTrust, BM_GETCHECK, 0, 0) == BST_CHECKED);
    int rateIdx = static_cast<int>(SendMessageW(g.comboBitrate, CB_GETCURSEL, 0, 0));
    int bitrate = (rateIdx >= 0 && rateIdx < static_cast<int>(std::size(kBitrates))) ? kBitrates[rateIdx] : 20;
    int fpsIdx = static_cast<int>(SendMessageW(g.comboFps, CB_GETCURSEL, 0, 0));
    int fps = (fpsIdx == 1) ? 30 : 60;
    bool audioEn = (SendMessageW(g.chkAudio, BM_GETCHECK, 0, 0) == BST_CHECKED);
    g.swapCtrlCmd = (SendMessageW(g.chkSwapCmd, BM_GETCHECK, 0, 0) == BST_CHECKED);

    g.currentBitrateMbps = bitrate;
    g.currentFps = fps;
    g.config.lastHost = host;
    g.config.lastPort = port;
    g.config.bitrateMbps = bitrate;
    g.config.fps = fps;
    g.config.audioEnabled = audioEn;
    g.config.swapCtrlCmd = g.swapCtrlCmd;
    g.config.trustThisDevice = trust;
    ConfigStore::save(g.config);

    g.activeHostKey = "host:" + host + ":" + std::to_string(port);
    setLauncherConnectingUi(true, L"正在通过 TLS 1.2 连接 " + utf8ToWide(host) + L"...");

    g.client = std::make_unique<TLSClient>();
    g.decodedFrames.store(0);
    g.rxBytes.store(0);
    g.lastRttMs.store(0);

    // Determine primary monitor resolution for adaptive virtual display hint
    int monW = GetSystemMetrics(SM_CXSCREEN);
    int monH = GetSystemMetrics(SM_CYSCREEN);

    g.client->onWelcome = [](const WelcomeInfo& info) {
        PostMessageW(g.launcherHwnd, WM_APP_WELCOME, 0, reinterpret_cast<LPARAM>(new WelcomeInfo(info)));
    };
    g.client->onDisconnected = [](const std::string& reason) {
        HWND target = g.sessionHwnd ? g.sessionHwnd : g.launcherHwnd;
        if (target) {
            PostMessageW(target, WM_APP_DISCONNECTED, 0, reinterpret_cast<LPARAM>(new std::string(reason)));
        }
    };
    g.client->onRttUpdated = [](double ms) {
        g.lastRttMs.store(static_cast<int>(ms + 0.5));
    };
    g.client->onClipboard = [](uint8_t kind, const std::vector<uint8_t>& content) {
        if (kind == LDClipboardText && g.sessionHwnd) {
            std::string txt(reinterpret_cast<const char*>(content.data()), content.size());
            PostMessageW(g.sessionHwnd, WM_APP_CLIPBOARD_RX, 0, reinterpret_cast<LPARAM>(new std::string(std::move(txt))));
        }
    };

    ConnectOptions opts;
    opts.host = host;
    opts.port = port;
    opts.pin = pin;
    opts.clientId = g.config.clientId;
    opts.clientName = TLSClient::localHostName();
    opts.trustToken = g.config.trustTokenFor(g.activeHostKey);
    opts.trustThisDevice = trust;
    opts.bitrateMbps = bitrate;
    opts.fps = fps;
    opts.audioEnabled = audioEn;
    opts.clientPixelWidth = std::max(1280, monW);
    opts.clientPixelHeight = std::max(800, monH);

    // Connect off the UI thread so the window never freezes during TCP/TLS handshake
    std::thread([opts]() {
        std::string err;
        if (!g.client->connect(opts, err)) {
            if (g.launcherHwnd) {
                PostMessageW(g.launcherHwnd, WM_APP_DISCONNECTED, 0, reinterpret_cast<LPARAM>(new std::string(err)));
            }
        }
    }).detach();
}

void openSessionWindow(const WelcomeInfo& info) {
    ShowWindow(g.launcherHwnd, SW_HIDE);

    int winW = scaleDpi(1280, g.launcherHwnd);
    int winH = scaleDpi(800, g.launcherHwnd);
    std::wstring title = L"LanDesk · " + utf8ToWide(info.hostName);

    g.sessionHwnd = CreateWindowExW(
        0, L"LanDeskSessionWindow", title.c_str(),
        WS_OVERLAPPEDWINDOW | WS_VISIBLE,
        CW_USEDEFAULT, CW_USEDEFAULT, winW, winH,
        nullptr, nullptr, g.hInst, nullptr
    );
    SendMessageW(g.sessionHwnd, WM_SETICON, ICON_BIG, reinterpret_cast<LPARAM>(g.appIcon));
    SendMessageW(g.sessionHwnd, WM_SETICON, ICON_SMALL, reinterpret_cast<LPARAM>(g.appIcon));

    layoutSessionControls(g.sessionHwnd);

    RECT vrc{};
    GetClientRect(g.videoHwnd, &vrc);
    g.renderer = std::make_unique<D3D11Renderer>();
    if (!g.renderer->init(g.videoHwnd, std::max(1L, vrc.right - vrc.left), std::max(1L, vrc.bottom - vrc.top))) {
        teardownSession(true, L"Direct3D 11 初始化失败");
        return;
    }
    if (info.screenWidth > 0 && info.screenHeight > 0) {
        g.renderer->setRemoteResolution(static_cast<UINT>(info.screenWidth), static_cast<UINT>(info.screenHeight));
    }

    g.decoder = std::make_unique<VideoDecoder>();
    std::string decErr;
    if (!g.decoder->init(g.renderer.get(), decErr)) {
        teardownSession(true, utf8ToWide(decErr));
        return;
    }
    g.decoder->onFrameDecoded = [](UINT w, UINT h, bool hw) {
        (void)w; (void)h;
        g.lastHwDecode.store(hw);
        g.decodedFrames.fetch_add(1);
    };

    g.audio = std::make_unique<AudioPlayer>();
    g.audio->start();

    g.clipboard.attach(g.sessionHwnd);
    g.clipboard.onLocalTextChanged = [](const std::string& utf8) {
        if (g.client && g.client->isAuthenticated()) {
            std::vector<uint8_t> bytes(utf8.begin(), utf8.end());
            g.client->sendClipboard(LDClipboardText, bytes);
        }
    };

    // Wire incoming media & subsequent Welcome (e.g. display switch / virtual screen toggle)
    g.client->onVideoConfig = [](const std::vector<uint8_t>& cfg) {
        if (g.decoder) g.decoder->applyConfig(cfg);
    };
    g.client->onVideoFrame = [](const std::vector<uint8_t>& frame, bool isKey, uint32_t tsMs) {
        g.rxBytes.fetch_add(frame.size());
        if (g.decoder) g.decoder->decodeFrame(frame, isKey, tsMs);
    };
    g.client->onAudioPCM = [](const std::vector<uint8_t>& pcm, uint32_t tsMs) {
        (void)tsMs;
        if (g.audio) g.audio->enqueuePcm48kStereoInt16(pcm.data(), pcm.size());
    };
    g.client->onWelcome = [](const WelcomeInfo& nextInfo) {
        if (g.sessionHwnd) {
            PostMessageW(g.sessionHwnd, WM_APP_WELCOME, 0, reinterpret_cast<LPARAM>(new WelcomeInfo(nextInfo)));
        }
    };

    // Send Welcome UI update & force keyframe right after decoder is ready
    PostMessageW(g.sessionHwnd, WM_APP_WELCOME, 0, reinterpret_cast<LPARAM>(new WelcomeInfo(info)));
    g.client->requestKeyframe();
    SetFocus(g.videoHwnd);
}

LRESULT CALLBACK LauncherWndProc(HWND hwnd, UINT msg, WPARAM wParam, LPARAM lParam) {
    switch (msg) {
        case WM_CREATE: {
            g.lblDiscovered = CreateWindowW(L"STATIC", L"局域网发现的 Mac（双击选择）：", WS_CHILD | WS_VISIBLE,
                                            0, 0, 260, 20, hwnd, nullptr, g.hInst, nullptr);
            g.btnRefresh = CreateWindowW(L"BUTTON", L"刷新局域网", WS_CHILD | WS_VISIBLE | BS_PUSHBUTTON,
                                         0, 0, 100, 28, hwnd, reinterpret_cast<HMENU>(IDC_BTN_REFRESH), g.hInst, nullptr);
            g.listHosts = CreateWindowExW(WS_EX_CLIENTEDGE, L"LISTBOX", nullptr,
                                          WS_CHILD | WS_VISIBLE | LBS_NOTIFY | WS_VSCROLL,
                                          0, 0, 300, 100, hwnd, reinterpret_cast<HMENU>(IDC_HOST_LIST), g.hInst, nullptr);

            g.lblAddress = CreateWindowW(L"STATIC", L"被控端 Mac 地址（局域网 IP / .local / Tailscale IP）与端口：", WS_CHILD | WS_VISIBLE,
                                         0, 0, 420, 20, hwnd, nullptr, g.hInst, nullptr);
            g.editHost = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", utf8ToWide(g.config.lastHost).c_str(),
                                         WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
                                         0, 0, 260, 26, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_HOST), g.hInst, nullptr);
            std::wstring portW = std::to_wstring(g.config.lastPort ? g.config.lastPort : 47890);
            g.editPort = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", portW.c_str(),
                                         WS_CHILD | WS_VISIBLE | ES_NUMBER | ES_CENTER,
                                         0, 0, 80, 26, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_PORT), g.hInst, nullptr);

            g.lblPin = CreateWindowW(L"STATIC", L"6 位配对码（留空可向被控端发起弹窗审批）：", WS_CHILD | WS_VISIBLE,
                                     0, 0, 380, 20, hwnd, nullptr, g.hInst, nullptr);
            g.editPin = CreateWindowExW(WS_EX_CLIENTEDGE, L"EDIT", L"",
                                        WS_CHILD | WS_VISIBLE | ES_AUTOHSCROLL,
                                        0, 0, 220, 26, hwnd, reinterpret_cast<HMENU>(IDC_EDIT_PIN), g.hInst, nullptr);
            g.chkTrust = CreateWindowW(L"BUTTON", L"始终信任此设备", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                       0, 0, 140, 26, hwnd, reinterpret_cast<HMENU>(IDC_CHK_TRUST), g.hInst, nullptr);
            SendMessageW(g.chkTrust, BM_SETCHECK, g.config.trustThisDevice ? BST_CHECKED : BST_UNCHECKED, 0);

            g.lblQuality = CreateWindowW(L"STATIC", L"画质码率、帧率与音频：", WS_CHILD | WS_VISIBLE,
                                         0, 0, 300, 20, hwnd, nullptr, g.hInst, nullptr);
            g.comboBitrate = CreateWindowW(L"COMBOBOX", nullptr, WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST,
                                           0, 0, 120, 160, hwnd, reinterpret_cast<HMENU>(IDC_COMBO_BITRATE), g.hInst, nullptr);
            for (const auto* lbl : kBitrateLabels) {
                SendMessageW(g.comboBitrate, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl));
            }
            SendMessageW(g.comboBitrate, CB_SETCURSEL, bitrateIndexFromMbps(g.config.bitrateMbps), 0);

            g.comboFps = CreateWindowW(L"COMBOBOX", nullptr, WS_CHILD | WS_VISIBLE | CBS_DROPDOWNLIST,
                                       0, 0, 100, 120, hwnd, reinterpret_cast<HMENU>(IDC_COMBO_FPS), g.hInst, nullptr);
            SendMessageW(g.comboFps, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"60 fps (丝滑)"));
            SendMessageW(g.comboFps, CB_ADDSTRING, 0, reinterpret_cast<LPARAM>(L"30 fps (省电)"));
            SendMessageW(g.comboFps, CB_SETCURSEL, (g.config.fps == 30) ? 1 : 0, 0);

            g.chkAudio = CreateWindowW(L"BUTTON", L"同步系统声音", WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                       0, 0, 120, 26, hwnd, reinterpret_cast<HMENU>(IDC_CHK_AUDIO), g.hInst, nullptr);
            SendMessageW(g.chkAudio, BM_SETCHECK, g.config.audioEnabled ? BST_CHECKED : BST_UNCHECKED, 0);

            g.chkSwapCmd = CreateWindowW(L"BUTTON", L"将 Windows Ctrl 映射为 Mac ⌘ (Ctrl+C/V 直接可用)",
                                         WS_CHILD | WS_VISIBLE | BS_AUTOCHECKBOX,
                                         0, 0, 420, 26, hwnd, reinterpret_cast<HMENU>(IDC_CHK_SWAP_CMD), g.hInst, nullptr);
            SendMessageW(g.chkSwapCmd, BM_SETCHECK, g.config.swapCtrlCmd ? BST_CHECKED : BST_UNCHECKED, 0);

            g.btnConnect = CreateWindowW(L"BUTTON", L"连接 Mac", WS_CHILD | WS_VISIBLE | BS_DEFPUSHBUTTON,
                                         0, 0, 420, 38, hwnd, reinterpret_cast<HMENU>(IDC_BTN_CONNECT), g.hInst, nullptr);
            g.lblStatus = CreateWindowW(L"STATIC", L"正在扫描同一局域网下的 Mac...",
                                        WS_CHILD | WS_VISIBLE | SS_LEFT,
                                        0, 0, 420, 38, hwnd, reinterpret_cast<HMENU>(IDC_LBL_STATUS), g.hInst, nullptr);

            EnumChildWindows(hwnd, [](HWND child, LPARAM lp) -> BOOL {
                SendMessageW(child, WM_SETFONT, lp, TRUE);
                return TRUE;
            }, reinterpret_cast<LPARAM>(g.uiFont));

            layoutLauncherControls(hwnd);
            return 0;
        }

        case WM_SIZE:
            layoutLauncherControls(hwnd);
            return 0;

        case WM_COMMAND: {
            int id = LOWORD(wParam);
            int code = HIWORD(wParam);
            if (id == IDC_BTN_REFRESH) {
                g.mdns.refreshNow();
                SetWindowTextW(g.lblStatus, L"已发送局域网 Bonjour 探测请求...");
            } else if (id == IDC_HOST_LIST && (code == LBN_SELCHANGE || code == LBN_DBLCLK)) {
                int sel = static_cast<int>(SendMessageW(g.listHosts, LB_GETCURSEL, 0, 0));
                if (sel >= 0 && sel < static_cast<int>(g.discovered.size())) {
                    const auto& d = g.discovered[static_cast<size_t>(sel)];
                    SetWindowTextW(g.editHost, utf8ToWide(d.connectHost()).c_str());
                    SetWindowTextW(g.editPort, std::to_wstring(d.port ? d.port : 47890).c_str());
                    if (code == LBN_DBLCLK) startConnectFlow();
                }
            } else if (id == IDC_BTN_CONNECT) {
                startConnectFlow();
            }
            return 0;
        }

        case WM_APP_HOSTS_UPDATED: {
            std::unique_ptr<std::vector<DiscoveredMac>> list(reinterpret_cast<std::vector<DiscoveredMac>*>(lParam));
            if (!list) return 0;
            g.discovered = std::move(*list);
            SendMessageW(g.listHosts, LB_RESETCONTENT, 0, 0);
            for (const auto& d : g.discovered) {
                std::wstring lbl = utf8ToWide(d.displayLabel());
                SendMessageW(g.listHosts, LB_ADDSTRING, 0, reinterpret_cast<LPARAM>(lbl.c_str()));
            }
            if (!g.discovered.empty() && getWindowTextW(g.editHost).empty()) {
                SetWindowTextW(g.editHost, utf8ToWide(g.discovered[0].connectHost()).c_str());
                SetWindowTextW(g.editPort, std::to_wstring(g.discovered[0].port ? g.discovered[0].port : 47890).c_str());
            }
            if (!g.client || !g.client->isConnected()) {
                std::wstring msgText = g.discovered.empty()
                    ? L"暂未发现局域网主机，可直接输入 IP、.local 或 Tailscale 地址连接"
                    : L"已发现 " + std::to_wstring(g.discovered.size()) + L" 台 Mac，双击列表或点击连接";
                SetWindowTextW(g.lblStatus, msgText.c_str());
            }
            return 0;
        }

        case WM_APP_WELCOME: {
            std::unique_ptr<WelcomeInfo> info(reinterpret_cast<WelcomeInfo*>(lParam));
            if (!info) return 0;
            if (info->pendingApproval) {
                setLauncherConnectingUi(true, L"已发送连接请求，请在被控端 Mac 上点击「允许一次」或「始终信任」...");
                return 0;
            }
            if (!info->ok) {
                std::wstring err = info->error.empty() ? L"连接被拒绝" : utf8ToWide(info->error);
                if (g.client) g.client->disconnect();
                setLauncherConnectingUi(false, err);
                return 0;
            }
            if (!info->trustToken.empty() && !g.activeHostKey.empty()) {
                g.config.trustTokens[g.activeHostKey] = info->trustToken;
                ConfigStore::save(g.config);
            }
            openSessionWindow(*info);
            return 0;
        }

        case WM_APP_DISCONNECTED: {
            std::unique_ptr<std::string> reason(reinterpret_cast<std::string*>(lParam));
            std::wstring msgW = (reason && !reason->empty()) ? utf8ToWide(*reason) : L"连接已断开";
            teardownSession(true, msgW);
            return 0;
        }

        case WM_CLOSE:
            DestroyWindow(hwnd);
            return 0;

        case WM_DESTROY:
            teardownSession(false, L"");
            g.mdns.stop();
            PostQuitMessage(0);
            return 0;

        default:
            return DefWindowProcW(hwnd, msg, wParam, lParam);
    }
}

} // namespace

int WINAPI wWinMain(HINSTANCE hInst, HINSTANCE, PWSTR, int nCmdShow) {
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);
    WSADATA wsa{};
    WSAStartup(MAKEWORD(2, 2), &wsa);

    INITCOMMONCONTROLSEX icc{ sizeof(icc), ICC_STANDARD_CLASSES };
    InitCommonControlsEx(&icc);

    g.hInst = hInst;
    g.config = ConfigStore::load();
    g.appIcon = LoadIconW(hInst, MAKEINTRESOURCEW(kAppIconId));

    WNDCLASSEXW wcLaunch{ sizeof(wcLaunch) };
    wcLaunch.lpfnWndProc = LauncherWndProc;
    wcLaunch.hInstance = hInst;
    wcLaunch.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wcLaunch.hbrBackground = reinterpret_cast<HBRUSH>(COLOR_WINDOW + 1);
    wcLaunch.hIcon = g.appIcon;
    wcLaunch.hIconSm = g.appIcon;
    wcLaunch.lpszClassName = L"LanDeskLauncher";
    RegisterClassExW(&wcLaunch);

    WNDCLASSEXW wcSession{ sizeof(wcSession) };
    wcSession.lpfnWndProc = SessionWndProc;
    wcSession.hInstance = hInst;
    wcSession.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wcSession.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    wcSession.hIcon = g.appIcon;
    wcSession.hIconSm = g.appIcon;
    wcSession.lpszClassName = L"LanDeskSessionWindow";
    RegisterClassExW(&wcSession);

    WNDCLASSEXW wcVideo{ sizeof(wcVideo) };
    wcVideo.style = CS_DBLCLKS;
    wcVideo.lpfnWndProc = VideoWndProc;
    wcVideo.hInstance = hInst;
    wcVideo.hCursor = LoadCursorW(nullptr, IDC_ARROW);
    wcVideo.hbrBackground = reinterpret_cast<HBRUSH>(GetStockObject(BLACK_BRUSH));
    wcVideo.lpszClassName = L"LanDeskVideoCanvas";
    RegisterClassExW(&wcVideo);

    g.launcherHwnd = CreateWindowExW(
        0, L"LanDeskLauncher", L"LanDesk v2.0 · Windows 连接 Mac",
        WS_OVERLAPPED | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX,
        CW_USEDEFAULT, CW_USEDEFAULT, 520, 470,
        nullptr, nullptr, hInst, nullptr
    );

    // Resize launcher window respecting monitor DPI
    int lw = scaleDpi(520, g.launcherHwnd);
    int lh = scaleDpi(490, g.launcherHwnd);
    g.uiFont = CreateFontW(-scaleDpi(14, g.launcherHwnd), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                           DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                           DEFAULT_PITCH | FF_SWISS, L"Microsoft YaHei UI");
    g.hudFont = CreateFontW(-scaleDpi(13, g.launcherHwnd), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                            DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS, CLEARTYPE_QUALITY,
                            DEFAULT_PITCH | FF_SWISS, L"Microsoft YaHei UI");

    SetWindowPos(g.launcherHwnd, nullptr, 0, 0, lw, lh, SWP_NOMOVE | SWP_NOZORDER);
    EnumChildWindows(g.launcherHwnd, [](HWND child, LPARAM lp) -> BOOL {
        SendMessageW(child, WM_SETFONT, lp, TRUE);
        return TRUE;
    }, reinterpret_cast<LPARAM>(g.uiFont));
    layoutLauncherControls(g.launcherHwnd);

    g.mdns.onHostsUpdated = [](const std::vector<DiscoveredMac>& list) {
        if (g.launcherHwnd) {
            PostMessageW(g.launcherHwnd, WM_APP_HOSTS_UPDATED, 0,
                         reinterpret_cast<LPARAM>(new std::vector<DiscoveredMac>(list)));
        }
    };
    g.mdns.start();

    ShowWindow(g.launcherHwnd, nCmdShow);
    UpdateWindow(g.launcherHwnd);

    MSG msg{};
    while (GetMessageW(&msg, nullptr, 0, 0) > 0) {
        if (g.launcherHwnd && IsWindowVisible(g.launcherHwnd) && IsDialogMessageW(g.launcherHwnd, &msg)) {
            continue;
        }
        TranslateMessage(&msg);
        DispatchMessageW(&msg);
    }

    if (g.uiFont) DeleteObject(g.uiFont);
    if (g.hudFont) DeleteObject(g.hudFont);
    CoUninitialize();
    return static_cast<int>(msg.wParam);
}
