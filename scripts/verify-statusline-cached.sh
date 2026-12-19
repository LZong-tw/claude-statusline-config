#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture_dir="$(mktemp -d "${TMPDIR:-/tmp}/statusline-cached-fixture.XXXXXX")"
trap 'rm -rf "$fixture_dir"' EXIT

cat >"$fixture_dir/session.jsonl" <<'JSONL'
{"type":"user"}
{"type":"assistant","message":{"model":"Kimi-K3","usage":{"cache_read_input_tokens":900,"cache_creation_input_tokens":0,"input_tokens":100,"output_tokens":10}}}
JSONL

payload="$(
  node - "$fixture_dir/session.jsonl" <<'NODE'
const transcript = process.argv[2];
process.stdout.write(JSON.stringify({
  transcript_path: transcript,
  cwd: process.cwd(),
  workspace: { current_dir: process.cwd() },
  model: { display_name: 'Claude Sonnet 4.6' },
}));
NODE
)"

cache_dir="$fixture_dir/cache"
mkdir "$cache_dir"
cache_key="$(
  STATUSLINE_PAYLOAD="$payload" node - <<'NODE'
const crypto = require('node:crypto');
let payload = {};
try {
  payload = JSON.parse(process.env.STATUSLINE_PAYLOAD || '{}');
} catch {}
const identity = payload.transcript_path
  || payload.transcriptPath
  || payload.workspace?.current_dir
  || payload.cwd
  || 'global';
process.stdout.write(crypto.createHash('sha1').update(String(identity)).digest('hex'));
NODE
)"
: >"$cache_dir/statusline.$cache_key.txt"

fakebin="$fixture_dir/bin"
mkdir "$fakebin" "$fixture_dir/home"
ln -s "$(command -v node)" "$fakebin/node"

output="$(
  printf '%s' "$payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    CLAUDE_STATUSLINE_TTL_SECONDS=999 \
    "$root/statusline-cached.sh"
)"

if [[ -z "$output" ]]; then
  echo "statusline-cached fallback must not return blank output" >&2
  exit 1
fi

if [[ "$output" != *"Sonnet 4.6"* ]]; then
  echo "statusline-cached fallback should include the model label" >&2
  printf '%s\n' "$output" >&2
  exit 1
fi

if [[ "$output" != *"ReadCache:"* ]]; then
  echo "statusline-cached fallback should include cache metrics" >&2
  printf '%s\n' "$output" >&2
  exit 1
fi

fallback_payload="$(node - "$fixture_dir/session.jsonl" <<'NODE'
const transcript = process.argv[2];
process.stdout.write(JSON.stringify({
  transcript_path: transcript,
  cwd: process.cwd(),
  workspace: { current_dir: process.cwd() },
  model: { display_name: 'Claude Sonnet 4.6' },
  context_window: {
    context_window_size: 1000000,
    total_input_tokens: 120000,
    total_output_tokens: 3456,
    current_usage: {
      input_tokens: 100000,
      output_tokens: 3456,
      cache_read_input_tokens: 16000,
      cache_creation_input_tokens: 512,
    },
  },
  cost: { total_cost_usd: 12.34 },
}));
NODE
)"

fallback_output="$(
  printf '%s' "$fallback_payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    CCSTATUSLINE_BIN=/bin/false \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    CLAUDE_STATUSLINE_TTL_SECONDS=0 \
    "$root/statusline-cached.sh"
)"

for marker in 'In: 120k' 'Out: 3.5k' 'Total: 123.5k' 'Cost: $12.34' 'Context:'; do
  if [[ "$fallback_output" != *"$marker"* ]]; then
    echo "statusline-cached fallback should preserve $marker" >&2
    printf '%s\n' "$fallback_output" >&2
    exit 1
  fi
done

rm -f "$cache_dir"/statusline.*.txt
captured="$fixture_dir/captured.json"
fake_ccstatusline="$fixture_dir/fake-ccstatusline.sh"
cat >"$fake_ccstatusline" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
cat >"$CAPTURED_PAYLOAD"
printf 'enriched-ok\n'
SH
chmod +x "$fake_ccstatusline"

enriched_output="$(
  printf '%s' "$payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    CAPTURED_PAYLOAD="$captured" \
    CCSTATUSLINE_BIN="$fake_ccstatusline" \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    AIRCLAUDE_STATUSLINE_CONTEXT_WINDOW=1000000 \
    AIRCLAUDE_STATUSLINE_PRICE_MAP_JSON='{"Kimi-K3":{"input":3,"inputCacheHit":0.3,"output":15}}' \
    "$root/statusline-cached.sh"
)"

if [[ "$enriched_output" != "enriched-ok" ]]; then
  echo "statusline-cached should pass an enriched payload to ccstatusline" >&2
  printf '%s\n' "$enriched_output" >&2
  exit 1
fi

node - "$captured" <<'NODE'
const fs = require('node:fs');
const payload = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'));
if (payload.context_window?.current_usage?.input_tokens !== 100
  || payload.context_window?.current_usage?.cache_read_input_tokens !== 900) {
  throw new Error(`missing current usage: ${JSON.stringify(payload.context_window)}`);
}
if (payload.cost?.total_cost_usd !== 0.00072) {
  throw new Error(`missing Kimi cost: ${JSON.stringify(payload.cost)}`);
}
NODE

# A fresh cache entry must be served as is, without starting ccstatusline or the
# renderer. GNU stat (Linux, Git Bash) reads `stat -f` as "file system status",
# which used to make every entry look expired.
render_log="$fixture_dir/renders.log"
counting_ccstatusline="$fixture_dir/counting-ccstatusline.sh"
cat >"$counting_ccstatusline" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
echo ccstatusline >>"$RENDER_LOG"
printf 'rendered\n'
SH
chmod +x "$counting_ccstatusline"
counting_renderer="$fixture_dir/counting-renderer.mjs"
cat >"$counting_renderer" <<'JS'
import fs from 'node:fs';
fs.appendFileSync(process.env.RENDER_LOG, 'renderer\n');
JS

run_counted() {
  printf '%s' "$payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    RENDER_LOG="$render_log" \
    CCSTATUSLINE_BIN="$counting_ccstatusline" \
    CLAUDE_STATUSLINE_FAST_RENDERER="$counting_renderer" \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    CLAUDE_STATUSLINE_TTL_SECONDS="$1" \
    "$root/statusline-cached.sh"
}

cached_entry="$cache_dir/statusline.$cache_key.txt"
printf 'from-cache\n' >"$cached_entry"
: >"$render_log"
hit_output="$(run_counted 999)"
if [[ "$hit_output" != "from-cache" || -s "$render_log" ]]; then
  echo "statusline-cached should serve a fresh cache entry without rendering" >&2
  printf 'output: %s\nstarted: %s\n' "$hit_output" "$(tr '\n' ' ' <"$render_log")" >&2
  exit 1
fi

touch -t 202001010000 "$cached_entry"
expired_output="$(run_counted 5)"
if [[ "$expired_output" != "rendered" ]]; then
  echo "statusline-cached should render again once the cache entry expires" >&2
  printf '%s\n' "$expired_output" >&2
  exit 1
fi

# On a refresh, every widget value comes from one renderer run, and each one must
# match what the widget would print by starting the renderer itself.
rm -f "$cache_dir"/statusline.*.txt
batch_ccstatusline="$fixture_dir/batch-ccstatusline.sh"
cat >"$batch_ccstatusline" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
enriched="$(cat)"
[[ -d "$STATUSLINE_BATCH" ]]
printf '%s\n' "$STATUSLINE_BATCH" >"$BATCH_SEEN"
for mode in model recent read savings roi creation input; do
  single="$(printf '%s' "$enriched" | node "$RENDERER" "$mode")"
  if [[ "$single" != "$(<"$STATUSLINE_BATCH/$mode")" ]]; then
    echo "batch value for $mode differs from '$single'"
    exit 0
  fi
done
echo batch-ok
SH
chmod +x "$batch_ccstatusline"
batch_output="$(
  printf '%s' "$payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    BATCH_SEEN="$fixture_dir/batch-seen" \
    RENDERER="$root/statusline-fast.mjs" \
    CCSTATUSLINE_BIN="$batch_ccstatusline" \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    "$root/statusline-cached.sh"
)"
if [[ "$batch_output" != "batch-ok" ]]; then
  printf 'statusline-cached batch: %s\n' "$batch_output" >&2
  exit 1
fi
if [[ -e "$(<"$fixture_dir/batch-seen")" ]]; then
  echo "statusline-cached should remove its batch directory" >&2
  exit 1
fi

# Output with a timed-out widget is shown, but not served again from the cache.
rm -f "$cached_entry"
timeout_ccstatusline="$fixture_dir/timeout-ccstatusline.sh"
cat >"$timeout_ccstatusline" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'model [Timeout]\n'
SH
chmod +x "$timeout_ccstatusline"
timeout_output="$(
  printf '%s' "$payload" | env \
    PATH="$fakebin:/usr/bin:/bin" \
    HOME="$fixture_dir/home" \
    CCSTATUSLINE_BIN="$timeout_ccstatusline" \
    CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
    "$root/statusline-cached.sh"
)"
if [[ "$timeout_output" != "model [Timeout]" || -e "$cached_entry" ]]; then
  echo "statusline-cached must not cache output with a timed-out widget" >&2
  exit 1
fi

# An interrupted run leaves no temporary files behind.
interrupt_tmp="$fixture_dir/interrupt-tmp"
mkdir -p "$interrupt_tmp"
slow_ccstatusline="$fixture_dir/slow-ccstatusline.sh"
cat >"$slow_ccstatusline" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
: >"$SLOW_STARTED"
sleep 1
SH
chmod +x "$slow_ccstatusline"
rm -f "$cached_entry"
printf '%s' "$payload" >"$fixture_dir/payload.json"
env PATH="$fakebin:/usr/bin:/bin" \
  HOME="$fixture_dir/home" \
  TMPDIR="$interrupt_tmp" \
  SLOW_STARTED="$fixture_dir/slow-started" \
  CCSTATUSLINE_BIN="$slow_ccstatusline" \
  CLAUDE_STATUSLINE_CACHE_DIR="$cache_dir" \
  "$root/statusline-cached.sh" <"$fixture_dir/payload.json" >/dev/null 2>&1 &
interrupted=$!
for _ in $(seq 100); do
  [[ -e "$fixture_dir/slow-started" ]] && break
  sleep 0.05
done
[[ -e "$fixture_dir/slow-started" ]] || { echo "the slow renderer never started" >&2; exit 1; }
kill -TERM "$interrupted"
wait "$interrupted" 2>/dev/null || true
if compgen -G "$interrupt_tmp/statusline-*" >/dev/null; then
  echo "an interrupted statusline-cached left temporary files behind" >&2
  exit 1
fi

echo "statusline-cached guard ok"
