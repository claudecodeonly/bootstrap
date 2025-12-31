#!/usr/bin/env bash
set -euo pipefail

# Author: ChatGPT 5.2 Pro
# tmux-viewport -> ffmpeg drawtext -> tee muxer:
#   - one encode
#   - output #1: Twitch RTMP (with fifo recovery + drop on overflow)
#   - output #2: segmented .ts recording (direct, not blocked by Twitch)
#
# Start (INSIDE tmux):
#   export TWITCH_STREAM_KEY="live_XXXXXXXXXXXXXXXXXXXXXXXX"
#   ./stream.sh
#
# Stop:
#   ./stream.sh stop

STATE="/tmp/tmuxstream"
PIDFILE="${STATE}.pids"        # "cap_pid ff_loop_pid"
STOPFILE="${STATE}.stop"
PANEFILE="${STATE}.pane.txt"

LOG_FF="${STATE}.ffmpeg.log"
FFPID="${STATE}.ff.pid"

# --- config (env-overridable) ---
WIDTH="${WIDTH:-1280}"
HEIGHT="${HEIGHT:-720}"
FPS="${FPS:-60}"

CAP_INTERVAL="${CAP_INTERVAL:-0.10}"

VIDEO_BITRATE="${VIDEO_BITRATE:-3500k}"
AUDIO_BITRATE="${AUDIO_BITRATE:-128k}"

RECORD_DIR="${RECORD_DIR:-$HOME/recordings}"
SEGMENT_SECONDS="${SEGMENT_SECONDS:-900}"  # 15 min

FONT_FILE="${FONT_FILE:-/usr/share/fonts/truetype/dejavu/DejaVuSansMono.ttf}"
# If unset, script auto-computes to fit pane height into HEIGHT.
FONTSIZE="${FONTSIZE:-18}"
LINE_SPACING="${LINE_SPACING:-0}"

# tee->fifo behavior (applies to the Twitch slave; recording slave disables fifo)
# queue_size is "number of packets" buffered per fifo instance.
FIFO_QUEUE_SIZE="${FIFO_QUEUE_SIZE:-512}"
FIFO_RECOVERY_WAIT="${FIFO_RECOVERY_WAIT:-1}"
# --------------------------------

install_deps_if_missing() {
  if command -v ffmpeg >/dev/null 2>&1 && command -v tmux >/dev/null 2>&1 && [[ -f "${FONT_FILE}" ]]; then
    return 0
  fi
  echo "[deps] installing ffmpeg tmux fonts-dejavu-core..." >&2
  sudo apt-get update -y
  sudo apt-get install -y ffmpeg tmux fonts-dejavu-core
}

is_running() {
  [[ -f "${PIDFILE}" ]] || return 1
  local a b
  read -r a b < "${PIDFILE}" || return 1
  kill -0 "${a}" 2>/dev/null && kill -0 "${b}" 2>/dev/null
}

graceful_kill_ffmpeg_pidfile() {
  local f="$1"
  [[ -f "${f}" ]] || return 0
  local p
  p="$(cat "${f}" 2>/dev/null || true)"
  [[ "${p}" =~ ^[0-9]+$ ]] || return 0
  kill -0 "${p}" 2>/dev/null || return 0

  # SIGINT => ffmpeg flushes/closes cleanly (important for current segment)
  kill -INT "${p}" 2>/dev/null || true
  for _ in $(seq 1 100); do
    kill -0 "${p}" 2>/dev/null || break
    sleep 0.1
  done
  kill -0 "${p}" 2>/dev/null && kill -TERM "${p}" 2>/dev/null || true
  sleep 0.5
  kill -0 "${p}" 2>/dev/null && kill -KILL "${p}" 2>/dev/null || true
}

stop() {
  if [[ ! -f "${PIDFILE}" ]]; then
    echo "not running"
    exit 0
  fi

  touch "${STOPFILE}" 2>/dev/null || true

  graceful_kill_ffmpeg_pidfile "${FFPID}"

  local cap_pid ff_loop_pid
  read -r cap_pid ff_loop_pid < "${PIDFILE}" || true
  kill "${cap_pid:-0}" 2>/dev/null || true
  kill "${ff_loop_pid:-0}" 2>/dev/null || true

  rm -f "${PIDFILE}" "${STOPFILE}" "${FFPID}" 2>/dev/null || true
  echo "stopped"
}

start() {
  : "${TWITCH_STREAM_KEY:?set TWITCH_STREAM_KEY}"
  install_deps_if_missing

  if [[ -z "${TMUX:-}" ]]; then
    echo "ERROR: run inside tmux so we can capture the viewport." >&2
    echo "Try: tmux new -s live" >&2
    exit 2
  fi

  if is_running; then
    echo "already running"
    exit 0
  fi

  mkdir -p "${RECORD_DIR}"
  rm -f "${STOPFILE}" "${FFPID}" 2>/dev/null || true
  echo "NO SIGNAL" > "${PANEFILE}"

  local PANE="${CAPTURE_PANE:-${TMUX_PANE}}"

  # Auto-fontsize to make the captured viewport fill the video height.
  local rows fs
  rows="$(tmux display-message -p -t "${PANE}" "#{pane_height}" 2>/dev/null || echo 40)"
  fs="${FONTSIZE}"

  # 1) Capture tmux VISIBLE viewport (what you actually see).
  # Pass rows to subshell for consistent line count padding
  (
    set +o pipefail  # Disable pipefail in capture loop to avoid SIGPIPE crashes
    target_rows="${rows}"
    while [[ ! -f "${STOPFILE}" ]]; do
      if tmux capture-pane -p -t "${PANE}" > "${PANEFILE}.tmp" 2>/dev/null; then
        # Ensure constant line count by padding to pane height.
        # This prevents partial rendering when content doesn't fill the viewport.
        {
          cat "${PANEFILE}.tmp"
          # Append empty lines, then truncate to exactly target_rows
          for _ in $(seq 1 "${target_rows}"); do echo; done
        } | head -n "${target_rows}" | sed 's/^$/ /' > "${PANEFILE}.padded"
        mv -f "${PANEFILE}.padded" "${PANEFILE}"
        rm -f "${PANEFILE}.tmp" 2>/dev/null || true
      else
        # Pad "NO SIGNAL" to full height as well
        {
          printf "NO SIGNAL\n"
          for _ in $(seq 1 "${target_rows}"); do echo; done
        } | head -n "${target_rows}" > "${PANEFILE}"
      fi
      sleep "${CAP_INTERVAL}"
    done
  ) >/dev/null 2>&1 &
  local cap_pid=$!

  # drawtext overlay
  local VF
  VF="drawtext=fontfile=${FONT_FILE}:textfile=${PANEFILE}:reload=1:expansion=none:fontsize=${fs}:fontcolor=white:x=10:y=10:line_spacing=${LINE_SPACING},format=yuv420p"

  # Keyframes every 1s (helps “live-ness” / join latency)
  local GOP
  GOP="${FPS}"

  # fifo muxer options used by tee when -use_fifo 1 is set.
  # - drop_pkts_on_overflow=1 => Twitch output can't backpressure & stall recording
  # - attempt_recovery=1 + recovery_wait_time => reconnect on network/ingest blips
  # - restart_with_keyframe=1 => resume cleanly on a keyframe after recovery
  local FIFO_OPTS
  FIFO_OPTS="drop_pkts_on_overflow=1:attempt_recovery=1:recover_any_error=1:restart_with_keyframe=1:recovery_wait_time=${FIFO_RECOVERY_WAIT}:queue_size=${FIFO_QUEUE_SIZE}"

  # tee slave outputs:
  # - Twitch: onfail=ignore so Twitch failures don't abort ffmpeg (recording continues)
  # - Recording: use_fifo=0 so it is never “at the mercy” of Twitch side behavior
  local TEE_URL
  TEE_URL="\
[f=flv:onfail=ignore]rtmp://live.twitch.tv/app/${TWITCH_STREAM_KEY}\
|\
[use_fifo=0:f=segment:segment_time=${SEGMENT_SECONDS}:reset_timestamps=1:strftime=1]${RECORD_DIR}/%Y-%m-%d_%H-%M-%S.ts"

  # 2) Single ffmpeg loop (one encode, tee to Twitch + segments)
  (
    while [[ ! -f "${STOPFILE}" ]]; do
      ffmpeg -nostdin -hide_banner -nostats -loglevel error \
        -re -f lavfi -i "color=c=black:s=${WIDTH}x${HEIGHT}:r=${FPS}" \
        -re -f lavfi -i "anullsrc=r=48000:cl=stereo" \
        -map 0:v:0 -map 1:a:0 \
        -vf "${VF}" \
        -c:v libx264 -preset veryfast -tune zerolatency \
        -g "${GOP}" -keyint_min "${GOP}" -sc_threshold 0 \
        -b:v "${VIDEO_BITRATE}" -maxrate "${VIDEO_BITRATE}" -bufsize "${VIDEO_BITRATE}" \
        -c:a aac -b:a "${AUDIO_BITRATE}" -ar 48000 -ac 2 \
        -f tee -use_fifo 1 -fifo_options "${FIFO_OPTS}" \
        "${TEE_URL}" &

      echo $! > "${FFPID}"
      wait "$(cat "${FFPID}")" || true
      rm -f "${FFPID}" 2>/dev/null || true

      [[ -f "${STOPFILE}" ]] && break
      sleep 1
    done
  ) >> "${LOG_FF}" 2>&1 &
  local ff_loop_pid=$!

  echo "${cap_pid} ${ff_loop_pid}" > "${PIDFILE}"
  clear
}

case "${1:-start}" in
  stop) stop ;;
  start|"") start ;;
  *) echo "usage: $0 [start|stop]" >&2; exit 2 ;;
esac
