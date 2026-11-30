#!/bin/sh
# gaokun3 speaker routing and safe volume levels (WSA883x)
# Prevents startup pops (BOOST=0), digital clipping distortion (WSA_DIG=78/84),
# and ADSP deferred probe races on SC8280XP.
CARD=0

cget()  { amixer -c $CARD cget name="$1" 2>/dev/null; }
getv()  { cget "$1" | sed -n 's/.*: values=//p' | head -1; }
setc()  { amixer -c $CARD cset name="$1" "$2" >/dev/null 2>&1; }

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
        echo "gaokun3-audio-route: speaker route applied on try $((try + 1)) (VISENSE=$VISENSE DIG=$WSA_DIG PA=$PA_VOL)"
        exit 0
    fi
    try=$((try + 1))
    sleep 1
done

echo "gaokun3-audio-route: WARNING - speaker route check incomplete after 60 tries" >&2
exit 1
