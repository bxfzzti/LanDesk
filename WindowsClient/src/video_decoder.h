#pragma once

#include <atomic>
#include <cstdint>
#include <functional>
#include <mutex>
#include <string>
#include <vector>

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <windows.h>
#include <mfidl.h>
#include <mftransform.h>
#include <wrl/client.h>

namespace landesk {

class D3D11Renderer;

class VideoDecoder {
public:
    VideoDecoder() = default;
    ~VideoDecoder();

    VideoDecoder(const VideoDecoder&) = delete;
    VideoDecoder& operator=(const VideoDecoder&) = delete;

    // renderer may be nullptr in headless unit tests (returns NV12 bytes via onCpuFrame)
    bool init(D3D11Renderer* renderer, std::string& outError);
    void shutdown();

    void applyConfig(const std::vector<uint8_t>& configData);
    bool decodeFrame(const std::vector<uint8_t>& avccFrame, bool isKeyframe, uint32_t tsMs);
    void flush();

    bool usingHardwareDecode() const { return hardwareDecode_.load(); }
    UINT activeWidth() const { return activeW_.load(); }
    UINT activeHeight() const { return activeH_.load(); }

    // Optional hook for unit testing / telemetry
    std::function<void(UINT width, UINT height, bool hardware)> onFrameDecoded;

private:
    bool configureInputType();
    bool selectNv12OutputType();
    bool updateOutputFormat();
    void drainOutputs();

    std::mutex mutex_;
    bool mfStarted_ = false;
    D3D11Renderer* renderer_ = nullptr;

    Microsoft::WRL::ComPtr<IMFTransform> mft_;
    Microsoft::WRL::ComPtr<IMFDXGIDeviceManager> dxgiMgr_;

    std::vector<uint8_t> sps_;
    std::vector<uint8_t> pps_;
    bool needSpsPps_ = true;

    std::atomic<bool> hardwareDecode_{ false };
    std::atomic<UINT> activeW_{ 0 };
    std::atomic<UINT> activeH_{ 0 };
    UINT texW_ = 0;
    UINT texH_ = 0;
    UINT defaultStride_ = 0;
};

} // namespace landesk
