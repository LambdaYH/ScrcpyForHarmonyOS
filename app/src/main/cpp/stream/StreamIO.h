#ifndef SCRCPY_STREAM_IO_H
#define SCRCPY_STREAM_IO_H

#include "adb/core/Adb.h"
#include "adb/core/AdbChannel.h"
#include "stream/EncodedPacket.h"
#include "stream/ScrcpyProtocol.h"

#include <algorithm>
#include <cstdint>
#include <memory>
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

std::unique_ptr<IByteStream> createByteStream(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName);
std::unique_ptr<IByteSink> createByteSink(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName);
void applyPacketMeta(EncodedVideoPacket* packet, const scrcpy_protocol::PacketMeta& meta);
void applyPacketMeta(EncodedAudioPacket* packet, const scrcpy_protocol::PacketMeta& meta);

template <typename PacketT, typename ReadFn, typename AcquireFn>
PacketT* readScrcpyPacketPayload(ReadFn&& readToBuffer,
                                 AcquireFn&& acquirePacket,
                                 const scrcpy_protocol::PacketMeta& meta) {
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
