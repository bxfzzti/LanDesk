#include "d3d11_renderer.h"

#include <d3d10.h>
#include <d3dcompiler.h>
#include <algorithm>
#include <cstring>
#include <vector>

using Microsoft::WRL::ComPtr;

namespace landesk {

namespace {

const char* kVertexShaderSrc = R"(
struct VSOut {
    float4 pos : SV_POSITION;
    float2 uv  : TEXCOORD0;
};
VSOut main(uint id : SV_VertexID) {
    float2 quad[4] = {
        float2(-1.0,  1.0),
        float2( 1.0,  1.0),
        float2(-1.0, -1.0),
        float2( 1.0, -1.0)
    };
    float2 tex[4] = {
        float2(0.0, 0.0),
        float2(1.0, 0.0),
        float2(0.0, 1.0),
        float2(1.0, 1.0)
    };
    VSOut o;
    o.pos = float4(quad[id], 0.0, 1.0);
    o.uv  = tex[id];
    return o;
}
)";

// ITU-R BT.709 video-range NV12 -> sRGB
const char* kPixelShaderSrc = R"(
Texture2D<float>  texY  : register(t0);
Texture2D<float2> texUV : register(t1);
SamplerState      samp  : register(s0);

cbuffer Params : register(b0) {
    float2 uvScale;
    float2 pad;
};

float4 main(float4 pos : SV_POSITION, float2 uv : TEXCOORD0) : SV_TARGET {
    float2 suv = uv * uvScale;
    float y = (texY.Sample(samp, suv) - (16.0 / 255.0)) * (255.0 / 219.0);
    float2 uvRaw = texUV.Sample(samp, suv) - float2(128.0 / 255.0, 128.0 / 255.0);
    float u = uvRaw.x * (255.0 / 224.0);
    float v = uvRaw.y * (255.0 / 224.0);

    float r = saturate(y + 1.5748 * v);
    float g = saturate(y - 0.187324 * u - 0.468124 * v);
    float b = saturate(y + 1.8556 * u);
    return float4(r, g, b, 1.0);
}
)";

struct alignas(16) ShaderParams {
    float uvScaleX;
    float uvScaleY;
    float pad0;
    float pad1;
};

} // namespace

D3D11Renderer::~D3D11Renderer() {
    shutdown();
}

bool D3D11Renderer::init(HWND hwnd, int width, int height) {
    std::lock_guard<std::mutex> lk(mutex_);
    hwnd_ = hwnd;
    viewW_ = std::max(1, width);
    viewH_ = std::max(1, height);

    UINT flags = D3D11_CREATE_DEVICE_BGRA_SUPPORT | D3D11_CREATE_DEVICE_VIDEO_SUPPORT;
    D3D_FEATURE_LEVEL flOut = D3D_FEATURE_LEVEL_11_0;
    D3D_FEATURE_LEVEL levels[] = { D3D_FEATURE_LEVEL_11_1, D3D_FEATURE_LEVEL_11_0 };

    HRESULT hr = D3D11CreateDevice(
        nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, flags,
        levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
        &device_, &flOut, &ctx_
    );
    if (FAILED(hr)) {
        hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
            &device_, &flOut, &ctx_
        );
    }
    if (FAILED(hr)) {
        hr = D3D11CreateDevice(
            nullptr, D3D_DRIVER_TYPE_WARP, nullptr, D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            levels, ARRAYSIZE(levels), D3D11_SDK_VERSION,
            &device_, &flOut, &ctx_
        );
    }
    if (FAILED(hr) || !device_ || !ctx_) return false;

    ComPtr<ID3D10Multithread> mt;
    if (SUCCEEDED(device_.As(&mt)) && mt) {
        mt->SetMultithreadProtected(TRUE);
    }

    UINT fmtSupport = 0;
    if (SUCCEEDED(device_->CheckFormatSupport(DXGI_FORMAT_NV12, &fmtSupport))) {
        supportsNv12Srv_ = ((fmtSupport & D3D11_FORMAT_SUPPORT_TEXTURE2D) != 0) &&
                           ((fmtSupport & D3D11_FORMAT_SUPPORT_SHADER_SAMPLE) != 0);
    }

    if (!createShadersAndState()) return false;
    if (!ensureSwapChain(viewW_, viewH_)) return false;
    return true;
}

void D3D11Renderer::shutdown() {
    std::lock_guard<std::mutex> lk(mutex_);
    gpuReadStaging_.Reset();
    splitUVTex_.Reset();
    splitYTex_.Reset();
    uvSrv_.Reset();
    ySrv_.Reset();
    nv12Tex_.Reset();
    constBuf_.Reset();
    sampler_.Reset();
    ps_.Reset();
    vs_.Reset();
    rtv_.Reset();
    swapChain_.Reset();
    ctx_.Reset();
    device_.Reset();
    texW_ = 0;
    texH_ = 0;
}

bool D3D11Renderer::createShadersAndState() {
    ComPtr<ID3DBlob> vsBlob, psBlob, errBlob;
    HRESULT hr = D3DCompile(
        kVertexShaderSrc, std::strlen(kVertexShaderSrc), nullptr, nullptr, nullptr,
        "main", "vs_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &vsBlob, &errBlob
    );
    if (FAILED(hr)) return false;

    hr = D3DCompile(
        kPixelShaderSrc, std::strlen(kPixelShaderSrc), nullptr, nullptr, nullptr,
        "main", "ps_5_0", D3DCOMPILE_OPTIMIZATION_LEVEL3, 0, &psBlob, &errBlob
    );
    if (FAILED(hr)) return false;

    if (FAILED(device_->CreateVertexShader(vsBlob->GetBufferPointer(), vsBlob->GetBufferSize(), nullptr, &vs_))) {
        return false;
    }
    if (FAILED(device_->CreatePixelShader(psBlob->GetBufferPointer(), psBlob->GetBufferSize(), nullptr, &ps_))) {
        return false;
    }

    D3D11_SAMPLER_DESC samp{};
    samp.Filter = D3D11_FILTER_MIN_MAG_MIP_LINEAR;
    samp.AddressU = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp.AddressV = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp.AddressW = D3D11_TEXTURE_ADDRESS_CLAMP;
    samp.MaxLOD = D3D11_FLOAT32_MAX;
    if (FAILED(device_->CreateSamplerState(&samp, &sampler_))) return false;

    D3D11_BUFFER_DESC cb{};
    cb.ByteWidth = sizeof(ShaderParams);
    cb.Usage = D3D11_USAGE_DEFAULT;
    cb.BindFlags = D3D11_BIND_CONSTANT_BUFFER;
    if (FAILED(device_->CreateBuffer(&cb, nullptr, &constBuf_))) return false;

    return true;
}

bool D3D11Renderer::ensureSwapChain(int w, int h) {
    if (!hwnd_ || !device_) return false;
    rtv_.Reset();

    if (!swapChain_) {
        ComPtr<IDXGIDevice> dxgiDev;
        ComPtr<IDXGIAdapter> adapter;
        ComPtr<IDXGIFactory2> factory;
        if (FAILED(device_.As(&dxgiDev))) return false;
        if (FAILED(dxgiDev->GetAdapter(&adapter))) return false;
        if (FAILED(adapter->GetParent(IID_PPV_ARGS(&factory)))) return false;

        DXGI_SWAP_CHAIN_DESC1 sc{};
        sc.Width = static_cast<UINT>(w);
        sc.Height = static_cast<UINT>(h);
        sc.Format = DXGI_FORMAT_B8G8R8A8_UNORM;
        sc.SampleDesc.Count = 1;
        sc.BufferUsage = DXGI_USAGE_RENDER_TARGET_OUTPUT;
        sc.BufferCount = 2;
        sc.Scaling = DXGI_SCALING_STRETCH;
        sc.SwapEffect = DXGI_SWAP_EFFECT_FLIP_DISCARD;

        HRESULT hr = factory->CreateSwapChainForHwnd(device_.Get(), hwnd_, &sc, nullptr, nullptr, &swapChain_);
        if (FAILED(hr)) {
            sc.SwapEffect = DXGI_SWAP_EFFECT_DISCARD;
            sc.BufferCount = 1;
            hr = factory->CreateSwapChainForHwnd(device_.Get(), hwnd_, &sc, nullptr, nullptr, &swapChain_);
            if (FAILED(hr)) return false;
        }
        factory->MakeWindowAssociation(hwnd_, DXGI_MWA_NO_ALT_ENTER);
    } else {
        ctx_->OMSetRenderTargets(0, nullptr, nullptr);
        if (FAILED(swapChain_->ResizeBuffers(0, static_cast<UINT>(w), static_cast<UINT>(h), DXGI_FORMAT_UNKNOWN, 0))) {
            return false;
        }
    }

    ComPtr<ID3D11Texture2D> backBuf;
    if (FAILED(swapChain_->GetBuffer(0, IID_PPV_ARGS(&backBuf)))) return false;
    if (FAILED(device_->CreateRenderTargetView(backBuf.Get(), nullptr, &rtv_))) return false;
    return true;
}

void D3D11Renderer::resize(int width, int height) {
    std::lock_guard<std::mutex> lk(mutex_);
    int w = std::max(1, width);
    int h = std::max(1, height);
    if (w == viewW_ && h == viewH_ && rtv_) return;
    viewW_ = w;
    viewH_ = h;
    ensureSwapChain(w, h);
}

void D3D11Renderer::setFillScreen(bool fill) {
    fillScreen_.store(fill);
}

void D3D11Renderer::setRemoteResolution(UINT w, UINT h) {
    if (w > 0 && h > 0) {
        remoteW_.store(w);
        remoteH_.store(h);
    }
}

void D3D11Renderer::getVideoRect(RECT& outRect) const {
    UINT rw = remoteW_.load();
    UINT rh = remoteH_.load();
    int vw = viewW_;
    int vh = viewH_;

    if (fillScreen_.load() || rw == 0 || rh == 0 || vw <= 0 || vh <= 0) {
        outRect = { 0, 0, vw, vh };
        return;
    }

    double srcAspect = static_cast<double>(rw) / static_cast<double>(rh);
    double dstAspect = static_cast<double>(vw) / static_cast<double>(vh);

    int drawW = vw;
    int drawH = vh;
    if (dstAspect > srcAspect) {
        drawH = vh;
        drawW = std::max(1, static_cast<int>(vh * srcAspect + 0.5));
    } else {
        drawW = vw;
        drawH = std::max(1, static_cast<int>(vw / srcAspect + 0.5));
    }
    int left = (vw - drawW) / 2;
    int top = (vh - drawH) / 2;
    outRect = { left, top, left + drawW, top + drawH };
}

bool D3D11Renderer::ensureNv12ShaderTexture(UINT texW, UINT texH) {
    if (nv12Tex_ && texW_ == texW && texH_ == texH && ySrv_ && uvSrv_) return true;

    ySrv_.Reset();
    uvSrv_.Reset();
    nv12Tex_.Reset();
    splitYTex_.Reset();
    splitUVTex_.Reset();

    D3D11_TEXTURE2D_DESC td{};
    td.Width = texW;
    td.Height = texH;
    td.MipLevels = 1;
    td.ArraySize = 1;
    td.Format = DXGI_FORMAT_NV12;
    td.SampleDesc.Count = 1;
    td.Usage = D3D11_USAGE_DEFAULT;
    td.BindFlags = D3D11_BIND_SHADER_RESOURCE;

    if (FAILED(device_->CreateTexture2D(&td, nullptr, &nv12Tex_))) {
        return false;
    }

    D3D11_SHADER_RESOURCE_VIEW_DESC yDesc{};
    yDesc.Format = DXGI_FORMAT_R8_UNORM;
    yDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    yDesc.Texture2D.MipLevels = 1;
    if (FAILED(device_->CreateShaderResourceView(nv12Tex_.Get(), &yDesc, &ySrv_))) {
        nv12Tex_.Reset();
        return false;
    }

    D3D11_SHADER_RESOURCE_VIEW_DESC uvDesc{};
    uvDesc.Format = DXGI_FORMAT_R8G8_UNORM;
    uvDesc.ViewDimension = D3D11_SRV_DIMENSION_TEXTURE2D;
    uvDesc.Texture2D.MipLevels = 1;
    if (FAILED(device_->CreateShaderResourceView(nv12Tex_.Get(), &uvDesc, &uvSrv_))) {
        ySrv_.Reset();
        nv12Tex_.Reset();
        return false;
    }

    texW_ = texW;
    texH_ = texH;
    return true;
}

bool D3D11Renderer::ensureSplitYuvTextures(UINT texW, UINT texH) {
    if (splitYTex_ && splitUVTex_ && texW_ == texW && texH_ == texH && ySrv_ && uvSrv_) return true;

    ySrv_.Reset();
    uvSrv_.Reset();
    nv12Tex_.Reset();
    splitYTex_.Reset();
    splitUVTex_.Reset();

    D3D11_TEXTURE2D_DESC yd{};
    yd.Width = texW;
    yd.Height = texH;
    yd.MipLevels = 1;
    yd.ArraySize = 1;
    yd.Format = DXGI_FORMAT_R8_UNORM;
    yd.SampleDesc.Count = 1;
    yd.Usage = D3D11_USAGE_DEFAULT;
    yd.BindFlags = D3D11_BIND_SHADER_RESOURCE;
    if (FAILED(device_->CreateTexture2D(&yd, nullptr, &splitYTex_))) return false;

    D3D11_TEXTURE2D_DESC uvd = yd;
    uvd.Width = std::max(1u, texW / 2);
    uvd.Height = std::max(1u, texH / 2);
    uvd.Format = DXGI_FORMAT_R8G8_UNORM;
    if (FAILED(device_->CreateTexture2D(&uvd, nullptr, &splitUVTex_))) return false;

    if (FAILED(device_->CreateShaderResourceView(splitYTex_.Get(), nullptr, &ySrv_))) return false;
    if (FAILED(device_->CreateShaderResourceView(splitUVTex_.Get(), nullptr, &uvSrv_))) return false;

    texW_ = texW;
    texH_ = texH;
    return true;
}

bool D3D11Renderer::presentD3D11Texture(ID3D11Texture2D* srcTex, UINT subresource, UINT activeW, UINT activeH) {
    if (!srcTex) return false;
    std::lock_guard<std::mutex> lk(mutex_);
    if (!device_ || !ctx_ || !rtv_) return false;

    D3D11_TEXTURE2D_DESC srcDesc{};
    srcTex->GetDesc(&srcDesc);
    UINT texW = srcDesc.Width;
    UINT texH = srcDesc.Height;
    if (texW == 0 || texH == 0) return false;
    if (activeW == 0) activeW = texW;
    if (activeH == 0) activeH = texH;
    remoteW_.store(activeW);
    remoteH_.store(activeH);

    // Ensure source texture lives on same device
    ComPtr<ID3D11Device> srcDev;
    srcTex->GetDevice(&srcDev);
    if (srcDev.Get() != device_.Get()) {
        return false;
    }

    if (supportsNv12Srv_ && srcDesc.Format == DXGI_FORMAT_NV12 && ensureNv12ShaderTexture(texW, texH)) {
        ctx_->CopySubresourceRegion(nv12Tex_.Get(), 0, 0, 0, 0, srcTex, subresource, nullptr);
        drawCurrentTextures(texW, texH, activeW, activeH);
        return true;
    }

    // Fallback: stage to CPU if NV12 SRV isn't supported directly
    D3D11_TEXTURE2D_DESC stDesc = srcDesc;
    stDesc.MipLevels = 1;
    stDesc.ArraySize = 1;
    stDesc.Usage = D3D11_USAGE_STAGING;
    stDesc.BindFlags = 0;
    stDesc.CPUAccessFlags = D3D11_CPU_ACCESS_READ;
    stDesc.MiscFlags = 0;

    if (!gpuReadStaging_) {
        if (FAILED(device_->CreateTexture2D(&stDesc, nullptr, &gpuReadStaging_))) return false;
    } else {
        D3D11_TEXTURE2D_DESC cur{};
        gpuReadStaging_->GetDesc(&cur);
        if (cur.Width != stDesc.Width || cur.Height != stDesc.Height || cur.Format != stDesc.Format) {
            gpuReadStaging_.Reset();
            if (FAILED(device_->CreateTexture2D(&stDesc, nullptr, &gpuReadStaging_))) return false;
        }
    }
    ctx_->CopySubresourceRegion(gpuReadStaging_.Get(), 0, 0, 0, 0, srcTex, subresource, nullptr);
    D3D11_MAPPED_SUBRESOURCE mapped{};
    if (FAILED(ctx_->Map(gpuReadStaging_.Get(), 0, D3D11_MAP_READ, 0, &mapped))) return false;
    if (ensureSplitYuvTextures(texW, texH)) {
        const uint8_t* base = static_cast<const uint8_t*>(mapped.pData);
        ctx_->UpdateSubresource(splitYTex_.Get(), 0, nullptr, base, mapped.RowPitch, 0);
        ctx_->UpdateSubresource(splitUVTex_.Get(), 0, nullptr, base + static_cast<size_t>(mapped.RowPitch) * texH, mapped.RowPitch, 0);
        ctx_->Unmap(gpuReadStaging_.Get(), 0);
        drawCurrentTextures(texW, texH, activeW, activeH);
        return true;
    }
    ctx_->Unmap(gpuReadStaging_.Get(), 0);
    return false;
}

bool D3D11Renderer::presentNV12CpuBuffer(const uint8_t* nv12Data, UINT stride, UINT texH, UINT activeW, UINT activeH) {
    if (!nv12Data || stride == 0 || texH == 0) return false;
    std::lock_guard<std::mutex> lk(mutex_);
    if (!device_ || !ctx_ || !rtv_) return false;

    UINT texW = activeW > 0 ? activeW : stride;
    if (texW > stride) texW = stride;
    if (activeW == 0) activeW = texW;
    if (activeH == 0) activeH = texH;
    remoteW_.store(activeW);
    remoteH_.store(activeH);

    if (!ensureSplitYuvTextures(texW, texH)) return false;

    ctx_->UpdateSubresource(splitYTex_.Get(), 0, nullptr, nv12Data, stride, 0);
    const uint8_t* uvPtr = nv12Data + static_cast<size_t>(stride) * texH;
    ctx_->UpdateSubresource(splitUVTex_.Get(), 0, nullptr, uvPtr, stride, 0);

    drawCurrentTextures(texW, texH, activeW, activeH);
    return true;
}

void D3D11Renderer::drawCurrentTextures(UINT texW, UINT texH, UINT activeW, UINT activeH) {
    if (!rtv_ || !swapChain_ || !ySrv_ || !uvSrv_) return;

    float black[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    ctx_->ClearRenderTargetView(rtv_.Get(), black);

    RECT vr{};
    getVideoRect(vr);

    D3D11_VIEWPORT vp{};
    vp.TopLeftX = static_cast<float>(vr.left);
    vp.TopLeftY = static_cast<float>(vr.top);
    vp.Width = static_cast<float>(std::max(1L, vr.right - vr.left));
    vp.Height = static_cast<float>(std::max(1L, vr.bottom - vr.top));
    vp.MinDepth = 0.0f;
    vp.MaxDepth = 1.0f;

    ShaderParams sp{};
    sp.uvScaleX = static_cast<float>(activeW) / static_cast<float>(std::max(1u, texW));
    sp.uvScaleY = static_cast<float>(activeH) / static_cast<float>(std::max(1u, texH));
    ctx_->UpdateSubresource(constBuf_.Get(), 0, nullptr, &sp, 0, 0);

    ID3D11RenderTargetView* rtvs[] = { rtv_.Get() };
    ctx_->OMSetRenderTargets(1, rtvs, nullptr);
    ctx_->RSSetViewports(1, &vp);
    ctx_->IASetInputLayout(nullptr);
    ctx_->IASetPrimitiveTopology(D3D11_PRIMITIVE_TOPOLOGY_TRIANGLESTRIP);
    ctx_->VSSetShader(vs_.Get(), nullptr, 0);
    ctx_->PSSetShader(ps_.Get(), nullptr, 0);
    ID3D11Buffer* cbs[] = { constBuf_.Get() };
    ctx_->PSSetConstantBuffers(0, 1, cbs);
    ID3D11ShaderResourceView* srvs[] = { ySrv_.Get(), uvSrv_.Get() };
    ctx_->PSSetShaderResources(0, 2, srvs);
    ID3D11SamplerState* samps[] = { sampler_.Get() };
    ctx_->PSSetSamplers(0, 1, samps);

    ctx_->Draw(4, 0);

    ID3D11ShaderResourceView* nulls[2] = { nullptr, nullptr };
    ctx_->PSSetShaderResources(0, 2, nulls);

    swapChain_->Present(0, 0);
}

void D3D11Renderer::clearBlack() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (!rtv_ || !swapChain_ || !ctx_) return;
    float black[4] = { 0.0f, 0.0f, 0.0f, 1.0f };
    ctx_->OMSetRenderTargets(1, rtv_.GetAddressOf(), nullptr);
    ctx_->ClearRenderTargetView(rtv_.Get(), black);
    swapChain_->Present(1, 0);
}

} // namespace landesk
