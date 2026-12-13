#!/bin/bash
# Starts the virtual display, picks the rendering path and launches the game.
# With arguments, runs them on that display instead of the game (for example glxinfo -B).
set -euo pipefail

MC_VERSION="${MC_VERSION:-1.21.1}"
LOADER="${LOADER:-fabric}"
PLAYER_NAME="${PLAYER_NAME:-Player}"
GPU_MODE="${GPU_MODE:-auto}"
RESOLUTION="${RESOLUTION:-1280x720}"
JVM_ARGS="${JVM_ARGS:--Xmx4G}"

say() { echo "[minecraft-client] $*" >&2; }
die() { say "$*"; exit 1; }

[[ -z "${WORLD:-}" || -z "${SERVER:-}" ]] || die "set WORLD or SERVER, not both"
[[ "$PLAYER_NAME" =~ ^[A-Za-z0-9_]{1,16}$ ]] || die "PLAYER_NAME must be 1-16 letters, digits or underscores"

export DISPLAY=:99
rm -f /tmp/.X99-lock
Xvfb "$DISPLAY" -screen 0 "${RESOLUTION}x24" +extension GLX +render -noreset -nolisten tcp 2>/tmp/xvfb.log &
for _ in $(seq 50); do
  xdpyinfo >/dev/null 2>&1 && break
  sleep 0.1
done
xdpyinfo >/dev/null 2>&1 || die "Xvfb did not start: $(tail -n 3 /tmp/xvfb.log)"

# Mesa offers its software renderer as an EGL device too, so a working device is not enough.
uses_gpu() {
  local renderer
  renderer="$(timeout 20 vglrun -d "$1" glxinfo -B 2>/dev/null | grep 'OpenGL renderer string')" || return 1
  [[ "$renderer" != *llvmpipe* && "$renderer" != *softpipe* ]]
}

pick_gpu() {
  local device
  for device in ${VGL_DISPLAY:-egl0 egl1 egl2 /dev/dri/card*}; do
    if [[ "$device" != /dev/* || -e "$device" ]] && uses_gpu "$device"; then
      echo "$device"
      return 0
    fi
  done
  return 1
}

on_display=()
case "$GPU_MODE" in
  auto | virtualgl)
    if device="$(pick_gpu)"; then
      say "rendering on the GPU through VirtualGL ($device)"
      export VGL_DISPLAY="$device"
      on_display=(vglrun)
    elif [[ "$GPU_MODE" == virtualgl ]]; then
      die "GPU_MODE=virtualgl, but no GPU device works; pass --device /dev/dri or --gpus all"
    else
      say "no usable GPU, rendering in software"
    fi
    ;;
  software) say "rendering in software" ;;
  *) die "GPU_MODE must be auto, virtualgl or software" ;;
esac

vaapi=()
for node in /dev/dri/renderD*; do
  [[ ! -e "$node" ]] || vaapi=(-vaapi_device "$node" -vf "format=nv12,hwupload" -c:v h264_vaapi)
done
x264=(-pix_fmt yuv420p -c:v libx264 -preset ultrafast -tune zerolatency)

# A stream is watched by people, so the game gets a sound card: a sink nobody hears, whose
# monitor the stream records. Without a stream the game keeps OpenAL's silent device.
sound=()
if [[ -n "${STREAM_URL:-}" ]]; then
  export XDG_RUNTIME_DIR=/tmp/runtime-player
  install -d -m 700 "$XDG_RUNTIME_DIR"
  if pulseaudio --daemonize=yes --exit-idle-time=-1 --log-target=file:/tmp/pulse.log \
    --load="module-null-sink sink_name=game sink_properties=device.description=game" \
    && pactl set-default-sink game; then
    # Opus because WebRTC players decode nothing else that the stream could carry.
    sound=(-f pulse -i game.monitor -c:a libopus -b:a 96k)
  else
    say "no sound: PulseAudio did not start ($(tail -n 2 /tmp/pulse.log 2>/dev/null))"
    export ALSOFT_DRIVERS=null
  fi
else
  export ALSOFT_DRIVERS=null
fi

encodes() {
  timeout 20 ffmpeg -v quiet -f lavfi -i color=size=640x360:rate=30 -frames:v 5 "$@" -f null - </dev/null
}

stream() {
  local encoder=("${x264[@]}") name=x264
  if encodes -c:v h264_nvenc; then
    encoder=(-c:v h264_nvenc) name=NVENC
  elif ((${#vaapi[@]})) && encodes "${vaapi[@]}"; then
    encoder=("${vaapi[@]}") name=VA-API
  fi
  say "streaming the display to STREAM_URL ($name)"
  # WebRTC players cannot decode B-frames, and a short key frame interval lets one join quickly.
  while true; do
    # Xvfb's idle pointer is a black cross in the middle of the screen; nobody moves it.
    # With sound beside it, the default queue of 8 grabbed frames fills while ffmpeg waits on
    # the sound, and the grab then repeats one picture for most of a second, about once a second.
    ffmpeg -v error -f x11grab -thread_queue_size 1024 -draw_mouse 0 -framerate 30 -video_size "$RESOLUTION" -i "$DISPLAY" \
      "${sound[@]}" "${encoder[@]}" -bf 0 -g 60 -f rtsp -rtsp_transport tcp "$STREAM_URL" </dev/null || true
    sleep 5
  done
}
[[ -z "${STREAM_URL:-}" ]] || stream &

if (($#)); then
  exec "${on_display[@]}" "$@"
fi

game_dir=/data/game
mkdir -p "$game_dir/mods" "$game_dir/saves"

# Without a window manager the window never has focus, and the game would pause.
options="$game_dir/options.txt"
touch "$options"
for setting in pauseOnLostFocus:false onboardAccessibility:false narrator:0 tutorialStep:none; do
  sed -i "/^${setting%%:*}:/d" "$options"
  echo "$setting" >>"$options"
done
# Watchers see a dark cave as black at the default brightness; a player's own choice stays.
grep -q '^gamma:' "$options" || echo "gamma:${BRIGHTNESS:-1.0}" >>"$options"

export HMC_FILES_LOCATION=/data/headlessmc HMC_FILES_MC=/data/minecraft HMC_FILES_GAME="$game_dir"
export HMC_UPDATER_ENABLED=false HMC_JLINE_ENABLED=false
# An offline account may only render when HeadlessMC sees that it runs under Xvfb.
export HMC_XVFB_CHECK=true

auth=/data/headlessmc/.auth
account=()
if grep -qs '"provider"' "$auth/last/.accounts.json" && ! grep -qs '"provider": "offline"' "$auth/last/.accounts.json"; then
  say "using the Microsoft account stored in /data/headlessmc"
else
  # The id vanilla gives an offline player of this name, so that the same name keeps its
  # inventory across containers. HeadlessMC's own login only works interactively.
  hash="$(printf 'OfflinePlayer:%s' "$PLAYER_NAME" | md5sum)"
  variant="$(printf '%x' $((0x${hash:16:1} & 3 | 8)))"
  uuid="${hash:0:8}-${hash:8:4}-3${hash:13:3}-$variant${hash:17:3}-${hash:20:12}"
  mkdir -p "$auth/offline" "$auth/last"
  cat >"$auth/offline/.accounts.json" <<JSON
{"accounts": {"$PLAYER_NAME": {"provider": "offline", "name": "$PLAYER_NAME", "uuid": "$uuid",
  "token": "", "type": "msa", "xuid": ""}}, "version": 0}
JSON
  cat >"$auth/last/.accounts.json" <<JSON
{"accounts": {"latest": [{"provider": "offline", "name": "$PLAYER_NAME"}]}, "version": 0}
JSON
  account=(--offline)
fi

# The address the WorldDriver mod listens on must be reachable through published ports.
jvm="$JVM_ARGS -Dworlddriver.rpcHost=0.0.0.0 -Dworlddriver.mcpHost=0.0.0.0"
jvm+=" -Dworlddriver.mcpPort=39800 -Dworlddriver.rpcPort=39801"

launch=(headlessmc launch -res "$RESOLUTION" --jvm "$jvm")
[[ -z "${WORLD:-}" ]] || launch+=(--game "--quickPlaySingleplayer \"$WORLD\"")
[[ -z "${SERVER:-}" ]] || launch+=("--server=$SERVER")

# The game saves its world when it is asked to stop, but dies at once when its display does.
# So the signal goes to the game's own process group only, and Xvfb stays until that is gone.
set -m
"${on_display[@]}" "${launch[@]}" "${account[@]}" "$LOADER" "$MC_VERSION" </dev/null &
game=$!
trap 'say "stopping the game"; kill -TERM -- "-$game" 2>/dev/null || true' TERM INT
status=0
while kill -0 "$game" 2>/dev/null; do
  wait "$game" && status=0 || status=$?
done
while kill -0 -- "-$game" 2>/dev/null; do
  sleep 0.2
done
exit "$status"
