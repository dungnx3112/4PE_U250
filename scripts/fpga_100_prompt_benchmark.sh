#!/usr/bin/env bash
# Benchmark 100 prompts with fixed tokenizer input lengths on the U250.
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd -P)"
PROMPT_FILE="${SCRIPT_DIR}/fpga_100_prompts.tsv"

usage() {
  cat <<'EOF'
Usage:
  bash scripts/fpga_100_prompt_benchmark.sh XCLBIN --data-dir DIR --host-bin PATH [options]

Input prompts are trimmed or padded at word boundaries, then verified with
  decode_host --tokenize-only to match the exact requested tokenizer length.

Options:
  --device ID       XRT device BDF (default: 0000:13:00.0)
  --prompts FILE    TSV prompt file (default: scripts/fpga_100_prompts.tsv)
  --out-dir DIR     Output directory (default: logs/benchmark_<timestamp>)
  --start N         First prompt ID, 1-100 (default: 1)
  --end N           Last prompt ID, 1-100 (default: 100)
  --help            Show this help

Input/output plan:
  prompts 1-10:    10 input tokens, generate up to 50 tokens
  prompts 11-30:  20 input tokens, generate up to 200 tokens
  prompts 31-60:  30 input tokens, generate up to 300 tokens
  prompts 61-100: 40 input tokens, generate up to 400 tokens
EOF
}

die() { printf 'Error: %s\n' "$*" >&2; exit 2; }

[[ $# -gt 0 ]] || { usage; exit 2; }
XCLBIN="$1"; shift
DATA_DIR=""; HOST_BIN=""; DEVICE="0000:13:00.0"
OUT_DIR="${ROOT_DIR}/logs/benchmark_$(date '+%Y%m%d_%H%M%S')"
START_ID=1; END_ID=100
while (($#)); do
  case "$1" in
    --data-dir) (($# >= 2)) || die "$1 requires a value"; DATA_DIR="$2"; shift 2 ;;
    --host-bin) (($# >= 2)) || die "$1 requires a value"; HOST_BIN="$2"; shift 2 ;;
    --device) (($# >= 2)) || die "$1 requires a value"; DEVICE="$2"; shift 2 ;;
    --prompts) (($# >= 2)) || die "$1 requires a value"; PROMPT_FILE="$2"; shift 2 ;;
    --out-dir) (($# >= 2)) || die "$1 requires a value"; OUT_DIR="$2"; shift 2 ;;
    --start) (($# >= 2)) || die "$1 requires a value"; START_ID="$2"; shift 2 ;;
    --end) (($# >= 2)) || die "$1 requires a value"; END_ID="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1" ;;
  esac
done

[[ -n "$DATA_DIR" ]] || die "specify --data-dir"
[[ -n "$HOST_BIN" ]] || die "specify --host-bin"
[[ -f "$XCLBIN" ]] || die "xclbin not found: $XCLBIN"
[[ -x "$HOST_BIN" ]] || die "host binary missing or not executable: $HOST_BIN"
[[ -f "${DATA_DIR}/tokenizer.bin" ]] || die "tokenizer.bin not found under $DATA_DIR"
[[ -f "$PROMPT_FILE" ]] || die "prompt file not found: $PROMPT_FILE"
[[ "$START_ID" =~ ^[1-9][0-9]*$ && "$END_ID" =~ ^[1-9][0-9]*$ ]] \
  && (( START_ID <= END_ID && END_ID <= 100 )) || die "require 1 <= --start <= --end <= 100"

count_tokens() {
  local output count
  output="$("$HOST_BIN" --banks "$DATA_DIR" --prompt "$1" --tokenize-only)" \
    || die "decode_host tokenizer failed"
  count="$(sed -n 's/^\[Token count\] \([0-9][0-9]*\)$/\1/p' <<< "$output" | tail -n 1)"
  [[ "$count" =~ ^[0-9]+$ ]] || die "could not read tokenizer count from decode_host"
  printf '%s\n' "$count"
}

fit_prompt() {
  local prompt="$1" target="$2" count trial mid low high best_index best_prompt
  local scan_from scan_to index
  local -a seed_words all_words fillers=(
    "Consider the people affected and explain how their needs may differ."
    "Discuss practical costs, available resources, and likely tradeoffs."
    "Include an example that makes the main idea clear to a general reader."
    "Explain what someone could do first and what steps might follow."
    "Take account of safety, access, fairness, and long term maintenance."
    "Describe likely difficulties and realistic ways to address them."
    "Compare more than one option before making a recommendation."
    "Keep the explanation accurate, organized, and useful in everyday life."
    "Consider how the situation could change over time or in different places."
    "Point out which details are most important for making a sound decision."
    "Explain how people can check whether the proposed approach is working."
    "Mention simple alternatives for people with limited time or money."
    "Separate immediate actions from improvements that require longer planning."
    "Use clear reasoning and avoid assumptions that may not fit everyone."
    "Describe how neighbors, workers, or local groups could contribute."
    "Consider both positive effects and possible unintended consequences."
    "Give practical guidance that can be adapted to different circumstances."
    "Explain what information would help compare the available choices."
    "Include ways to make the result welcoming and easy to access."
    "End with a concise recommendation supported by the details above."
    "Think about who is responsible and what support they may need."
    "Describe how a small change could affect the wider community."
    "Mention useful signs that show whether the plan is succeeding."
    "Explain how to balance convenience with reliability and safety."
    "Consider how people with different experience levels might respond."
    "Offer steps that can be started without specialized equipment."
    "Clarify which parts depend on local rules or available services."
    "Describe a reasonable way to review the outcome after some time."
    "Avoid relying on a single example when several situations are possible."
    "Explain why the proposed choice fits the needs described above."
    "Include a short comparison of benefits, limits, and effort."
    "Consider what could make the approach difficult to maintain."
  )
  read -r -a seed_words <<< "$prompt"
  prompt="${seed_words[*]}"
  count="$(count_tokens "$prompt")"
  while (( count > target && ${#seed_words[@]} > 1 )); do
    last_index=$((${#seed_words[@]} - 1))
    unset "seed_words[$last_index]"
    prompt="${seed_words[*]}"
    count="$(count_tokens "$prompt")"
  done
  (( count <= target )) || die "cannot fit prompt into $target tokens"

  all_words=("${seed_words[@]}")
  for filler in "${fillers[@]}"; do
    read -r -a filler_words <<< "$filler"
    all_words+=("${filler_words[@]}")
  done
  # Repeat varied contextual guidance only if the first pass is too short.
  while ((${#all_words[@]} < target * 3)); do
    all_words+=("${all_words[@]:${#seed_words[@]}}")
  done

  low=${#seed_words[@]}
  high=${#all_words[@]}
  best_index=$low
  best_prompt="${seed_words[*]}"
  while (( low <= high )); do
    mid=$(((low + high) / 2))
    trial="${all_words[*]:0:mid}"
    count="$(count_tokens "$trial")"
    if (( count == target )); then
      printf '%s\n' "$trial"
      return 0
    elif (( count < target )); then
      best_index=$mid
      best_prompt="$trial"
      low=$((mid + 1))
    else
      high=$((mid - 1))
    fi
  done

  # Token boundaries can merge/split adjacent words; inspect nearby prefixes.
  scan_from=$((best_index - 8))
  (( scan_from < ${#seed_words[@]} )) && scan_from=${#seed_words[@]}
  scan_to=$((best_index + 12))
  (( scan_to > ${#all_words[@]} )) && scan_to=${#all_words[@]}
  for ((index=scan_from; index<=scan_to; index++)); do
    trial="${all_words[*]:0:index}"
    count="$(count_tokens "$trial")"
    if (( count == target )); then
      printf '%s\n' "$trial"
      return 0
    fi
  done
  die "could not construct an exact $target-token prompt near: $best_prompt"
}

mkdir -p -- "$OUT_DIR"
RESULTS="${OUT_DIR}/results.tsv"
printf 'id\tinput_tokens\trequested_output\tgenerated\ttotal_ms\ttok_per_sec\tprompt\tgenerated_ids\tfull_text\n' > "$RESULTS"
total_requested=0; total_generated=0; total_ms=0; runs=0

exec 3< "$PROMPT_FILE"
while IFS=$'\t' read -r id input_tokens output_tokens category prompt <&3; do
  [[ "$id" =~ ^[0-9]+$ ]] || continue
  if (( id < START_ID || id > END_ID )); then continue; fi
  [[ "$input_tokens" =~ ^(10|20|30|40)$ && "$output_tokens" =~ ^(50|200|300|400)$ ]] \
    || die "invalid token lengths in prompt row $id"
  fitted_prompt="$(fit_prompt "$prompt" "$input_tokens")"
  actual_input="$(count_tokens "$fitted_prompt")"
  printf '\n[%03d/100] input=%s token, output=%s token\nPrompt: %s\n' \
    "$id" "$actual_input" "$output_tokens" "$fitted_prompt"
  log_file="${OUT_DIR}/prompt_$(printf '%03d' "$id").log"
  "$HOST_BIN" --xclbin "$XCLBIN" --device "$DEVICE" \
    --banks "$DATA_DIR" --rope "${DATA_DIR}/rope_lut.bin" \
    --tokenizer "${DATA_DIR}/tokenizer.bin" --embeddings "${DATA_DIR}/embeddings.bin" \
    --prompt "$fitted_prompt" --max-tokens "$output_tokens" \
    --verbose --logits --temperature 0.7 --top-p 0.9 --repeat-penalty 1.1 2>&1 | tee "$log_file"
  generated="$(sed -n 's/^\[Stats\].* generated=\([0-9][0-9]*\).*$/\1/p' "$log_file" | tail -n 1)"
  inference_ms="$(sed -n 's/^\[Stats\].*total_inference_ms=\([0-9.][0-9.]*\).*$/\1/p' "$log_file" | tail -n 1)"
  token_ids="$(sed -n 's/^\[Generated tokens\] *//p' "$log_file" | tail -n 1)"
  full_text="$(sed -n 's/^\[Full text\] //p' "$log_file" | tail -n 1)"
  [[ "$generated" =~ ^[0-9]+$ ]] || generated=0
  [[ "$inference_ms" =~ ^[0-9]+([.][0-9]+)?$ ]] || inference_ms=0
  rate=0
  if (( generated > 0 )) && [[ "$inference_ms" != 0 ]]; then
    rate="$(awk -v n="$generated" -v ms="$inference_ms" 'BEGIN { printf "%.3f", 1000*n/ms }')"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$id" "$actual_input" "$output_tokens" "$generated" "$inference_ms" "$rate" \
    "${fitted_prompt//$'\t'/ }" "$token_ids" "${full_text//$'\t'/ }" >> "$RESULTS"
  if (( generated != output_tokens )); then
    printf 'WARNING: generated %s/%s requested (EOS or sequence limit).\n' "$generated" "$output_tokens" >&2
  fi
  total_requested=$((total_requested + output_tokens))
  total_generated=$((total_generated + generated))
  total_ms="$(awk -v a="$total_ms" -v b="$inference_ms" 'BEGIN { printf "%.3f", a+b }')"
  runs=$((runs + 1))
  printf 'Done: generated=%s/%s, %s tok/s, log=%s\n' "$generated" "$output_tokens" "$rate" "$log_file"
done
exec 3<&-

if (( runs == 0 )); then die "no prompts selected"; fi
completion="$(awk -v a="$total_generated" -v b="$total_requested" 'BEGIN { printf "%.2f", 100*a/b }')"
avg_rate=0
if [[ "$total_ms" != 0 ]]; then
  avg_rate="$(awk -v a="$total_generated" -v b="$total_ms" 'BEGIN { printf "%.3f", 1000*a/b }')"
fi
cat > "${OUT_DIR}/summary.txt" <<EOF
Prompts run: ${runs}
Generated tokens: ${total_generated}/${total_requested}
Token completion: ${completion}%
Aggregate generation throughput: ${avg_rate} token/s
Detailed results: ${RESULTS}
Individual logs: ${OUT_DIR}/prompt_NNN.log
EOF
cat "${OUT_DIR}/summary.txt"
