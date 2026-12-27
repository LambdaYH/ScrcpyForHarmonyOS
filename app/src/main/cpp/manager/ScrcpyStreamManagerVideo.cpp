#include "ScrcpyStreamManager.h"
#include "decoder/VideoTiming.h"

#include <algorithm>
#include <chrono>
#include <cstring>
#include <hilog/log.h>
#include <iomanip>
#include <sstream>
#include <stdexcept>
#include <vector>

#undef LOG_TAG
#undef LOG_DOMAIN
#define LOG_TAG "StreamManager"
#define LOG_DOMAIN 0x3200

namespace {
constexpr size_t VIDEO_STARTUP_PREBUFFER_FRAMES = 10;
constexpr size_t VIDEO_REBUFFER_LOW_WATERMARK = 2;
constexpr int32_t VIDEO_REBUFFER_TRIGGER_MS = 200;
constexpr int32_t VIDEO_HANDSHAKE_TIMEOUT_MS = 10000;

double elapsedMs(const std::chrono::steady_clock::time_point& start,
                 const std::chrono::steady_clock::time_point& end) {
    return std::chrono::duration<double, std::milli>(end - start).count();
}
}

void ScrcpyStreamManager::videoThreadFunc() {
    try {
        auto source = ::createByteStream(adb_, videoChannel_, videoStream_, "video");
        if (!source) {
            throw std::runtime_error("video source not found");
        }

        auto readToBuffer = [this, &source](uint8_t* dest, size_t size, int32_t timeoutMs = -1) {
            readExactToBuffer(source.get(), dest, size, timeoutMs);
        };

        auto handshake = scrcpy_protocol::readVideoHandshake(
            [&readToBuffer](uint8_t* dest, size_t size) {
                readToBuffer(dest, size, VIDEO_HANDSHAKE_TIMEOUT_MS);
            }, config_.sendDummyByte);
        const auto& codecType = handshake.codec;
        // std::quoted escapes quotes and backslashes, but not JSON control characters.
        std::replace_if(handshake.deviceName.begin(), handshake.deviceName.end(),
                        [](unsigned char ch) { return ch < 0x20; }, ' ');
        const int32_t width = handshake.session.sessionWidth;
        const int32_t height = handshake.session.sessionHeight;
        // Session dimensions are the server's coordinate space for touch input.
        // Decoder output can still refer to queued frames of the previous session.
        auto publishSession = [this, &handshake](const char* event, const scrcpy_protocol::PacketMeta& session) {
            videoWidth_.store(session.sessionWidth);
            videoHeight_.store(session.sessionHeight);
            std::ostringstream oss;
            oss << "{\"codecId\":" << handshake.codecId
                << ",\"width\":" << session.sessionWidth
                << ",\"height\":" << session.sessionHeight
                << ",\"codecType\":\"" << handshake.codec << "\""
                << ",\"deviceName\":" << std::quoted(handshake.deviceName)
                << ",\"clientResized\":" << (session.clientResized ? "true" : "false") << "}";
            emitEvent(event, oss.str());
        };
        publishSession("video_config", handshake.session);

        videoDecoder_ = new VideoDecoderNative();
        videoDecoder_->SetFirstFrameCallback([this]() {
            if (running_.load()) {
                emitEvent("first_frame", "");
            }
        });

        int32_t initRet = videoDecoder_->Init(codecType.c_str(), config_.surfaceId.c_str(), width, height,
                                              config_.videoFrameRate);
        if (initRet != 0) {
            OH_LOG_ERROR(LOG_APP, "[VideoThread] Init failed codec=%{public}s size=%{public}dx%{public}d ret=%{public}d",
                         codecType.c_str(), width, height, initRet);
            emitEvent("error", "Video decoder init failed");
            videoReaderDone_.store(true);
            videoPackets_.notifyAll();
            return;
        }

        int32_t startRet = videoDecoder_->Start();
        if (startRet != 0) {
            OH_LOG_ERROR(LOG_APP, "[VideoThread] Decoder start failed: %{public}d", startRet);
            emitEvent("error", "Video decoder start failed");
            videoReaderDone_.store(true);
            videoPackets_.notifyAll();
            return;
        }

        videoDecodeThread_ = std::thread(&ScrcpyStreamManager::videoDecodeThreadFunc, this);

        auto acquireVideoPacket = [this]() -> EncodedVideoPacket* {
            auto waitStart = std::chrono::steady_clock::now();
            int64_t lastLogBucket = -1;
            while (running_.load()) {
                EncodedVideoPacket* packet = videoPackets_.waitAcquireFreeForWrite(20, running_);
                if (packet) {
                    int64_t waitedMs = static_cast<int64_t>(elapsedMs(waitStart, std::chrono::steady_clock::now()));
                    if (waitedMs >= 100) {
                        OH_LOG_INFO(LOG_APP,
                            "[VideoThread] Free video packet resumed after %{public}lldms queued=%{public}zu dropped=%{public}llu",
                            static_cast<long long>(waitedMs), videoPackets_.queuedSize(),
                            static_cast<unsigned long long>(videoPackets_.droppedCount()));
                    }
                    return packet;
                }

                int64_t waitedMs = static_cast<int64_t>(elapsedMs(waitStart, std::chrono::steady_clock::now()));
                int64_t bucket = waitedMs / 1000;
                if (waitedMs >= 100 && bucket != lastLogBucket) {
                    lastLogBucket = bucket;
                    OH_LOG_WARN(LOG_APP,
                        "[VideoThread] Waiting for free video packet %{public}lldms queued=%{public}zu dropped=%{public}llu",
                        static_cast<long long>(waitedMs), videoPackets_.queuedSize(),
                        static_cast<unsigned long long>(videoPackets_.droppedCount()));
                }
            }
            return nullptr;
        };

        while (running_.load()) {
            const auto meta = scrcpy_protocol::readHeader(readToBuffer, scrcpy_protocol::Stream::Video);
            if (meta.isSession) {
                publishSession("video_size_changed", meta);
                continue;
            }
            auto* packet = readScrcpyPacketPayload<EncodedVideoPacket>(
                readToBuffer, acquireVideoPacket, meta);
            if (!packet) {
                continue;
            }
            applyPacketMeta(packet, meta);

            // Video uses a non-dropping FIFO. Keep each codec config immediately
            // before its own frames, even when the reader is ahead by a rotation.
            videoPackets_.enqueue(packet);
        }
    } catch (const std::exception& e) {
        if (running_.load()) {
            OH_LOG_ERROR(LOG_APP, "[VideoThread] Error: %{public}s", e.what());
            emitEvent("error", std::string("Video thread error: ") + e.what());
        }
    }

    videoReaderDone_.store(true);
    videoPackets_.notifyAll();

    if (running_.load()) {
        emitEvent("disconnected", "video");
    }
}

void ScrcpyStreamManager::videoDecodeThreadFunc() {
    bool startupBuffered = false;
    bool rebuffering = false;
    bool starvationActive = false;
    scrcpy::VideoBufferGate bufferGate;
    auto starvationStart = std::chrono::steady_clock::now();

    try {
        while (running_.load() || !videoReaderDone_.load()) {
            if ((!startupBuffered || rebuffering) && running_.load()) {
                size_t queuedFrames = videoPackets_.queuedSize();
                const size_t targetFrames = startupBuffered ? VIDEO_REBUFFER_LOW_WATERMARK
                                                            : VIDEO_STARTUP_PREBUFFER_FRAMES;
                if (!videoReaderDone_.load() && queuedFrames < targetFrames) {
                    if (bufferGate.shouldWait(queuedFrames, targetFrames, std::chrono::steady_clock::now())) {
                        std::this_thread::sleep_for(std::chrono::milliseconds(2));
                        continue;
                    }
                }
                startupBuffered = true;
                rebuffering = false;
                starvationActive = false;
            }

            EncodedVideoPacket* packet = nullptr;
            if (!videoPackets_.waitDequeueTimed(packet, 10, running_, videoReaderDone_)) {
                if (videoReaderDone_.load() || !running_.load()) {
                    break;
                }
                auto now = std::chrono::steady_clock::now();
                if (!startupBuffered) {
                    continue;
                }
                if (!starvationActive) {
                    starvationActive = true;
                    starvationStart = now;
                    continue;
                }
                if (!rebuffering &&
                    elapsedMs(starvationStart, now) >= VIDEO_REBUFFER_TRIGGER_MS) {
                    rebuffering = true;
                    bufferGate.begin(now);
                }
                continue;
            }
            starvationActive = false;
            rebuffering = false;

            uint32_t bufIndex = 0;
            uint8_t* bufData = nullptr;
            int32_t bufCapacity = 0;
            void* bufHandle = nullptr;
            int32_t getBufRet = -1;
            while (running_.load()) {
                getBufRet = videoDecoder_->GetInputBuffer(&bufIndex, &bufData, &bufCapacity, &bufHandle, 10);
                if (getBufRet != -2) {
                    break;
                }
            }

            if (getBufRet != 0) {
                videoPackets_.recycle(packet);
                if (running_.load()) {
                    OH_LOG_ERROR(LOG_APP, "[VideoDecode] GetInputBuffer failed: %{public}d", getBufRet);
                    emitEvent("error", std::string("Video decode input buffer failed: ") + std::to_string(getBufRet));
                }
                break;
            }

            if (bufCapacity < static_cast<int32_t>(packet->data.size())) {
                OH_LOG_ERROR(LOG_APP, "[VideoDecode] Buffer too small: %{public}d < %{public}zu",
                             bufCapacity, packet->data.size());
                videoDecoder_->SubmitInputBuffer(bufIndex, bufHandle, 0, 0, 0);
                videoPackets_.recycle(packet);
                continue;
            }

            std::memcpy(bufData, packet->data.data(), packet->data.size());
            size_t packetSize = packet->data.size();
            int64_t packetPts = packet->pts;
            uint32_t packetFlags = packet->submitFlags;
            int32_t submitRet = videoDecoder_->SubmitInputBuffer(
                bufIndex,
                bufHandle,
                packetPts,
                static_cast<int32_t>(packetSize),
                packetFlags);
            videoPackets_.recycle(packet);

            if (submitRet != 0) {
                OH_LOG_ERROR(LOG_APP, "[VideoDecode] Submit failed: %{public}d", submitRet);
            }
        }
    } catch (const std::exception& e) {
        if (running_.load()) {
            OH_LOG_ERROR(LOG_APP, "[VideoDecode] Error: %{public}s", e.what());
            emitEvent("error", std::string("Video decode thread error: ") + e.what());
        }
    }
}
