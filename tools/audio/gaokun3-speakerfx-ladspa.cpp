// SPDX-License-Identifier: Apache-2.0
#include "gaokun3-ladspa.h"
#include "bass_chain.h"

#include <algorithm>
#include <cmath>
#include <cstring>

namespace {

enum PortIndex {
    PORT_IN_L = 0,
    PORT_IN_R,
    PORT_OUT_L,
    PORT_OUT_R,
    PORT_ENABLE,
    PORT_LOWBOOST,
    PORT_XTC,
    PORT_LC,
    PORT_MAKEUP,
    PORT_COUNT
};

struct Instance {
    unsigned long sampleRate = 48000;
    LADSPA_Data* ports[PORT_COUNT] = {};
    gaokun::BassChain chain;
    gaokun::BassParams params;
    float lastLowBoost = 14.0f;
    float lastXtc = 0.55f;
    float lastLc = 0.15f;
    float lastMakeup = 2.0f;

    void applyParams(bool force) {
        float lb = ports[PORT_LOWBOOST] ? std::clamp(*ports[PORT_LOWBOOST], 0.0f, 24.0f) : 14.0f;
        float xtc = ports[PORT_XTC] ? std::clamp(*ports[PORT_XTC], 0.0f, 0.9f) : 0.55f;
        float lc = ports[PORT_LC] ? std::clamp(*ports[PORT_LC], 0.0f, 1.0f) : 0.15f;
        float mk = ports[PORT_MAKEUP] ? std::clamp(*ports[PORT_MAKEUP], -20.0f, 6.0f) : 2.0f;
        if (!force && lb == lastLowBoost && xtc == lastXtc && lc == lastLc && mk == lastMakeup) {
            return;
        }
        lastLowBoost = lb;
        lastXtc = xtc;
        lastLc = lc;
        lastMakeup = mk;
        params.lowBoostDb = lb;
        params.xtcK = xtc;
        params.lcSlope = lc;
        params.makeupDb = mk;
        chain.configure(params);
    }
};

const LADSPA_PortDescriptor kPortDescriptors[PORT_COUNT] = {
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_OUTPUT | LADSPA_PORT_AUDIO,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
    LADSPA_PORT_INPUT | LADSPA_PORT_CONTROL,
};

const char* const kPortNames[PORT_COUNT] = {
    "Input L",
    "Input R",
    "Output L",
    "Output R",
    "Enable",
    "Low Boost (dB)",
    "XTC Strength",
    "Loudness Comp",
    "Makeup (dB)",
};

const LADSPA_PortRangeHint kPortHints[PORT_COUNT] = {
    {0, 0.0f, 0.0f},
    {0, 0.0f, 0.0f},
    {0, 0.0f, 0.0f},
    {0, 0.0f, 0.0f},
    {LADSPA_HINT_TOGGLED | LADSPA_HINT_DEFAULT_1, 0.0f, 1.0f},
    {LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, 0.0f, 24.0f},
    {LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, 0.0f, 0.9f},
    {LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_LOW, 0.0f, 1.0f},
    {LADSPA_HINT_BOUNDED_BELOW | LADSPA_HINT_BOUNDED_ABOVE | LADSPA_HINT_DEFAULT_MIDDLE, -20.0f, 6.0f},
};

LADSPA_Handle instantiatePlugin(const LADSPA_Descriptor*, unsigned long sampleRate) {
    auto* inst = new Instance();
    inst->sampleRate = sampleRate;
    inst->params.makeupDb = 2.0;
    inst->chain.configure(inst->params);
    inst->chain.reset();
    return inst;
}

void connectPort(LADSPA_Handle instance, unsigned long port, LADSPA_Data* data) {
    if (!instance || port >= PORT_COUNT) return;
    static_cast<Instance*>(instance)->ports[port] = data;
}

void activatePlugin(LADSPA_Handle instance) {
    if (!instance) return;
    auto* inst = static_cast<Instance*>(instance);
    inst->applyParams(true);
    inst->chain.reset();
}

void runPlugin(LADSPA_Handle instance, unsigned long sampleCount) {
    auto* inst = static_cast<Instance*>(instance);
    if (!inst) return;
    const LADSPA_Data* inL = inst->ports[PORT_IN_L];
    const LADSPA_Data* inR = inst->ports[PORT_IN_R];
    LADSPA_Data* outL = inst->ports[PORT_OUT_L];
    LADSPA_Data* outR = inst->ports[PORT_OUT_R];
    if (!inL || !inR || !outL || !outR) return;

    bool enabled = !inst->ports[PORT_ENABLE] || (*inst->ports[PORT_ENABLE] >= 0.5f);
    if (!enabled || inst->sampleRate != 48000) {
        if (outL != inL) std::memcpy(outL, inL, sampleCount * sizeof(LADSPA_Data));
        if (outR != inR) std::memcpy(outR, inR, sampleCount * sizeof(LADSPA_Data));
        return;
    }

    inst->applyParams(false);
    for (unsigned long i = 0; i < sampleCount; ++i) {
        double oL = 0.0, oR = 0.0;
        inst->chain.step(static_cast<double>(inL[i]), static_cast<double>(inR[i]), oL, oR);
        outL[i] = static_cast<LADSPA_Data>(oL);
        outR[i] = static_cast<LADSPA_Data>(oR);
    }
}

void cleanupPlugin(LADSPA_Handle instance) {
    delete static_cast<Instance*>(instance);
}

const LADSPA_Descriptor kDescriptor = {
    0x676b3001UL,
    "gaokun3_speakerfx",
    LADSPA_PROPERTY_HARD_RT_CAPABLE,
    "HUAWEI MateBook E Go SpeakerFX (Bass + XTC + Limiter)",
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
