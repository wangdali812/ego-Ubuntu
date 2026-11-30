// SPDX-License-Identifier: Apache-2.0
#include "gaokun3-ladspa.h"
#include "beamformer.h"

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

namespace {

constexpr const char* kDefaultWeightsPath =
    "/lib/firmware/qcom/sc8280xp/HUAWEI/gaokun3/hdrec_bf_data.bin";

enum PortIndex {
    PORT_IN_0 = 0,
    PORT_IN_1,
    PORT_IN_2,
    PORT_IN_3,
    PORT_OUT_L,
    PORT_OUT_R,
    PORT_COUNT
};

const gaokun::micarray::Weights* sharedWeights() {
    static std::once_flag once;
    static gaokun::micarray::Weights weights;
    static bool loaded = false;
    std::call_once(once, []() {
        std::string err;
        loaded = gaokun::micarray::loadWeights(kDefaultWeightsPath, &weights, &err);
    });
    return loaded ? &weights : nullptr;
}

inline int16_t floatToS16(float x) {
    float scaled = std::clamp(x, -1.0f, 1.0f) * 32767.0f;
    return static_cast<int16_t>(std::lrintf(scaled));
}

constexpr unsigned long kMaxFrames = 8192;

struct Instance {
    unsigned long sampleRate = 48000;
    LADSPA_Data* ports[PORT_COUNT] = {};
    std::unique_ptr<gaokun::micarray::Beamformer> beamformer;
    std::vector<int16_t> inBuf = std::vector<int16_t>(kMaxFrames * 4);
    std::vector<int16_t> outBuf = std::vector<int16_t>(kMaxFrames * 2);
};

const LADSPA_PortDescriptor kPortDescriptors[PORT_COUNT] = {
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
};

const char* const kPortNames[PORT_COUNT] = {
    "DMIC0",
    "DMIC1",
    "DMIC2",
    "DMIC3",
    "Output L",
    "Output R",
};

const LADSPA_PortRangeHint kPortHints[PORT_COUNT] = {
    {0, 0.0f, 0.0f}, {0, 0.0f, 0.0f}, {0, 0.0f, 0.0f},
    {0, 0.0f, 0.0f}, {0, 0.0f, 0.0f}, {0, 0.0f, 0.0f},
};

LADSPA_Handle instantiatePlugin(const LADSPA_Descriptor*, unsigned long sampleRate) {
    auto* inst = new Instance();
    inst->sampleRate = sampleRate;
    if (const auto* w = sharedWeights()) {
        inst->beamformer = std::make_unique<gaokun::micarray::Beamformer>(*w);
        inst->beamformer->reset();
    }
    return inst;
}

void connectPort(LADSPA_Handle instance, unsigned long port, LADSPA_Data* data) {
    if (!instance || port >= PORT_COUNT) return;
    static_cast<Instance*>(instance)->ports[port] = data;
}

void activatePlugin(LADSPA_Handle instance) {
    auto* inst = static_cast<Instance*>(instance);
    if (inst && inst->beamformer) inst->beamformer->reset();
}

void runPlugin(LADSPA_Handle instance, unsigned long sampleCount) {
    auto* inst = static_cast<Instance*>(instance);
    if (!inst) return;
    const LADSPA_Data* in0 = inst->ports[PORT_IN_0];
    const LADSPA_Data* in1 = inst->ports[PORT_IN_1];
    const LADSPA_Data* in2 = inst->ports[PORT_IN_2];
    const LADSPA_Data* in3 = inst->ports[PORT_IN_3];
    LADSPA_Data* outL = inst->ports[PORT_OUT_L];
    LADSPA_Data* outR = inst->ports[PORT_OUT_R];
    if (!in0 || !in1 || !outL || !outR) return;

    if (!inst->beamformer || !in2 || !in3 || inst->sampleRate != 48000) {
        if (outL != in0) std::memcpy(outL, in0, sampleCount * sizeof(LADSPA_Data));
        if (outR != in1) std::memcpy(outR, in1, sampleCount * sizeof(LADSPA_Data));
        return;
    }

    static constexpr std::array<size_t, gaokun::micarray::kInputs> kArrayChannels = {1, 3, 2};
    unsigned long offset = 0;
    while (offset < sampleCount) {
        const unsigned long chunk = std::min(sampleCount - offset, kMaxFrames);
        for (unsigned long i = 0; i < chunk; ++i) {
            const unsigned long src = offset + i;
            inst->inBuf[i * 4 + 0] = floatToS16(in0[src]);
            inst->inBuf[i * 4 + 1] = floatToS16(in1[src]);
            inst->inBuf[i * 4 + 2] = floatToS16(in2[src]);
            inst->inBuf[i * 4 + 3] = floatToS16(in3[src]);
        }

        inst->beamformer->process(inst->inBuf.data(), 4, kArrayChannels, inst->outBuf.data(), chunk);

        for (unsigned long i = 0; i < chunk; ++i) {
            const unsigned long dst = offset + i;
            outL[dst] = static_cast<LADSPA_Data>(inst->outBuf[i * 2 + 0]) / 32768.0f;
            outR[dst] = static_cast<LADSPA_Data>(inst->outBuf[i * 2 + 1]) / 32768.0f;
        }
        offset += chunk;
    }
}

void cleanupPlugin(LADSPA_Handle instance) {
    delete static_cast<Instance*>(instance);
}

const LADSPA_Descriptor kDescriptor = {
    0x676b3002UL,
    "gaokun3_micarray",
    LADSPA_PROPERTY_HARD_RT_CAPABLE,
    "HUAWEI MateBook E Go 4-Mic Beamformer",
    "gaokun3-ubuntu (from vahiru/gaokun-android)",
    "Apache-2.0",
    PORT_COUNT,
    kPortDescriptors,
    kPortNames,
    kPortHints,
    nullptr,
    instantiatePlugin,
    connectPort,
    activatePlugin,
    runPlugin,
    nullptr,
    nullptr,
    nullptr,
    cleanupPlugin,
};

}  // namespace

extern "C" const LADSPA_Descriptor* ladspa_descriptor(unsigned long index) {
    return index == 0 ? &kDescriptor : nullptr;
}
