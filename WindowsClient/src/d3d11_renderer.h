#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <windows.h>
#include <d3d11.h>
#include <dxgi1_2.h>
#include <wrl/client.h>

namespace landesk {

class D3D11Renderer {
public:
    D3D11Renderer() = default;
    ~D3D11Renderer();

    D3D11Renderer(const D3D11Renderer&) = delete;
    D3D11Renderer& operator=(const D3D11Renderer&) = delete;

    bool init(HWND hwnd, int width, int height);
    void shutdown();

    void resize(int width, int height);
    void setFillScreen(bool fill);
    bool fillScreen() const { return fillScreen_.load(); }

    ID3D11Device* device() const { return device_.Get(); }

    // Zero-CPU-copy GPU path from Media Foundation D3D11 decoder surface
    bool presentD3D11Texture(ID3D11Texture2D* srcTex, UINT subresource, UINT activeW, UINT activeH);
    // CPU NV12 upload fallback path
    bool presentNV12CpuBuffer(const uint8_t* nv12Data, UINT stride, UINT texH, UINT activeW, UINT activeH);

    void clearBlack();
    void getVideoRect(RECT& outRect) const;
    void setRemoteResolution(UINT w, UINT h);

private:
    bool createShadersAndState();
    bool ensureSwapChain(int w, int h);
    bool ensureNv12ShaderTexture(UINT texW, UINT texH);
    bool ensureSplitYuvTextures(UINT texW, UINT texH);
    void drawCurrentTextures(UINT texW, UINT texH, UINT activeW, UINT activeH);

    mutable std::mutex mutex_;
    HWND hwnd_ = nullptr;
    int viewW_ = 1280;
    int viewH_ = 720;
    std::atomic<UINT> remoteW_{ 1920 };
    std::atomic<UINT> remoteH_{ 1080 };
    std::atomic<bool> fillScreen_{ false };

    Microsoft::WRL::ComPtr<ID3D11Device> device_;
    Microsoft::WRL::ComPtr<ID3D11DeviceContext> ctx_;
    Microsoft::WRL::ComPtr<IDXGISwapChain1> swapChain_;
    Microsoft::WRL::ComPtr<ID3D11RenderTargetView> rtv_;

    Microsoft::WRL::ComPtr<ID3D11VertexShader> vs_;
    Microsoft::WRL::ComPtr<ID3D11PixelShader> ps_;
    Microsoft::WRL::ComPtr<ID3D11SamplerState> sampler_;
    Microsoft::WRL::ComPtr<ID3D11Buffer> constBuf_;

    // Shared NV12 shader resource path (preferred on GPU)
    bool supportsNv12Srv_ = false;
    UINT texW_ = 0;
    UINT texH_ = 0;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> nv12Tex_;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> ySrv_;
    Microsoft::WRL::ComPtr<ID3D11ShaderResourceView> uvSrv_;

    // Split R8 + R8G8 fallback path (e.g. WARP or driver without NV12 SRV)
    Microsoft::WRL::ComPtr<ID3D11Texture2D> splitYTex_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> splitUVTex_;
    Microsoft::WRL::ComPtr<ID3D11Texture2D> gpuReadStaging_;
};

} // namespace landesk
