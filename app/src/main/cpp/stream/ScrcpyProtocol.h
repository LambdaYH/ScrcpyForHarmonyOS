#ifndef SCRCPY_PROTOCOL_H
#define SCRCPY_PROTOCOL_H

#include <cstddef>
#include <cstdint>
#include <stdexcept>
#include <string>

namespace scrcpy_protocol {
constexpr size_t HEADER_SIZE = 12;
constexpr uint32_t SESSION_FLAG = 1U << 31;
constexpr uint32_t CLIENT_RESIZED = 1U;
constexpr uint64_t CONFIG_FLAG = UINT64_C(1) << 62;
constexpr uint64_t KEY_FRAME_FLAG = UINT64_C(1) << 61;
constexpr uint32_t MAX_CLIPBOARD_BYTES = (1U << 18) - 5;

inline uint32_t readU32(const uint8_t* p) {
    return (static_cast<uint32_t>(p[0]) << 24) | (static_cast<uint32_t>(p[1]) << 16) |
           (static_cast<uint32_t>(p[2]) << 8) | p[3];
}

inline const char* videoCodec(uint32_t id) {
    switch (id) {
        case 0x68323634U: return "h264";
        case 0x68323635U: return "h265";
        case 0x00617631U: return "av1";
        case 0x00767038U: return "vp8";
        case 0x00767039U: return "vp9";
        default: throw std::runtime_error("Unsupported video codec id " + std::to_string(id));
    }
}

inline const char* audioCodec(uint32_t id) {
    switch (id) {
        case 0x6F707573U: return "opus";
        case 0x00616163U: return "aac";
        case 0x666C6163U: return "flac";
        case 0x00726177U: return "raw";
        default: throw std::runtime_error("Unsupported audio codec id " + std::to_string(id));
    }
}

struct PacketMeta {
    bool isSession = false;
    bool clientResized = false;
    bool isConfig = false;
    bool isKeyFrame = false;
    int64_t pts = 0;
    uint32_t frameSize = 0;
    int32_t sessionWidth = 0;
    int32_t sessionHeight = 0;
};

enum class Stream { Video, Audio };

// Both packet types consume exactly 12 bytes before any media payload.
// scrcpy v5.2 Streamer.writeSessionMeta() / writeFrameMeta().
template <typename ReadFn>
PacketMeta readHeader(ReadFn&& read, Stream stream) {
    uint8_t header[HEADER_SIZE];
    read(header, sizeof(header));
    const uint32_t first = readU32(header);
    const uint32_t second = readU32(header + 4);
    const uint32_t third = readU32(header + 8);
    PacketMeta meta;
    if (first & SESSION_FLAG) {
        if (stream != Stream::Video) {
            throw std::runtime_error("Unexpected audio session packet");
        }
        // Control messages carry the video dimensions as unsigned 16-bit values.
        if (!second || !third || second > UINT16_MAX || third > UINT16_MAX) {
            throw std::runtime_error("Invalid video session size");
        }
        meta.isSession = true;
        meta.clientResized = (first & CLIENT_RESIZED) != 0;
        meta.sessionWidth = static_cast<int32_t>(second);
        meta.sessionHeight = static_cast<int32_t>(third);
        return meta;
    }

    const uint32_t limit = stream == Stream::Video ? 20U * 1024 * 1024 : 1024U * 1024;
    if (!third || third > limit) {
        throw std::runtime_error("Invalid media packet size");
    }
    const uint64_t ptsFlags = (static_cast<uint64_t>(first) << 32) | second;
    meta.isConfig = (ptsFlags & CONFIG_FLAG) != 0;
    meta.isKeyFrame = (ptsFlags & KEY_FRAME_FLAG) != 0;
    meta.pts = static_cast<int64_t>(ptsFlags & (KEY_FRAME_FLAG - 1));
    meta.frameSize = third;
    return meta;
}

struct VideoHandshake {
    uint32_t codecId;
    std::string codec;
    std::string deviceName;
    PacketMeta session;
};

template <typename ReadFn>
VideoHandshake readVideoHandshake(ReadFn&& read, bool forward) {
    if (forward) {
        uint8_t dummy;
        read(&dummy, 1);
        if (dummy != 0) {
            throw std::runtime_error("Invalid forward handshake byte");
        }
    }
    uint8_t deviceName[65] = {};
    read(deviceName, 64);
    uint8_t codec[4];
    read(codec, sizeof(codec));
    const uint32_t id = readU32(codec);
    const char* name = videoCodec(id);
    auto session = readHeader(read, Stream::Video);
    if (!session.isSession) {
        throw std::runtime_error("Missing initial video session");
    }
    return {id, name, reinterpret_cast<const char*>(deviceName), session};
}

template <typename ReadFn>
std::string readClipboard(ReadFn&& read) {
    uint8_t length[4];
    read(length, sizeof(length));
    const uint32_t size = readU32(length);
    if (size > MAX_CLIPBOARD_BYTES) {
        throw std::runtime_error("Invalid clipboard length");
    }
    std::string text(size, '\0');
    if (size) {
        read(reinterpret_cast<uint8_t*>(&text[0]), size);
    }
    return text;
}
} // namespace scrcpy_protocol

#endif
