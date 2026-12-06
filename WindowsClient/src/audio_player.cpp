#include "audio_player.h"

#ifndef WIN32_LEAN_AND_MEAN
#  define WIN32_LEAN_AND_MEAN
#endif
#ifndef NOMINMAX
#  define NOMINMAX
#endif
#include <windows.h>
#include <mmdeviceapi.h>
#include <audioclient.h>
#include <wrl/client.h>

#include <algorithm>
#include <chrono>
#include <cstring>

using Microsoft::WRL::ComPtr;

namespace landesk {

namespace {

constexpr size_t kMaxBufferedFrames = 6000; // ~125ms @ 48kHz

bool isFloat32Format(const WAVEFORMATEX* wf) {
    if (wf->wFormatTag == WAVE_FORMAT_IEEE_FLOAT) return true;
    if (wf->wFormatTag == WAVE_FORMAT_EXTENSIBLE && wf->cbSize >= 22) {
        const auto* ex = reinterpret_cast<const WAVEFORMATEXTENSIBLE*>(wf);
        return IsEqualGUID(ex->SubFormat, KSDATAFORMAT_SUBTYPE_IEEE_FLOAT) != 0;
    }
    return false;
}

} // namespace

AudioPlayer::~AudioPlayer() {
    stop();
}

void AudioPlayer::start() {
    if (running_.exchange(true)) return;
    pumpThread_ = std::thread(&AudioPlayer::pumpLoop, this);
}

void AudioPlayer::stop() {
    if (!running_.exchange(false)) return;
    if (pumpThread_.joinable()) {
        pumpThread_.join();
    }
    std::lock_guard<std::mutex> lk(mutex_);
    fifo_.clear();
    readPos_ = 0;
}

void AudioPlayer::enqueuePcm48kStereoInt16(const uint8_t* data, size_t len) {
    if (!running_.load() || !data || len < 4) return;
    size_t frames = len / 4;
    const int16_t* samples = reinterpret_cast<const int16_t*>(data);

    std::lock_guard<std::mutex> lk(mutex_);
    if (readPos_ > 0 && readPos_ * 2 >= fifo_.size()) {
        fifo_.erase(fifo_.begin(), fifo_.begin() + static_cast<ptrdiff_t>(readPos_ * 2));
        readPos_ = 0;
    }

    size_t curFrames = fifo_.size() / 2 - readPos_;
    if (curFrames + frames > kMaxBufferedFrames) {
        // Drop stale audio backlog to stay synced with low-latency video
        fifo_.clear();
        readPos_ = 0;
    }

    size_t base = fifo_.size();
    fifo_.resize(base + frames * 2);
    for (size_t i = 0; i < frames * 2; ++i) {
        fifo_[base + i] = static_cast<float>(samples[i]) / 32768.0f;
    }
}

void AudioPlayer::pumpLoop() {
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);

    ComPtr<IMMDeviceEnumerator> enumerator;
    ComPtr<IMMDevice> device;
    ComPtr<IAudioClient> client;
    ComPtr<IAudioRenderClient> render;

    WAVEFORMATEX* mixFmt = nullptr;
    if (FAILED(CoCreateInstance(__uuidof(MMDeviceEnumerator), nullptr, CLSCTX_ALL, IID_PPV_ARGS(&enumerator))) ||
        FAILED(enumerator->GetDefaultAudioEndpoint(eRender, eConsole, &device)) ||
        FAILED(device->Activate(__uuidof(IAudioClient), CLSCTX_ALL, nullptr, reinterpret_cast<void**>(client.GetAddressOf()))) ||
        FAILED(client->GetMixFormat(&mixFmt)) || !mixFmt) {
        if (mixFmt) CoTaskMemFree(mixFmt);
        CoUninitialize();
        return;
    }

    REFERENCE_TIME hnsBuffer = 400000; // 40ms
    if (FAILED(client->Initialize(AUDCLNT_SHAREMODE_SHARED, 0, hnsBuffer, 0, mixFmt, nullptr)) ||
        FAILED(client->GetService(IID_PPV_ARGS(&render)))) {
        CoTaskMemFree(mixFmt);
        CoUninitialize();
        return;
    }

    UINT32 bufFrames = 0;
    client->GetBufferSize(&bufFrames);
    DWORD devRate = mixFmt->nSamplesPerSec > 0 ? mixFmt->nSamplesPerSec : 48000;
    WORD devCh = mixFmt->nChannels > 0 ? mixFmt->nChannels : 2;
    bool devFloat = isFloat32Format(mixFmt);
    CoTaskMemFree(mixFmt);

    client->Start();

    double fracPos = 0.0;
    double step = 48000.0 / static_cast<double>(devRate);

    while (running_.load()) {
        UINT32 padding = 0;
        if (FAILED(client->GetCurrentPadding(&padding))) {
            break;
        }
        UINT32 avail = (bufFrames > padding) ? (bufFrames - padding) : 0;
        if (avail > 0) {
            BYTE* outBytes = nullptr;
            if (SUCCEEDED(render->GetBuffer(avail, &outBytes)) && outBytes) {
                std::lock_guard<std::mutex> lk(mutex_);
                size_t totalSrcFrames = fifo_.size() / 2;
                size_t availSrc = (totalSrcFrames > readPos_) ? (totalSrcFrames - readPos_) : 0;

                if (availSrc == 0) {
                    size_t bytesPerFrame = static_cast<size_t>(devCh) * (devFloat ? 4 : 2);
                    std::memset(outBytes, 0, static_cast<size_t>(avail) * bytesPerFrame);
                } else {
                    for (UINT32 i = 0; i < avail; ++i) {
                        size_t idx0 = readPos_ + static_cast<size_t>(fracPos);
                        float l = 0.0f, r = 0.0f;
                        if (idx0 + 1 < totalSrcFrames) {
                            double a = fracPos - static_cast<double>(static_cast<size_t>(fracPos));
                            float l0 = fifo_[idx0 * 2], r0 = fifo_[idx0 * 2 + 1];
                            float l1 = fifo_[(idx0 + 1) * 2], r1 = fifo_[(idx0 + 1) * 2 + 1];
                            l = static_cast<float>(l0 + (l1 - l0) * a);
                            r = static_cast<float>(r0 + (r1 - r0) * a);
                        } else if (idx0 < totalSrcFrames) {
                            l = fifo_[idx0 * 2];
                            r = fifo_[idx0 * 2 + 1];
                        }

                        if (devFloat) {
                            float* fOut = reinterpret_cast<float*>(outBytes) + static_cast<size_t>(i) * devCh;
                            if (devCh == 1) fOut[0] = 0.5f * (l + r);
                            else {
                                fOut[0] = l;
                                fOut[1] = r;
                                for (WORD c = 2; c < devCh; ++c) fOut[c] = 0.0f;
                            }
                        } else {
                            int16_t* sOut = reinterpret_cast<int16_t*>(outBytes) + static_cast<size_t>(i) * devCh;
                            auto toS16 = [](float x) -> int16_t {
                                int v = static_cast<int>(x * 32767.0f);
                                return static_cast<int16_t>(std::max(-32768, std::min(32767, v)));
                            };
                            if (devCh == 1) sOut[0] = toS16(0.5f * (l + r));
                            else {
                                sOut[0] = toS16(l);
                                sOut[1] = toS16(r);
                                for (WORD c = 2; c < devCh; ++c) sOut[c] = 0;
                            }
                        }

                        fracPos += step;
                        while (fracPos >= 1.0 && readPos_ < totalSrcFrames) {
                            fracPos -= 1.0;
                            ++readPos_;
                        }
                    }
                    if (readPos_ >= totalSrcFrames) {
                        fifo_.clear();
                        readPos_ = 0;
                        fracPos = 0.0;
                    }
                }
                render->ReleaseBuffer(avail, 0);
            }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(8));
    }

    client->Stop();
    CoUninitialize();
}

} // namespace landesk
