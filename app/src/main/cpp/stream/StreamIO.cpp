#include "stream/StreamIO.h"
#include "stream/adapters/ForwardStreamAdapter.h"
#include "stream/adapters/ReverseStreamAdapter.h"

#include "multimedia/player_framework/native_avbuffer_info.h"

namespace {
uint32_t submitFlags(const scrcpy_protocol::PacketMeta& meta) {
    return (meta.isConfig ? AVCODEC_BUFFER_FLAGS_CODEC_DATA : 0U) |
           (meta.isKeyFrame ? AVCODEC_BUFFER_FLAGS_SYNC_FRAME : 0U);
}
}

std::unique_ptr<IByteStream> createByteStream(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName) {
    if (channel) {
        return reverse_stream::makeByteStream(channel, debugName);
    }
    if (stream) {
        return forward_stream::makeByteStream(adb, stream, debugName);
    }
    return nullptr;
}

std::unique_ptr<IByteSink> createByteSink(Adb* adb, AdbChannel* channel, AdbStream* stream, const char* debugName) {
    if (channel) {
        return reverse_stream::makeByteSink(channel, debugName);
    }
    if (stream) {
        return forward_stream::makeByteSink(adb, stream, debugName);
    }
    return nullptr;
}

void applyPacketMeta(EncodedVideoPacket* packet, const scrcpy_protocol::PacketMeta& meta) {
    if (!packet) {
        return;
    }
    packet->pts = meta.pts;
    packet->submitFlags = submitFlags(meta);
    packet->isKeyFrame = meta.isKeyFrame;
}

void applyPacketMeta(EncodedAudioPacket* packet, const scrcpy_protocol::PacketMeta& meta) {
    if (!packet) {
        return;
    }
    packet->pts = meta.pts;
    packet->submitFlags = submitFlags(meta);
}
