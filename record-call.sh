#!/bin/bash

# record-call.sh - Record ALL system audio + mic (simple, works with any app)
#
# WHAT THIS DOES:
#   Records everything playing through your speakers (all apps) plus your
#   microphone. Simple and reliable - works with Signal, Zoom, Teams, etc.
#
# HOW IT WORKS:
#   1. Taps the speaker's "monitor" (a loopback of everything sent to speakers)
#   2. Captures your mic with echo cancellation (removes speaker bleed)
#   3. Mixes both into a single stereo AAC file
#
# VS signal-record.sh:
#   signal-record.sh isolates only Signal's audio (other apps excluded).
#   record-call.sh captures ALL system audio. Simpler, but if you play
#   music or a video during the call, it gets recorded too.
#
# USAGE:
#   record-call.sh
#   Press 'q' or Ctrl+C to stop recording
#
# REQUIRES: PulseAudio (or PipeWire with PulseAudio compat), ffmpeg

# --- Device selection (resolved at runtime, not hard-coded) ---
# System audio: monitor of whatever sink is currently the default (speakers,
# HDMI, headset...). Override with RECORD_MONITOR=<source name>.
DEFAULT_SINK=$(pactl get-default-sink)
MONITOR="${RECORD_MONITOR:-${DEFAULT_SINK}.monitor}"
# Mic: prefer the EMEET webcam if plugged in (any model), else the default
# source. Override with RECORD_MIC=<source name>.
if [ -n "$RECORD_MIC" ]; then
    ORIGINAL_MIC="$RECORD_MIC"
else
    ORIGINAL_MIC=$(pactl list short sources | awk '{print $2}' | grep -i '^alsa_input.usb-EMEET' | head -1)
    [ -z "$ORIGINAL_MIC" ] && ORIGINAL_MIC=$(pactl get-default-source)
    [ "$ORIGINAL_MIC" = "echocancel_source" ] && ORIGINAL_MIC=$(pactl list short sources | awk '{print $2}' | grep '^alsa_input' | head -1)
fi

# Fail loudly if either device doesn't exist (PipeWire will otherwise happily
# create an echo-cancel source on a missing mic and record pure silence).
for dev in "$MONITOR" "$ORIGINAL_MIC"; do
    if ! pactl list short sources | awk '{print $2}' | grep -qxF "$dev"; then
        echo "ERROR: audio source not found: $dev" >&2
        echo "Available sources:" >&2
        pactl list short sources | awk '{print "  " $2}' >&2
        exit 1
    fi
done
echo "System audio: $MONITOR"
echo "Microphone:   $ORIGINAL_MIC"

TIMESTAMP=$(date +%y%m%d-%H%M)
OUTFILE="${TIMESTAMP}.m4a"

echo "------------------------------------------------"
echo "RECORDING STARTED (all system audio + mic)"
echo "Output: $OUTFILE"
echo "------------------------------------------------"

# --- Load echo cancellation for mic ---
# module-echo-cancel creates a new audio source that removes speaker bleed
# from the mic input. Without this, remote callers' voices leak back through
# your speakers into your mic, causing echo.
#   source_name    = name of the new echo-cancelled source we create
#   sink_name      = companion sink (required by the module, not used directly)
#   source_master  = the raw mic to process
#   aec_method     = webrtc (Google's echo cancellation algorithm)
#   aec_args:
#     analog_gain_control=0   = don't auto-adjust mic hardware gain
#     digital_gain_control=1  = do auto-adjust volume in software
#   use_master_format=1       = keep the mic's native sample rate/format
# Always start fresh: a leftover module from an interrupted run may be bound to
# a different (or now-missing) mic, which records silence.
pactl list short modules | awk '/module-echo-cancel/{print $1}' | xargs -r -n1 pactl unload-module
echo "Loading echo cancellation module..."
MODULE_ID=$(pactl load-module module-echo-cancel \
    source_name=echocancel_source \
    sink_name=echocancel_sink \
    source_master="$ORIGINAL_MIC" \
    aec_method=webrtc \
    aec_args="analog_gain_control=0 digital_gain_control=1" \
    use_master_format=1) || { echo "ERROR: failed to load echo cancel module" >&2; exit 1; }
echo "Module loaded with ID: $MODULE_ID"
# Unload on any exit, including Ctrl+C (which also interrupts this script)
trap 'echo "Unloading echo cancel module..."; pactl unload-module "$MODULE_ID" 2>/dev/null || true' EXIT
trap 'true' INT  # let ffmpeg handle Ctrl+C and finalize the file; script continues

sleep 1  # Give PulseAudio a moment to initialize the new source

# --- Sanity check: warn if the mic is producing digital silence ---
MIC_DB=$(timeout 5 ffmpeg -hide_banner -nostats -f pulse -i echocancel_source -t 2 \
    -af volumedetect -f null - 2>&1 | awk '/max_volume/ {print $5}')
if [ -z "$MIC_DB" ] || awk -v v="$MIC_DB" 'BEGIN{exit !(v < -80)}'; then
    echo "WARNING: mic appears SILENT (max ${MIC_DB:-?} dB). Check it's unmuted/connected." >&2
else
    echo "Mic level OK (max ${MIC_DB} dB over 2s)"
fi

echo "Press 'q' or Ctrl+C to stop."
echo "------------------------------------------------"

# --- Record: all system audio + echo-cancelled mic ---
# ffmpeg flags:
#   -stats        = show progress (time, size) during recording
#   -y            = overwrite output file without asking
#   -f pulse      = use PulseAudio as input format (works with PipeWire)
#   -i "$MONITOR" = input 0: speaker monitor (ALL system audio)
#   -i "echocancel_source" = input 1: echo-cancelled mic
#   -filter_complex "[0:a][1:a]amix=inputs=2:duration=longest"
#       [0:a]     = first input (system audio)
#       [1:a]     = second input (mic audio)
#       amix      = mix both streams into one
#       inputs=2  = two input streams
#       duration=longest = keep recording until the longer stream ends
#   -c:a aac      = encode as AAC audio codec
#   -b:a 192k     = 192 kbps bitrate (good quality for voice)
#   -ac 2         = stereo output
#   -t 03:00:00   = max recording length 3 hours (safety limit)
ffmpeg -stats -y \
  -f pulse -i "$MONITOR" \
  -f pulse -i "echocancel_source" \
  -filter_complex "[0:a][1:a]amix=inputs=2:duration=longest" \
  -c:a aac -b:a 192k \
  -ac 2 \
  -t 03:00:00 \
  "$OUTFILE"

echo -e "\n------------------------------------------------"
echo "Recording saved to: $OUTFILE"
echo "------------------------------------------------"
