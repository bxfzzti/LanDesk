#include "video_decoder.h"
#include "d3d11_renderer.h"
#include "protocol_core.h"

#include <codecapi.h>
#include <mfapi.h>
#include <mferror.h>
#include <wmcodecdsp.h>

#include <algorithm>
#include <cstring>

using Microsoft::WRL::ComPtr;

namespace landesk {

namespace {

constexpr CLSID kCLSID_CMSH264DecoderMFT = {
    0x62CE7E72, 0x4C71, 0x4d20, { 0xB1, 0x5D, 0x45, 0x28, 0x31, 0xA8, 0x7D, 0x9D }
};

} // namespace

VideoDecoder::~VideoDecoder() {
    shutdown();
}

bool VideoDecoder::init(D3D11Renderer* renderer, std::string& outError) {
    std::lock_guard<std::mutex> lk(mutex_);
    renderer_ = renderer;

    HRESULT hr = MFStartup(MF_VERSION);
    if (FAILED(hr)) {
        outError = "MFStartup 失败";
        return false;
    }
    mfStarted_ = true;

    hr = CoCreateInstance(kCLSID_CMSH264DecoderMFT, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&mft_));
    if (FAILED(hr) || !mft_) {
        // Fallback via MFTEnumEx
        MFT_REGISTER_TYPE_INFO inType{ MFMediaType_Video, MFVideoFormat_H264 };
        MFT_REGISTER_TYPE_INFO outType{ MFMediaType_Video, MFVideoFormat_NV12 };
        IMFActivate** activates = nullptr;
        UINT32 count = 0;
        hr = MFTEnumEx(
            MFT_CATEGORY_VIDEO_DECODER,
            MFT_ENUM_FLAG_SYNCMFT | MFT_ENUM_FLAG_HARDWARE | MFT_ENUM_FLAG_SORTANDFILTER,
            &inType, &outType, &activates, &count
        );
        if (SUCCEEDED(hr) && count > 0 && activates) {
            hr = activates[0]->ActivateObject(IID_PPV_ARGS(&mft_));
            for (UINT32 i = 0; i < count; ++i) activates[i]->Release();
            CoTaskMemFree(activates);
        }
    }

    if (!mft_) {
        outError = "未找到 Windows H.264 Media Foundation 解码器";
        return false;
    }

    // Bind D3D11 device manager if supported for hardware zero-copy decoding
    if (renderer_ && renderer_->device()) {
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft_->GetAttributes(&attrs)) && attrs) {
            UINT32 d3d11Aware = 0;
            if (SUCCEEDED(attrs->GetUINT32(MF_SA_D3D11_AWARE, &d3d11Aware)) && d3d11Aware != 0) {
                UINT resetToken = 0;
                if (SUCCEEDED(MFCreateDXGIDeviceManager(&resetToken, &dxgiMgr_)) && dxgiMgr_) {
                    if (SUCCEEDED(dxgiMgr_->ResetDevice(renderer_->device(), resetToken))) {
                        HRESULT mgrHr = mft_->ProcessMessage(
                            MFT_MESSAGE_SET_D3D_MANAGER,
                            reinterpret_cast<ULONG_PTR>(dxgiMgr_.Get())
                        );
                        if (SUCCEEDED(mgrHr)) {
                            hardwareDecode_.store(true);
                        }
                    }
                }
            }
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
    } else {
        ComPtr<IMFAttributes> attrs;
        if (SUCCEEDED(mft_->GetAttributes(&attrs)) && attrs) {
            attrs->SetUINT32(MF_LOW_LATENCY, TRUE);
        }
    }

    // Enable low-latency codec API if supported
    ComPtr<ICodecAPI> codecApi;
    if (SUCCEEDED(mft_.As(&codecApi)) && codecApi) {
        VARIANT v{};
        VariantInit(&v);
        v.vt = VT_BOOL;
        v.boolVal = VARIANT_TRUE;
        codecApi->SetValue(&CODECAPI_AVLowLatencyMode, &v);
    }

    if (!configureInputType() || !selectNv12OutputType()) {
        outError = "配置 H.264 / NV12 媒体类型失败";
        return false;
    }

    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_BEGIN_STREAMING, 0);
    mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_START_OF_STREAM, 0);
    return true;
}

void VideoDecoder::shutdown() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (mft_) {
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_OF_STREAM, 0);
        mft_->ProcessMessage(MFT_MESSAGE_NOTIFY_END_STREAMING, 0);
        mft_.Reset();
    }
    dxgiMgr_.Reset();
    if (mfStarted_) {
        MFShutdown();
        mfStarted_ = false;
    }
    sps_.clear();
    pps_.clear();
    needSpsPps_ = true;
}

bool VideoDecoder::configureInputType() {
    ComPtr<IMFMediaType> inType;
    if (FAILED(MFCreateMediaType(&inType))) return false;
    inType->SetGUID(MF_MT_MAJOR_TYPE, MFMediaType_Video);
    inType->SetGUID(MF_MT_SUBTYPE, MFVideoFormat_H264);
    inType->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    return SUCCEEDED(mft_->SetInputType(0, inType.Get(), 0));
}

bool VideoDecoder::selectNv12OutputType() {
    for (DWORD idx = 0; ; ++idx) {
        ComPtr<IMFMediaType> avail;
        HRESULT hr = mft_->GetOutputAvailableType(0, idx, &avail);
        if (FAILED(hr)) break;
        GUID sub{};
        if (SUCCEEDED(avail->GetGUID(MF_MT_SUBTYPE, &sub)) && sub == MFVideoFormat_NV12) {
            if (SUCCEEDED(mft_->SetOutputType(0, avail.Get(), 0))) {
                updateOutputFormat();
                return true;
            }
        }
    }
    return false;
}

bool VideoDecoder::updateOutputFormat() {
    ComPtr<IMFMediaType> outType;
    if (FAILED(mft_->GetOutputCurrentType(0, &outType)) || !outType) return false;

    UINT32 w = 0, h = 0;
    if (SUCCEEDED(MFGetAttributeSize(outType.Get(), MF_MT_FRAME_SIZE, &w, &h)) && w > 0 && h > 0) {
        texW_ = w;
        texH_ = h;
    }

    MFVideoArea area{};
    if (SUCCEEDED(outType->GetBlob(MF_MT_MINIMUM_DISPLAY_APERTURE, reinterpret_cast<UINT8*>(&area), sizeof(area), nullptr)) &&
        area.Area.cx > 0 && area.Area.cy > 0) {
        activeW_.store(static_cast<UINT>(area.Area.cx));
        activeH_.store(static_cast<UINT>(area.Area.cy));
    } else if (texW_ > 0 && texH_ > 0) {
        activeW_.store(texW_);
        activeH_.store(texH_);
    }

    UINT32 stride = 0;
    if (SUCCEEDED(outType->GetUINT32(MF_MT_DEFAULT_STRIDE, &stride)) && stride > 0) {
        defaultStride_ = stride;
    } else {
        defaultStride_ = texW_;
    }
    return true;
}

void VideoDecoder::applyConfig(const std::vector<uint8_t>& configData) {
    std::lock_guard<std::mutex> lk(mutex_);
    std::vector<uint8_t> newSps, newPps;
    if (parseVideoConfig(configData.data(), configData.size(), newSps, newPps)) {
        sps_ = std::move(newSps);
        pps_ = std::move(newPps);
        needSpsPps_ = true;
    }
}

bool VideoDecoder::decodeFrame(const std::vector<uint8_t>& avccFrame, bool isKeyframe, uint32_t tsMs) {
    std::lock_guard<std::mutex> lk(mutex_);
    if (!mft_) return false;

    bool injectSps = isKeyframe || needSpsPps_;
    std::vector<uint8_t> annexB = convertAvccFrameToAnnexB(
        avccFrame.data(), avccFrame.size(), isKeyframe, sps_, pps_, injectSps
    );
    if (annexB.empty()) return false;
    if (injectSps && !sps_.empty() && !pps_.empty()) {
        needSpsPps_ = false;
    }

    ComPtr<IMFMediaBuffer> inBuf;
    if (FAILED(MFCreateMemoryBuffer(static_cast<DWORD>(annexB.size()), &inBuf))) return false;
    BYTE* dst = nullptr;
    if (FAILED(inBuf->Lock(&dst, nullptr, nullptr))) return false;
    std::memcpy(dst, annexB.data(), annexB.size());
    inBuf->Unlock();
    inBuf->SetCurrentLength(static_cast<DWORD>(annexB.size()));

    ComPtr<IMFSample> inSample;
    if (FAILED(MFCreateSample(&inSample))) return false;
    inSample->AddBuffer(inBuf.Get());
    inSample->SetSampleTime(static_cast<LONGLONG>(tsMs) * 10000LL);

    HRESULT hr = mft_->ProcessInput(0, inSample.Get(), 0);
    if (hr == MF_E_NOTACCEPTING) {
        drainOutputs();
        hr = mft_->ProcessInput(0, inSample.Get(), 0);
    }
    if (FAILED(hr)) return false;

    drainOutputs();
    return true;
}

void VideoDecoder::flush() {
    std::lock_guard<std::mutex> lk(mutex_);
    if (!mft_) return;
    mft_->ProcessMessage(MFT_MESSAGE_COMMAND_DRAIN, 0);
    drainOutputs();
}

void VideoDecoder::drainOutputs() {
    while (true) {
        MFT_OUTPUT_STREAM_INFO info{};
        if (FAILED(mft_->GetOutputStreamInfo(0, &info))) break;

        ComPtr<IMFSample> outSample;
        bool mftProvidesSamples = ((info.dwFlags & MFT_OUTPUT_STREAM_PROVIDES_SAMPLES) != 0) ||
                                  ((info.dwFlags & MFT_OUTPUT_STREAM_CAN_PROVIDE_SAMPLES) != 0);

        MFT_OUTPUT_DATA_BUFFER outBuf{};
        outBuf.dwStreamID = 0;

        if (!mftProvidesSamples) {
            if (FAILED(MFCreateSample(&outSample))) break;
            DWORD cb = std::max<DWORD>(info.cbSize, std::max<DWORD>(65536u, defaultStride_ * texH_ * 3 / 2));
            ComPtr<IMFMediaBuffer> buf;
            if (FAILED(MFCreateMemoryBuffer(cb, &buf))) break;
            outSample->AddBuffer(buf.Get());
            outBuf.pSample = outSample.Get();
        }

        DWORD status = 0;
        HRESULT hr = mft_->ProcessOutput(0, 1, &outBuf, &status);
        if (outBuf.pEvents) outBuf.pEvents->Release();

        if (hr == MF_E_TRANSFORM_STREAM_CHANGE) {
            selectNv12OutputType();
            if (outBuf.pSample && mftProvidesSamples) outBuf.pSample->Release();
            continue;
        }
        if (hr == MF_E_TRANSFORM_NEED_MORE_INPUT || FAILED(hr)) {
            if (outBuf.pSample && mftProvidesSamples) outBuf.pSample->Release();
            break;
        }

        IMFSample* readySample = outBuf.pSample ? outBuf.pSample : outSample.Get();
        if (readySample) {
            ComPtr<IMFMediaBuffer> mediaBuf;
            if (SUCCEEDED(readySample->GetBufferByIndex(0, &mediaBuf)) && mediaBuf) {
                UINT aw = activeW_.load();
                UINT ah = activeH_.load();
                if (aw == 0) aw = texW_;
                if (ah == 0) ah = texH_;

                bool presented = false;
                ComPtr<IMFDXGIBuffer> dxgiBuf;
                if (SUCCEEDED(mediaBuf.As(&dxgiBuf)) && dxgiBuf) {
                    ComPtr<ID3D11Texture2D> tex;
                    UINT subres = 0;
                    if (SUCCEEDED(dxgiBuf->GetResource(IID_PPV_ARGS(&tex))) &&
                        SUCCEEDED(dxgiBuf->GetSubresourceIndex(&subres)) && tex) {
                        hardwareDecode_.store(true);
                        if (renderer_) {
                            presented = renderer_->presentD3D11Texture(tex.Get(), subres, aw, ah);
                        } else {
                            presented = true;
                        }
                    }
                }

                if (!presented) {
                    hardwareDecode_.store(false);
                    ComPtr<IMF2DBuffer> buf2d;
                    BYTE* ptr = nullptr;
                    LONG pitch = 0;
                    DWORD curLen = 0;
                    if (SUCCEEDED(mediaBuf.As(&buf2d)) && buf2d &&
                        SUCCEEDED(buf2d->Lock2D(&ptr, &pitch)) && ptr && pitch > 0) {
                        if (renderer_) {
                            presented = renderer_->presentNV12CpuBuffer(
                                ptr, static_cast<UINT>(pitch), texH_ > 0 ? texH_ : ah, aw, ah
                            );
                        } else {
                            presented = true;
                        }
                        buf2d->Unlock2D();
                    } else if (SUCCEEDED(mediaBuf->Lock(&ptr, nullptr, &curLen)) && ptr && curLen > 0) {
                        UINT stride = defaultStride_ > 0 ? defaultStride_ : (texW_ > 0 ? texW_ : aw);
                        UINT th = texH_ > 0 ? texH_ : ah;
                        if (renderer_ && stride * th * 3 / 2 <= curLen) {
                            presented = renderer_->presentNV12CpuBuffer(ptr, stride, th, aw, ah);
                        } else if (!renderer_) {
                            presented = true;
                        }
                        mediaBuf->Unlock();
                    }
                }

                if (presented && onFrameDecoded) {
                    onFrameDecoded(aw, ah, hardwareDecode_.load());
                }
            }
        }

        if (outBuf.pSample && mftProvidesSamples) {
            outBuf.pSample->Release();
        }
    }
}

} // namespace landesk
