#include "../../main/cpp/stream/ScrcpyProtocol.h"

#include <cassert>
#include <cstdio>
#include <cstring>
#include <vector>

using namespace scrcpy_protocol;

namespace {
struct Input {
    std::vector<uint8_t> bytes;
    size_t offset = 0;

    void operator()(uint8_t* out, size_t count) {
        if (count > bytes.size() - offset) {
            throw std::runtime_error("short read");
        }
        std::memcpy(out, bytes.data() + offset, count);
        offset += count;
    }
};

template <typename Fn>
void expectError(Fn test) {
    try {
        test();
    } catch (const std::runtime_error&) {
        return;
    }
    assert(false);
}

void testVideo(bool forward) {
    // Literal wire bytes independent of parser constants. In the original
    // regression the first four bytes of config became a height of 1073741824.
    Input in;
    if (forward) {
        in.bytes.push_back(0);
    }
    in.bytes.insert(in.bytes.end(), {'Z', 'T', 'E'});
    in.bytes.insert(in.bytes.end(), 61, 0);
    in.bytes.insert(in.bytes.end(), {
        'h', '2', '6', '5',
        0x80,0,0,0, 0,0,2,0xd0, 0,0,6,0x40,
        0x40,0,0,0, 0,0,0,0, 0,0,0,2, 0xab,0xcd,
        0x20,0,0,1, 0,0,0,9, 0,0,0,1, 0xef,
        0x80,0,0,1, 0,0,6,0x40, 0,0,2,0xd0,
        0x1f,255,255,255, 255,255,255,255, 0,0,0,1, 0x42
    });
    const auto hello = readVideoHandshake(in, forward);
    assert(hello.deviceName == "ZTE");
    assert(hello.codec == "h265" && hello.codecId == 0x68323635);
    assert(hello.session.isSession && !hello.session.clientResized);
    assert(hello.session.sessionWidth == 720 && hello.session.sessionHeight == 1600);
    assert(in.offset == (forward ? 81U : 80U));

    uint8_t payload[2];
    auto config = readHeader(in, Stream::Video);
    assert(config.isConfig && !config.isKeyFrame && config.pts == 0 && config.frameSize == 2);
    in(payload, config.frameSize);
    assert(payload[0] == 0xab && payload[1] == 0xcd);
    auto key = readHeader(in, Stream::Video);
    assert(!key.isConfig && key.isKeyFrame && key.pts == 0x100000009LL && key.frameSize == 1);
    in(payload, key.frameSize);
    assert(payload[0] == 0xef);
    auto resize = readHeader(in, Stream::Video);
    assert(resize.isSession && resize.clientResized && resize.frameSize == 0);
    assert(resize.sessionWidth == 1600 && resize.sessionHeight == 720);
    auto frame = readHeader(in, Stream::Video);
    assert(!frame.isSession && !frame.isConfig && !frame.isKeyFrame && frame.frameSize == 1);
    assert(frame.pts == 0x1fffffffffffffffLL);
    in(payload, frame.frameSize);
    assert(payload[0] == 0x42 && in.offset == in.bytes.size());
}

void testInvalidInput() {
    Input in{{0x80,0,0,0, 0,0,6,0x40, 0x40,0,0,0}};
    expectError([&] { readHeader(in, Stream::Video); });
    in = {{0x80,0,0,0, 0,0,0,0, 0,0,0,1}};
    expectError([&] { readHeader(in, Stream::Video); });
    in = {{0x80,0,0,0, 0,0,0,2, 0,0,0,1}};
    expectError([&] { readHeader(in, Stream::Audio); });
    in = {{0,0,0,0, 0,0,0,1, 0,0,0,0}};
    expectError([&] { readHeader(in, Stream::Video); });
    in = {{0,0,0,0, 0,0,0,1, 0x80,0,0,1}};
    expectError([&] { readHeader(in, Stream::Video); });
    in = {{0,0,0,0, 0,0,0,1, 0,0x10,0,1}};
    expectError([&] { readHeader(in, Stream::Audio); });
    in = {{0x80,0,0,0, 0,0,0,1, 0,0,0}};
    expectError([&] { readHeader(in, Stream::Video); });
    in = {{1}};
    expectError([&] { readVideoHandshake(in, true); });
    in = {};
    in.bytes.resize(64);
    in.bytes.insert(in.bytes.end(), {'h','2','6','4', 0x40,0,0,0, 0,0,0,0, 0,0,0,1});
    expectError([&] { readVideoHandshake(in, false); });
    in = {};
    in.bytes.resize(68);
    expectError([&] { readVideoHandshake(in, false); });
    assert(in.offset == 68);
    expectError([] { audioCodec(0xffffffff); });
}

void testClipboard() {
    Input in{{0,3,255,251}};
    in.bytes.insert(in.bytes.end(), 262139, 'a');
    in.bytes.push_back(2);
    assert(readClipboard(in).size() == 262139);
    assert(in.bytes.at(in.offset) == 2);
    in = {{0,4,0,0}};
    expectError([&] { readClipboard(in); });
    in = {{0,0,0,0}};
    assert(readClipboard(in).empty());
}
}

int main() {
    testVideo(false);
    testVideo(true);
    testInvalidInput();
    testClipboard();
    assert(std::string(videoCodec(0x68323634)) == "h264");
    assert(std::string(videoCodec(0x00617631)) == "av1");
    assert(std::string(videoCodec(0x00767038)) == "vp8");
    assert(std::string(videoCodec(0x00767039)) == "vp9");
    assert(std::string(audioCodec(0x6f707573)) == "opus");
    assert(std::string(audioCodec(0x00616163)) == "aac");
    assert(std::string(audioCodec(0x666c6163)) == "flac");
    assert(std::string(audioCodec(0x00726177)) == "raw");
    Input audio{{0x40,0,0,0, 0,0,0,0, 0,0,0,1, 7, 0,0,0,0, 0,0,0,9, 0,0,0,1, 8}};
    assert(readHeader(audio, Stream::Audio).isConfig);
    uint8_t data;
    audio(&data, 1);
    assert(data == 7 && readHeader(audio, Stream::Audio).pts == 9);
    audio(&data, 1);
    assert(data == 8 && audio.offset == audio.bytes.size());
    std::puts("SCRCPY_PROTOCOL_REGRESSION_PASS");
}
