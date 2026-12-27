#ifndef SCRCPY_STREAM_IO_H
#define SCRCPY_STREAM_IO_H

#include "adb/core/Adb.h"
#include "adb/core/AdbChannel.h"
#include "stream/EncodedPacket.h"

#include "multimedia/player_framework/native_avbuffer_info.h"

#include <cstdint>
#include <memory>
#include <stdexcept>
#include <string>
#include <vector>

class IByteStream {
public:
    virtual ~IByteStream() = default;
    virtual void readExact(uint8_t* dest, size_t size, int32_t timeoutMs) = 0;
    virtual bool isClosed() const = 0;
    virtual const char* debugName() const = 0;
};

class IByteSink {
public:
    virtual ~IByteSink() = default;
    virtual void write(const uint8_t* data, size_t len) = 0;
    virtual bool isClosed() const = 0;
    virtual const char* debugName() const = 0;
};

struct ScrcpyPacketMeta {
    bool isSession = false;
    bool clientResized = false;
    bool isConfig = false;
    bool isKeyFrame = false;
    int64_t pts = 0;
    uint32_t submitFlags = 0;
    int32_t frameSize = 0;
    int32_t sessionWidth = 0;
    int32_t sessionHeight = 0;
};

int32_t readInt32BEValue(const uint8_t* data);
int64_t readInt64BEValue(const uint8_t* data);
std::unique_ptr<IByteStream> createByteStream(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName);
std::unique_ptr<IByteSink> createByteSink(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName);
void applyPacketMeta(EncodedVideoPacket* packet, const ScrcpyPacketMeta& meta);
void applyPacketMeta(EncodedAudioPacket* packet, const ScrcpyPacketMeta& meta);

namespace scrcpy_protocol {
// Session metadata is a 12-byte packet made of three big-endian u32 values:
// flags, width and height. Media packets use an 8-byte PTS/flags field instead.
constexpr uint32_t SESSION_PACKET_FLAG = UINT32_C(1) << 31;
constexpr uint32_t SESSION_CLIENT_RESIZED_FLAG = UINT32_C(1);
constexpr uint64_t PACKET_FLAG_CONFIG = UINT64_C(1) << 62;
constexpr uint64_t PACKET_FLAG_KEY_FRAME = UINT64_C(1) << 61;
constexpr uint64_t PACKET_PTS_MASK = PACKET_FLAG_KEY_FRAME - 1;
}

inline ScrcpyPacketMeta decodeScrcpyMediaPacketMeta(uint64_t ptsRaw, uint32_t frameSize,
                                                    int32_t maxFrameSize,
                                                    const char* threadTag) {
    if (frameSize == 0 || frameSize > static_cast<uint32_t>(maxFrameSize)) {
        throw std::runtime_error(std::string(threadTag) + " invalid frame size");
    }

    constexpr uint32_t packetFlagConfig = AVCODEC_BUFFER_FLAGS_CODEC_DATA;
    constexpr uint32_t packetFlagKeyFrame = AVCODEC_BUFFER_FLAGS_SYNC_FRAME;

    ScrcpyPacketMeta meta;
    meta.isConfig = (ptsRaw & scrcpy_protocol::PACKET_FLAG_CONFIG) != 0;
    meta.isKeyFrame = (ptsRaw & scrcpy_protocol::PACKET_FLAG_KEY_FRAME) != 0;
    meta.pts = static_cast<int64_t>(ptsRaw & scrcpy_protocol::PACKET_PTS_MASK);
    meta.submitFlags = (meta.isConfig ? packetFlagConfig : 0) |
                       (meta.isKeyFrame ? packetFlagKeyFrame : 0);
    meta.frameSize = static_cast<int32_t>(frameSize);
    return meta;
}

template <typename ReadFn>
ScrcpyPacketMeta readScrcpyPacketMeta(ReadFn&& readToBuffer,
                                      uint8_t* ptsBuf,
                                      uint8_t* sizeBuf,
                                      int32_t maxFrameSize,
                                      const char* threadTag) {
    readToBuffer(ptsBuf, 8);
    uint64_t ptsRaw = static_cast<uint64_t>(readInt64BEValue(ptsBuf));

    readToBuffer(sizeBuf, 4);
    const uint32_t frameSize = static_cast<uint32_t>(readInt32BEValue(sizeBuf));
    return decodeScrcpyMediaPacketMeta(ptsRaw, frameSize, maxFrameSize, threadTag);
}

template <typename ReadFn>
ScrcpyPacketMeta readScrcpyVideoPacketMeta(ReadFn&& readToBuffer,
                                           uint8_t* ptsBuf,
                                           uint8_t* sizeBuf,
                                           int32_t maxFrameSize,
                                           const char* threadTag) {
    // Session packets have a 32-bit flags word, unlike media packets whose
    // first field is an eight-byte PTS/flags value.
    readToBuffer(ptsBuf, 4);
    const uint32_t sessionFlags = static_cast<uint32_t>(readInt32BEValue(ptsBuf));

    if ((sessionFlags & scrcpy_protocol::SESSION_PACKET_FLAG) != 0) {
        // A session packet has no payload. Its 12-byte body contains a 32-bit
        // width and height after the 32-bit flags field.
        readToBuffer(sizeBuf, 4);
        uint8_t heightBuf[4];
        readToBuffer(heightBuf, 4);

        ScrcpyPacketMeta meta;
        meta.isSession = true;
        meta.clientResized = (sessionFlags & scrcpy_protocol::SESSION_CLIENT_RESIZED_FLAG) != 0;
        meta.sessionWidth = readInt32BEValue(sizeBuf);
        meta.sessionHeight = readInt32BEValue(heightBuf);
        if (meta.sessionWidth <= 0 || meta.sessionHeight <= 0) {
            throw std::runtime_error(std::string(threadTag) + " invalid video session size");
        }
        return meta;
    }

    readToBuffer(ptsBuf + 4, 4);
    const uint64_t ptsRaw = static_cast<uint64_t>(readInt64BEValue(ptsBuf));
    readToBuffer(sizeBuf, 4);
    const uint32_t frameSize = static_cast<uint32_t>(readInt32BEValue(sizeBuf));
    return decodeScrcpyMediaPacketMeta(ptsRaw, frameSize, maxFrameSize, threadTag);
}

template <typename PacketT, typename ReadFn, typename AcquireFn>
PacketT* readScrcpyPacketPayload(ReadFn&& readToBuffer,
                                 AcquireFn&& acquirePacket,
                                 const ScrcpyPacketMeta& meta,
                                 const char* threadTag,
                                 const char* dropLabel) {
    (void)threadTag;
    (void)dropLabel;
    PacketT* packet = acquirePacket();
    if (!packet) {
        constexpr size_t DROP_CHUNK_SIZE = 64 * 1024;
        std::vector<uint8_t> dropBuffer(std::min(static_cast<size_t>(meta.frameSize), DROP_CHUNK_SIZE));
        size_t remaining = static_cast<size_t>(meta.frameSize);
        while (remaining > 0) {
            size_t chunk = std::min(remaining, dropBuffer.size());
            readToBuffer(dropBuffer.data(), chunk);
            remaining -= chunk;
        }
        return nullptr;
    }

    packet->data.resize(static_cast<size_t>(meta.frameSize));
    readToBuffer(packet->data.data(), static_cast<size_t>(meta.frameSize));

    return packet;
}

#endif // SCRCPY_STREAM_IO_H
