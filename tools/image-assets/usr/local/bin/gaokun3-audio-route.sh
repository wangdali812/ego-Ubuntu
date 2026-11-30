#!/bin/sh
# gaokun3 speaker routing, 2/4-mic capture prep, and safe volume levels (WSA883x)
# Prevents startup pops (BOOST=0), digital clipping distortion (WSA_DIG=78/84),
# and ADSP deferred probe races on SC8280XP.
CARD=0
MODE="${1:-default}"

cget()  { amixer -c $CARD cget name="$1" 2>/dev/null; }
getv()  { cget "$1" | sed -n 's/.*: values=//p' | head -1; }
setc()  { amixer -c $CARD cset name="$1" "$2" >/dev/null 2>&1; }

setup_dmics() {
    # Always prepare DMIC0..3 routing and safe gain; enable DEC2/DEC3 in DAI only for --4mic
    dec1_vol="$(getv "VA_DEC1 Volume")"
    [ -n "$dec1_vol" ] || dec1_vol=84

    setc "VA DEC0 MUX" VA_DMIC
    setc "VA DMIC MUX0" DMIC0
    setc "VA DEC1 MUX" VA_DMIC
    setc "VA DMIC MUX1" DMIC1
    setc "VA DEC2 MUX" VA_DMIC
    setc "VA DMIC MUX2" DMIC2
    setc "VA DEC3 MUX" VA_DMIC
    setc "VA DMIC MUX3" DMIC3
    setc "VA_DEC2 Volume" "$dec1_vol"
    setc "VA_DEC3 Volume" "$dec1_vol"

    if [ "$MODE" = "--4mic" ]; then
        setc "VA_AIF1_CAP Mixer DEC0" 1
        setc "VA_AIF1_CAP Mixer DEC1" 1
        setc "VA_AIF1_CAP Mixer DEC2" 1
        setc "VA_AIF1_CAP Mixer DEC3" 1
        echo "gaokun3-audio-route: 4-mic capture mixers enabled (DEC0..DEC3)"
    else
        setc "VA_AIF1_CAP Mixer DEC2" 0
        setc "VA_AIF1_CAP Mixer DEC3" 0
        if [ "$MODE" = "--2mic" ]; then
            echo "gaokun3-audio-route: 2-mic capture mixers restored (DEC0..DEC1)"
        fi
    fi
}

if [ "$MODE" = "--4mic" ] || [ "$MODE" = "--2mic" ]; then
    setup_dmics
    exit 0
fi

# 1) Wait until both card-level routing controls and codec controls appear (up to 120s)
n=0
while [ "$n" -lt 120 ]; do
    cget "WSA_CODEC_DMA_RX_0 Audio Mixer MultiMedia2" >/dev/null 2>&1 &&
        cget "SpkrLeft PA Volume" >/dev/null 2>&1 && break
    sleep 1
    n=$((n + 1))
done

# 2) Match VISENSE & digital baseline to kernel SoundWire static port mapping
SPK_MAP="/sys/firmware/devicetree/base/soc@0/soundwire@3250000/wsa8830-right@0,2/qcom,port-mapping"
if [ -e "$SPK_MAP" ]; then
    VISENSE=0
    WSA_DIG=78
else
    VISENSE=1
    WSA_DIG=84
fi
# Safe PA ceiling (+1.50 dB, matches HUAWEI-GK-W7X.conf; kernel allows up to 23)
PA_VOL=17

# 3) Apply, read back, and retry (up to 60 times)
try=0
while [ "$try" -lt 60 ]; do
    setc "WSA_CODEC_DMA_RX_0 Audio Mixer MultiMedia2" 1
    setc "WSA RX0 MUX" AIF1_PB
    setc "WSA RX1 MUX" AIF1_PB
    setc "WSA_RX0 INP0" RX0
    setc "WSA_RX1 INP0" RX1
    setc "WSA_COMP1 Switch" 1
    setc "WSA_COMP2 Switch" 1

    setc "SpkrLeft COMP Switch" 1
    setc "SpkrRight COMP Switch" 1
    setc "SpkrLeft DAC Switch" 1
    setc "SpkrRight DAC Switch" 1
    setc "SpkrLeft VISENSE Switch" "$VISENSE"
    setc "SpkrRight VISENSE Switch" "$VISENSE"
    setc "SpkrLeft BOOST Switch" 0
    setc "SpkrRight BOOST Switch" 0

    setc "WSA_RX0 Digital Volume" "$WSA_DIG"
    setc "WSA_RX1 Digital Volume" "$WSA_DIG"
    setc "SpkrLeft PA Volume" "$PA_VOL"
    setc "SpkrRight PA Volume" "$PA_VOL"

    ok=1
    case "$(getv "WSA_CODEC_DMA_RX_0 Audio Mixer MultiMedia2")" in
        on*) ;; *) ok=0 ;;
    esac
    case "$(getv "WSA RX0 MUX")" in
        ""|0|ZERO) ok=0 ;;
    esac
    case "$(getv "WSA_COMP1 Switch")" in
        on) ;; *) ok=0 ;;
    esac
    case "$(getv "SpkrLeft COMP Switch")" in
        on) ;; *) ok=0 ;;
    esac
    case "$(getv "SpkrLeft PA Volume")" in
        "$PA_VOL") ;; *) ok=0 ;;
    esac

    if [ "$ok" = 1 ]; then
        setup_dmics
        echo "gaokun3-audio-route: speaker route applied on try $((try + 1)) (VISENSE=$VISENSE DIG=$WSA_DIG PA=$PA_VOL)"
        exit 0
    fi
    try=$((try + 1))
    sleep 1
done

echo "gaokun3-audio-route: timed out verifying speaker route" >&2
exit 0
