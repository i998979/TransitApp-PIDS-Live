#!/usr/bin/env bash
set -Eeuo pipefail

: "${TARGET_URL:?TARGET_URL is required}"
: "${YOUTUBE_STREAM_KEY:?Add YOUTUBE_STREAM_KEY in GitHub repository secrets}"
: "${GH_HANDOVER_TOKEN:?Add GH_HANDOVER_TOKEN in GitHub repository secrets}"
: "${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is required}"
: "${GITHUB_REF_NAME:?GITHUB_REF_NAME is required}"
: "${VIDEO_WIDTH:=1920}"
: "${VIDEO_HEIGHT:=1080}"
: "${FPS:=30}"
: "${SESSION_MINUTES:=15}"
: "${HANDOVER_LEAD_MINUTES:=5}"
: "${HANDOVER_ROLE:=ACTIVE}"
: "${HANDOVER_SESSION_ID:=}"
: "${HANDOVER_ENDPOINT:=PRIMARY}"
: "${MAX_FFMPEG_RESTARTS:=3}"
: "${FFMPEG_RESTART_DELAY:=5}"

if [[ "$HANDOVER_ENDPOINT" != "PRIMARY" && "$HANDOVER_ENDPOINT" != "BACKUP" ]]; then
  echo "HANDOVER_ENDPOINT must be PRIMARY or BACKUP."
  exit 1
fi

if [[ ! "$YOUTUBE_STREAM_KEY" =~ ^[A-Za-z0-9_-]+$ ]]; then
  echo "Stream key contains unexpected characters; refusing to continue."
  exit 1
fi

if [[ ! "$GH_HANDOVER_TOKEN" ]]; then
  echo "GH_HANDOVER_TOKEN is empty."
  exit 1
fi

PLAYWRIGHT_DIR="$HOME/.local/pids-live/node_modules/playwright"
if [[ ! -d "$PLAYWRIGHT_DIR" ]]; then
  echo "Cached Playwright package is missing. Run the workflow installation step first."
  exit 1
fi

CHROME="$(node -e "console.log(require(process.env.HOME + '/.local/pids-live/node_modules/playwright').chromium.executablePath())")"
if [[ ! -x "$CHROME" ]]; then
  echo "Cached Chromium executable is missing: $CHROME"
  exit 1
fi

API_BASE="https://api.github.com/repos/$GITHUB_REPOSITORY"
VARIABLE_URL="$API_BASE/actions/variables/PIDS_HANDOVER_STATE"
api_headers=(-H "Accept: application/vnd.github+json" -H "Authorization: Bearer $GH_HANDOVER_TOKEN" -H "X-GitHub-Api-Version: 2022-11-28")

CURL_RETRY=(--connect-timeout 10 --max-time 30 --retry 3 --retry-delay 2 --retry-all-errors)
CURL_READ_RETRY=(--connect-timeout 5 --max-time 10 --retry 1 --retry-delay 1 --retry-all-errors)
HANDOVER_PREPARE_TIMEOUT_SECONDS="${HANDOVER_PREPARE_TIMEOUT_SECONDS:-1800}"
HANDOVER_ACTIVE_TIMEOUT_SECONDS="${HANDOVER_ACTIVE_TIMEOUT_SECONDS:-180}"

get_handover_state() {
  curl --silent --show-error --fail "${CURL_READ_RETRY[@]}" "${api_headers[@]}" "$VARIABLE_URL" | jq -er '.value'
}

set_handover_state() {
  local value="$1"
  local payload code attempt=0 delay=5
  payload="$(jq -nc --arg name "PIDS_HANDOVER_STATE" --arg value "$value" '{name:$name,value:$value}')"
  while true; do
    code="$(curl --silent --show-error "${CURL_RETRY[@]}" "${api_headers[@]}" -o /tmp/pids-variable-response.json -w '%{http_code}' -X PATCH -H 'Content-Type: application/json' --data "$payload" "$VARIABLE_URL" || true)"
    if [[ "$code" == "204" ]]; then return 0; fi
    if [[ "$code" == "404" ]]; then
      code="$(curl --silent --show-error "${CURL_RETRY[@]}" "${api_headers[@]}" -o /tmp/pids-variable-response.json -w '%{http_code}' -X POST -H 'Content-Type: application/json' --data "$payload" "$API_BASE/actions/variables" || true)"
      if [[ "$code" == "201" || "$code" == "204" ]]; then return 0; fi
    fi
    if [[ "$code" != "000" && "$code" != "429" && ! "$code" =~ ^5[0-9][0-9]$ ]]; then
      echo "Handover variable update rejected (HTTP ${code:-unknown}); keeping the current stream alive and retrying."
      cat /tmp/pids-variable-response.json 2>/dev/null || true
    fi
    attempt=$((attempt + 1))
    echo "Handover variable update failed (HTTP ${code:-unknown}); retry $attempt in ${delay}s."
    sleep "$delay"
    (( delay < 60 )) && delay=$((delay * 2))
    (( delay > 60 )) && delay=60
  done
}
dispatch_prepare() {
  local session_id="$1"
  local endpoint="$2"
  local payload
  payload="$(jq -nc --arg ref "$GITHUB_REF_NAME" --arg session_id "$session_id" --arg endpoint "$endpoint" '{ref:$ref,inputs:{session_id:$session_id,endpoint:$endpoint}}')"
  curl --silent --show-error --fail "${CURL_RETRY[@]}" "${api_headers[@]}" -X POST -H 'Content-Type: application/json' --data "$payload" "$API_BASE/actions/workflows/prepare.yml/dispatches" >/dev/null
}

dispatch_fallback() {
  local fallback_endpoint="PRIMARY"
  [[ "$HANDOVER_ENDPOINT" == "PRIMARY" ]] && fallback_endpoint="BACKUP"
  local payload
  payload="$(jq -nc --arg ref "$GITHUB_REF_NAME" --arg endpoint "$fallback_endpoint" '{ref:$ref,inputs:{handover_fallback:"true",handover_endpoint:$endpoint}}')"
  curl --silent --show-error --fail "${api_headers[@]}" -X POST -H 'Content-Type: application/json' --data "$payload" "$API_BASE/actions/workflows/live.yml/dispatches" >/dev/null
}

# A scheduled or fallback Live run must not create a second stream chain.
if [[ "$HANDOVER_ROLE" != "PREPARE" && "${HANDOVER_FALLBACK:-false}" != "true" ]]; then
  ACTIVE_PREPARES="$(curl --silent --show-error --fail "${CURL_RETRY[@]}" "${api_headers[@]}" "$API_BASE/actions/workflows/prepare.yml/runs?status=in_progress&per_page=100" | jq -r '.total_count // 0')"
  if (( ACTIVE_PREPARES > 0 )); then
    echo "A prepared worker chain is already active ($ACTIVE_PREPARES run(s)); skipping duplicate Live start."
    exit 0
  fi
fi

# Prepare the virtual audio output and display server.
export XDG_RUNTIME_DIR="${RUNNER_TEMP:-/tmp}/pids-audio-runtime"
mkdir -p "$XDG_RUNTIME_DIR"
chmod 700 "$XDG_RUNTIME_DIR"
pulseaudio --kill 2>/dev/null || true
pulseaudio --start --exit-idle-time=-1 --log-target=stderr
pactl load-module module-null-sink sink_name=pids_sink sink_properties=device.description=PIDS_Audio
pactl set-default-sink pids_sink
AUDIO_SOURCE="pids_sink.monitor"

export DISPLAY=:99
Xvfb "$DISPLAY" -screen 0 "${VIDEO_WIDTH}x${VIDEO_HEIGHT}x24" -ac +extension RANDR &
XVFB_PID=$!
FFMPEG_PID=""
BROWSER_PID=""
CLOCK_MONITOR_PID=""
FFMPEG_RESTARTS=0

cleanup() {
  set +e
  [[ -n "$FFMPEG_PID" ]] && kill "$FFMPEG_PID" 2>/dev/null
  [[ -n "$BROWSER_PID" ]] && kill "$BROWSER_PID" 2>/dev/null
  [[ -n "$CLOCK_MONITOR_PID" ]] && kill "$CLOCK_MONITOR_PID" 2>/dev/null
  [[ -n "$XVFB_PID" ]] && kill "$XVFB_PID" 2>/dev/null
  pulseaudio --kill 2>/dev/null
  wait 2>/dev/null
}
trap cleanup EXIT INT TERM

sleep 3
"$CHROME" \
  --no-sandbox \
  --disable-dev-shm-usage \
  --disable-gpu \
  --disable-background-timer-throttling \
  --disable-renderer-backgrounding \
  --disable-backgrounding-occluded-windows \
  --autoplay-policy=no-user-gesture-required \
  --no-first-run \
  --disable-infobars \
  --remote-debugging-address=127.0.0.1 \
  --remote-debugging-port=9222 \
  --kiosk \
  --window-size="${VIDEO_WIDTH},${VIDEO_HEIGHT}" \
  "$TARGET_URL" &
BROWSER_PID=$!

echo "Waiting for the PIDS page to render..."
sleep 25

# Compare the runner's Hong Kong time with the clock currently rendered by the page.
# The page clock is the time visible in the captured PIDS panels.
node <<'NODE' 2>&1 &
const {chromium} = require(process.env.HOME + "/.local/pids-live/node_modules/playwright");
const format = new Intl.DateTimeFormat("en-GB", {
  timeZone: "Asia/Hong_Kong", hour: "2-digit", minute: "2-digit",
  second: "2-digit", hourCycle: "h23"
});
(async () => {
  let browser = null;
  while (true) {
    const workerTime = format.format(new Date());
    try {
      if (!browser || !browser.isConnected()) {
        browser = await chromium.connectOverCDP("http://127.0.0.1:9222", {timeout: 5000});
      }
      const pages = browser.contexts().flatMap(context => context.pages());
      const page = pages.find(candidate => candidate.url().startsWith(process.env.TARGET_URL.split("?")[0]));
      if (!page) {
        console.log(`[${workerTime}] Worker Time: ${workerTime} | Output Frame Time: WAITING_FOR_PAGE`);
      } else {
        const frameTime = await page.evaluate(() =>
          document.querySelector(".panel-clock")?.textContent?.trim() || "NOT_RENDERED"
        );
        let difference = "N/A";
        if (/^\\d{2}:\\d{2}$/.test(frameTime)) {
          const [wh, wm] = workerTime.split(":").map(Number);
          const [fh, fm] = frameTime.split(":").map(Number);
          let minutes = (wh * 60 + wm) - (fh * 60 + fm);
          if (minutes > 720) minutes -= 1440;
          if (minutes < -720) minutes += 1440;
          difference = `${minutes >= 0 ? "+" : ""}${minutes} min`;
        }
        console.log(`[${workerTime}] Worker Time: ${workerTime} | Output Frame Time: ${frameTime} | Difference: ${difference}`);
      }
    } catch (error) {
      console.log(`[${workerTime}] Worker Time: ${workerTime} | Output Frame Time: UNAVAILABLE | ${error.message}`);
      browser = null;
    }
    await new Promise(resolve => setTimeout(resolve, 5000));
  }
})();
NODE
CLOCK_MONITOR_PID=$!
echo "Started visible-frame clock monitor (PID $CLOCK_MONITOR_PID); logging every 5 seconds."

case "$HANDOVER_ENDPOINT" in
  PRIMARY) RTMP_URL="rtmps://a.rtmps.youtube.com:443/live2/${YOUTUBE_STREAM_KEY}" ;;
  BACKUP) RTMP_URL="rtmps://b.rtmps.youtube.com:443/live2/${YOUTUBE_STREAM_KEY}?backup=1" ;;
esac
DURATION_SECONDS=$((SESSION_MINUTES * 60))
LEAD_SECONDS=$((HANDOVER_LEAD_MINUTES * 60))
PREPARE_AT=$((DURATION_SECONDS - LEAD_SECONDS))

FFMPEG_LOG="/tmp/pids-ffmpeg.log"
FFMPEG_PROGRESS="/tmp/pids-ffmpeg-progress"

ffmpeg_is_running() {
  local process_state
  process_state="$(ps -o stat= -p "$FFMPEG_PID" 2>/dev/null | tr -d '[:space:]' || true)"
  [[ -n "$process_state" && "$process_state" != Z* ]]
}

ffmpeg_check_health() {
  local status=0
  if ! ffmpeg_is_running; then
    wait "$FFMPEG_PID" || status=$?
    echo "FFmpeg exited (status $status)."
    FFMPEG_PID=""
    return 1
  fi

  local now last_progress
  now="$(date +%s)"
  if [[ -f "$FFMPEG_PROGRESS" ]]; then
    last_progress="$(stat -c %Y "$FFMPEG_PROGRESS")"
    if (( now - last_progress > 90 )); then
      echo "FFmpeg progress has stalled for more than 90 seconds; stopping it."
      kill "$FFMPEG_PID" 2>/dev/null || true
      sleep 2
      kill -KILL "$FFMPEG_PID" 2>/dev/null || true
      wait "$FFMPEG_PID" || true
      FFMPEG_PID=""
      return 1
    fi
  fi
  return 0
}

start_ffmpeg() {
  : > "$FFMPEG_LOG"
  : > "$FFMPEG_PROGRESS"
  ffmpeg \
    -hide_banner \
    -loglevel info \
    -nostats \
    -stats_period 5 \
    -progress "$FFMPEG_PROGRESS" \
    -thread_queue_size 512 \
    -f x11grab \
    -draw_mouse 0 \
    -framerate "$FPS" \
    -video_size "${VIDEO_WIDTH}x${VIDEO_HEIGHT}" \
    -i "${DISPLAY}.0" \
    -f pulse \
    -i "$AUDIO_SOURCE" \
    -map 0:v:0 \
    -map 1:a:0 \
    -c:v libx264 \
    -preset veryfast \
    -tune zerolatency \
    -pix_fmt yuv420p \
    -r "$FPS" \
    -g "$((FPS * 2))" \
    -b:v 4500k \
    -maxrate 4500k \
    -bufsize 9000k \
    -c:a aac \
    -b:a 128k \
    -ar 44100 \
    -rw_timeout 15000000 \
    -f flv \
    "$RTMP_URL" 2>>"$FFMPEG_LOG" &
  FFMPEG_PID=$!
}

restart_ffmpeg() {
  local delay status
  while true; do
    FFMPEG_RESTARTS=$((FFMPEG_RESTARTS + 1))
    if (( FFMPEG_RESTARTS <= 4 )); then
      delay=$((FFMPEG_RESTART_DELAY * (2 ** (FFMPEG_RESTARTS - 1))))
    else
      delay=60
    fi
    (( delay > 60 )) && delay=60
    echo "Attempting FFmpeg recovery (attempt $FFMPEG_RESTARTS; next retry in ${delay}s)."
    tail -n 30 "$FFMPEG_LOG" || true
    sleep "$delay"

    start_ffmpeg
    sleep 8
    if ffmpeg_is_running; then
      echo "FFmpeg recovery process started."
      return 0
    fi

    status=unknown
    wait "$FFMPEG_PID" || status=$?
    echo "FFmpeg recovery attempt exited (status $status); retrying."
    FFMPEG_PID=""
  done
}

if [[ "$HANDOVER_ROLE" == "PREPARE" ]]; then
  if [[ -z "$HANDOVER_SESSION_ID" ]]; then
    echo "HANDOVER_SESSION_ID is required for PREPARE role."
    exit 1
  fi
  if [[ "$(get_handover_state)" != "$HANDOVER_SESSION_ID:PREPARING" ]]; then
    echo "This prepare run has been superseded; exiting without taking over."
    exit 0
  fi
  kill -0 "$BROWSER_PID" || { echo "Chromium exited during preparation."; exit 1; }
  kill -0 "$XVFB_PID" || { echo "Xvfb exited during preparation."; exit 1; }
  pactl info >/dev/null
  ffmpeg -hide_banner -loglevel error -f x11grab -video_size "${VIDEO_WIDTH}x${VIDEO_HEIGHT}" -framerate 5 -i "${DISPLAY}.0" -f pulse -i "$AUDIO_SOURCE" -t 2 -f null - >/tmp/pids-smoke-test.log 2>&1 || { cat /tmp/pids-smoke-test.log; echo "Local video/audio capture test failed."; exit 1; }
  kill -0 "$BROWSER_PID" || { echo "Chromium exited after capture test."; exit 1; }
  echo "Local capture passed; starting $HANDOVER_ENDPOINT ingest while current worker remains live."
  start_ffmpeg
  sleep 15
  if ! ffmpeg_is_running || ! grep -q "out_time=" "$FFMPEG_PROGRESS" || ! grep -Eq "^total_size=[1-9][0-9]*$" "$FFMPEG_PROGRESS"; then
    echo "Prepared ingest did not demonstrate active output; refusing READY."
    tail -n 100 "$FFMPEG_LOG" || true
    exit 1
  fi
  echo "Prepared ingest is transmitting data; advertising READY."
  set_handover_state "$HANDOVER_SESSION_ID:READY"
  READY_DEADLINE=$((SECONDS + 600))
  until [[ "$(get_handover_state)" == "$HANDOVER_SESSION_ID:GO" ]]; do
    current_state="$(get_handover_state 2>/dev/null || true)"
    if [[ "$current_state" == "$HANDOVER_SESSION_ID:FAILED" || "$current_state" == "$HANDOVER_SESSION_ID:ABORTED" ]]; then
      echo "Coordinator aborted this prepare session ($current_state)."
      exit 1
    fi
    if (( SECONDS >= READY_DEADLINE )); then echo "Timed out waiting for handover GO signal."; exit 1; fi
    if ! ffmpeg_check_health; then echo "Prepared ingest failed while waiting for GO."; tail -n 100 "$FFMPEG_LOG" || true; exit 1; fi
    sleep 3
  done
  if [[ "$(get_handover_state 2>/dev/null || true)" != "$HANDOVER_SESSION_ID:GO" ]]; then echo "Handover was aborted; refusing to claim the stream."; exit 1; fi
  set_handover_state "$HANDOVER_SESSION_ID:ACTIVE"
  echo "New worker confirmed ACTIVE on $HANDOVER_ENDPOINT."
else
  start_ffmpeg
fi
STARTED_AT=$SECONDS
PREPARE_DISPATCH_AFTER=60
HANDOVER_AT=$((STARTED_AT + PREPARE_AT))

# Start preparing the next runner early; its browser/audio setup can take several minutes.
while (( SECONDS - STARTED_AT < PREPARE_DISPATCH_AFTER )); do
  if ! ffmpeg_check_health && ! restart_ffmpeg; then
    echo "FFmpeg failed before prepare dispatch and recovery was unsuccessful."
    dispatch_fallback || true
    exit 1
  fi
  sleep 5
done

if [[ "$HANDOVER_ENDPOINT" == "PRIMARY" ]]; then NEXT_ENDPOINT="BACKUP"; else NEXT_ENDPOINT="PRIMARY"; fi
NEXT_SESSION_ID="${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}-$(date +%s)"
echo "Dispatching prepared worker for $NEXT_ENDPOINT ingest: $NEXT_SESSION_ID"
set_handover_state "$NEXT_SESSION_ID:PREPARING"
while ! dispatch_prepare "$NEXT_SESSION_ID" "$NEXT_ENDPOINT"; do
  echo "Could not dispatch prepare worker; keeping current stream alive and retrying in 30s."
  if ! ffmpeg_check_health; then restart_ffmpeg; fi
  sleep 30
done
PREPARE_DEADLINE=$((SECONDS + HANDOVER_PREPARE_TIMEOUT_SECONDS))

# Keep the current stream alive until the planned handover time.
while (( SECONDS < HANDOVER_AT )); do
  if ! ffmpeg_check_health && ! restart_ffmpeg; then
    echo "Current FFmpeg failed before the handover window; recovery was unsuccessful."
    dispatch_fallback || true
    exit 1
  fi
  sleep 5
done

# Do not relinquish the current stream until the next worker has passed
# local capture checks. Failed prepare runs are retried with fresh session IDs.
PREPARE_FAILURES=0
while true; do
  CURRENT_STATE="$(get_handover_state 2>/dev/null || true)"
  if [[ "$CURRENT_STATE" == "$NEXT_SESSION_ID:PREPARING" ]] && (( SECONDS >= PREPARE_DEADLINE )); then
    echo "Prepare worker did not report READY within ${HANDOVER_PREPARE_TIMEOUT_SECONDS}s; aborting this attempt."
    set_handover_state "$NEXT_SESSION_ID:ABORTED"
    CURRENT_STATE="$NEXT_SESSION_ID:ABORTED"
  fi

  if [[ "$CURRENT_STATE" == "$NEXT_SESSION_ID:READY" ]]; then
    echo "Next worker passed preparation; requesting handover while keeping the current stream live."
    while ! set_handover_state "$NEXT_SESSION_ID:GO"; do
      echo "GO could not be published; current stream remains active. Retrying in 15s."
      if ! ffmpeg_check_health && ! restart_ffmpeg; then
        echo "Current stream failed while GO publication was unavailable."
        dispatch_fallback || true
        exit 1
      fi
      sleep 15
    done
    echo "Handover GO sent; keeping the old stream live until ACTIVE is confirmed."
    ACTIVE_DEADLINE=$((SECONDS + HANDOVER_ACTIVE_TIMEOUT_SECONDS))
    while true; do
      CURRENT_STATE="$(get_handover_state 2>/dev/null || true)"
      if [[ "$CURRENT_STATE" == "$NEXT_SESSION_ID:ACTIVE" ]]; then
        echo "New worker confirmed ACTIVE; stopping the old stream."
        kill "$FFMPEG_PID"
        wait "$FFMPEG_PID" || true
        FFMPEG_PID=""
        exit 0
      fi
      if [[ "$CURRENT_STATE" == "$NEXT_SESSION_ID:FAILED" || "$CURRENT_STATE" == "$NEXT_SESSION_ID:ABORTED" ]]; then
        echo "New worker did not take over; retaining the current stream."
        break
      fi
      if (( SECONDS >= ACTIVE_DEADLINE )); then
        # Only abort if the shared state still belongs to this session and is
        # still GO. Never overwrite a newer worker's state.
        LATEST_STATE="$(get_handover_state 2>/dev/null || true)"
        if [[ "$LATEST_STATE" == "$NEXT_SESSION_ID:ACTIVE" ]]; then
          echo "New worker became ACTIVE at the deadline; stopping the old stream."
          kill "$FFMPEG_PID"
          wait "$FFMPEG_PID" || true
          FFMPEG_PID=""
          exit 0
        elif [[ "$LATEST_STATE" == "$NEXT_SESSION_ID:GO" ]]; then
          echo "Worker did not confirm ACTIVE within ${HANDOVER_ACTIVE_TIMEOUT_SECONDS}s; aborting and retrying without stopping the old stream."
          set_handover_state "$NEXT_SESSION_ID:ABORTED"
          break
        elif [[ "$LATEST_STATE" == "$NEXT_SESSION_ID:FAILED" || "$LATEST_STATE" == "$NEXT_SESSION_ID:ABORTED" ]]; then
          echo "Prepare worker failed at the handover deadline; retaining the current stream."
          break
        else
          echo "Handover state is unavailable or has changed; retaining the current stream and checking again."
          ACTIVE_DEADLINE=$((SECONDS + 30))
        fi
      fi
      if ! ffmpeg_check_health; then restart_ffmpeg; fi
      sleep 3
    done
  fi

  if [[ "$CURRENT_STATE" == "$NEXT_SESSION_ID:FAILED" || "$CURRENT_STATE" == "$NEXT_SESSION_ID:ABORTED" ]]; then
    PREPARE_FAILURES=$((PREPARE_FAILURES + 1))
    echo "Prepare attempt $PREPARE_FAILURES failed; retaining current stream."
    NEXT_SESSION_ID="${GITHUB_RUN_ID:-manual}-${GITHUB_RUN_ATTEMPT:-1}-retry-${PREPARE_FAILURES}-$(date +%s)"
    set_handover_state "$NEXT_SESSION_ID:PREPARING"
    while ! dispatch_prepare "$NEXT_SESSION_ID" "$NEXT_ENDPOINT"; do
      echo "Prepare dispatch failed; retrying in 30s while current stream remains active."
      if ! ffmpeg_check_health; then restart_ffmpeg; fi
      sleep 30
    done
    PREPARE_DEADLINE=$((SECONDS + HANDOVER_PREPARE_TIMEOUT_SECONDS))
    continue
  fi

  if ! ffmpeg_check_health; then restart_ffmpeg; fi
  sleep 3
done
