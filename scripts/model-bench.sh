#!/bin/bash
# Model bench: run a real recording through the app's own speech-recognition and cleanup
# path with the current or a candidate model, and compare runs side by side.
#
# Usage:
#   ./scripts/model-bench.sh --file REC.m4a [--minutes 15]                 # current models, both stages
#   ./scripts/model-bench.sh --file REC.m4a --minutes 15 --whisper-model /path/ggml-candidate.bin --only asr
#   ./scripts/model-bench.sh --only llm --llm-input latest --llm-model /path/candidate.gguf
#
# Options:
#   --file PATH            recording (any format the app accepts)
#   --minutes N            only the first N minutes (must match the reference transcript)
#   --only asr|llm         run one stage (default: both)
#   --whisper-model PATH   candidate speech model (default: the app's, from config.json)
#   --whisper-server PATH  candidate whisper-server binary (engine upgrade)
#   --llm-model PATH       candidate cleanup model (.gguf)
#   --llama-server PATH    candidate llama-server binary
#   --llm-input RUN|latest feed the cleanup model the speech-recognition output of an earlier
#                          run, so every cleanup candidate gets identical input
#   --mode punctuation|translate   cleanup mode (default punctuation); --target LANG for translate
#   --reference FILE       corrected transcript (default: <bench>/<recording name>.reference.txt)
#   --baseline RUN         compare speech output with an earlier run (no reference needed)
#   --label NAME           run name (default: model file names)
#   --out DIR              bench folder (default: ~/Library/Application Support/VoiceInk/bench)
#
# Output stays on this Mac (it contains the transcript): <bench>/runs/<run>/report.md,
# run.json, reference-draft.txt, and <bench>/SUMMARY.md comparing all runs.
# Needs VoiceInk to be quit: the bench uses the same ports (8178 / 8179).
set -euo pipefail
cd "$(dirname "$0")/.."

OUT="$HOME/Library/Application Support/VoiceInk/bench"
unset VOICEINK_BENCH_FILE VOICEINK_BENCH_MAX_SECONDS VOICEINK_BENCH_STAGES VOICEINK_BENCH_WHISPER_MODEL \
      VOICEINK_BENCH_WHISPER_SERVER VOICEINK_BENCH_LLM_MODEL VOICEINK_BENCH_LLAMA_SERVER VOICEINK_BENCH_LLM_INPUT \
      VOICEINK_BENCH_LLM_MODE VOICEINK_BENCH_TRANSLATE_TARGET VOICEINK_BENCH_REFERENCE VOICEINK_BENCH_BASELINE \
      VOICEINK_BENCH_LABEL VOICEINK_BENCH_OUT
LLM_INPUT=""

while [ $# -gt 0 ]; do
    case "$1" in
        --file)           export VOICEINK_BENCH_FILE="$2"; shift 2 ;;
        --minutes)        export VOICEINK_BENCH_MAX_SECONDS=$(( $2 * 60 )); shift 2 ;;
        --only)           export VOICEINK_BENCH_STAGES="$2"; shift 2 ;;
        --whisper-model)  export VOICEINK_BENCH_WHISPER_MODEL="$2"; shift 2 ;;
        --whisper-server) export VOICEINK_BENCH_WHISPER_SERVER="$2"; shift 2 ;;
        --llm-model)      export VOICEINK_BENCH_LLM_MODEL="$2"; shift 2 ;;
        --llama-server)   export VOICEINK_BENCH_LLAMA_SERVER="$2"; shift 2 ;;
        --llm-input)      LLM_INPUT="$2"; shift 2 ;;
        --mode)           export VOICEINK_BENCH_LLM_MODE="$2"; shift 2 ;;
        --target)         export VOICEINK_BENCH_TRANSLATE_TARGET="$2"; shift 2 ;;
        --reference)      export VOICEINK_BENCH_REFERENCE="$2"; shift 2 ;;
        --baseline)       export VOICEINK_BENCH_BASELINE="$2"; shift 2 ;;
        --label)          export VOICEINK_BENCH_LABEL="$2"; shift 2 ;;
        --out)            OUT="$2"; shift 2 ;;
        -h|--help)        sed -n '2,29p' "$0"; exit 0 ;;
        *) echo "Unknown option: $1 (see --help)" >&2; exit 2 ;;
    esac
done
export VOICEINK_BENCH_OUT="$OUT"

if [ "$LLM_INPUT" = "latest" ]; then
    LLM_INPUT=$(ls -1dt "$OUT"/runs/*/ 2>/dev/null | while read -r d; do
        grep -q '"asr"' "$d/run.json" 2>/dev/null && { echo "${d%/}"; break; }
    done || true)
    [ -n "$LLM_INPUT" ] || { echo "No earlier run with speech-recognition results in $OUT/runs" >&2; exit 2; }
    echo "Cleanup input: $LLM_INPUT"
fi
[ -n "$LLM_INPUT" ] && export VOICEINK_BENCH_LLM_INPUT="$LLM_INPUT"

if [ -z "${VOICEINK_BENCH_FILE:-}" ] && [ -z "${VOICEINK_BENCH_LLM_INPUT:-}" ]; then
    echo "Give --file (or --only llm --llm-input RUN). See --help." >&2; exit 2
fi
if pgrep -f "VoiceInk.app/Contents/MacOS/voiceink" >/dev/null; then
    echo "VoiceInk is running — quit it first (the bench uses the same ports)." >&2; exit 1
fi

LOG=$(mktemp -t voiceink-bench)
rm -f "$OUT/LAST_RUN"
echo "Running the bench (build + run; 15 min of audio ≈ 2 min, 45 min ≈ 6 min on an M3 Max)... log: $LOG"
if swift test --filter 'ModelBenchTests/testModelBench' >"$LOG" 2>&1 && [ -s "$OUT/LAST_RUN" ]; then
    REPORT="$(cat "$OUT/LAST_RUN")/report.md"
    echo
    cat "$REPORT"
    echo
    echo "Report:   $REPORT"
    echo "All runs: $OUT/SUMMARY.md"
else
    grep -E "Bench (configuration|environment)|error:|failed" "$LOG" | tail -20 >&2 || true
    echo "Bench failed — full log: $LOG" >&2
    exit 1
fi
