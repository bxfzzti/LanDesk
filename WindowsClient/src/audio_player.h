#pragma once

#include <atomic>
#include <cstdint>
#include <mutex>
#include <thread>
#include <vector>

namespace landesk {

class AudioPlayer {
public:
    AudioPlayer() = default;
    ~AudioPlayer();

    AudioPlayer(const AudioPlayer&) = delete;
    AudioPlayer& operator=(const AudioPlayer&) = delete;

    void start();
    void stop();
    void enqueuePcm48kStereoInt16(const uint8_t* data, size_t len);

private:
    void pumpLoop();

    std::atomic<bool> running_{ false };
    std::thread pumpThread_;
    std::mutex mutex_;
    // Interleaved stereo float32 ring queue @ 48kHz
    std::vector<float> fifo_;
    size_t readPos_ = 0;
};

} // namespace landesk
