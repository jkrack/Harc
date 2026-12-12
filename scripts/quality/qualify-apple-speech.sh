#!/bin/bash
set -euo pipefail

usage() {
  echo "usage: $0 CORPUS_JSON [OUTPUT_DIRECTORY] [REPETITIONS]" >&2
  exit 2
}

[[ $# -ge 1 && $# -le 3 ]] || usage
repo_root="$(cd "$(dirname "$0")/../.." && pwd)"
corpus_dir="$(cd "$(dirname "$1")" && pwd)"
corpus_path="$corpus_dir/$(basename "$1")"
[[ -f "$corpus_path" ]] || { echo "missing corpus manifest: $corpus_path" >&2; exit 2; }
output_dir="${2:-$repo_root/.context/apple-speech-qualification/$(date +%Y%m%d-%H%M%S)}"
repetitions="${3:-3}"
[[ "$repetitions" =~ ^[0-9]+$ ]] && (( repetitions >= 1 && repetitions <= 20 )) || usage
mkdir -p "$output_dir"

available_kib="$(df -k "$repo_root" | awk 'NR == 2 { print $4 }')"
if (( available_kib < 6 * 1024 * 1024 )); then
  echo "Apple qualification requires at least 6 GiB free; found $((available_kib / 1024 / 1024)) GiB." >&2
  exit 1
fi
if ! xcrun metal -v >/dev/null 2>&1; then
  echo "Apple qualification requires Xcode's Metal Toolchain component; install it before running this gate." >&2
  exit 1
fi

speech_service_rss() {
  ps -axo rss=,command= | awk '
    /localspeechrecognition|corespeechd|speechrecognitiond/ { sum += $1 }
    END { print sum + 0 }
  '
}

sample_rss() {
  ps -axo rss=,command= | awk -v repo="$repo_root" '
    index($0, repo) && /swift-test|HarcPackageTests|xctest/ { test += $1 }
    /localspeechrecognition|corespeechd|speechrecognitiond/ { apple += $1 }
    END { print test + 0, apple + 0 }
  '
}

echo "Building the bounded test candidate with two workers..."
(cd "$repo_root" && swift test --jobs 2 --filter GoldenSampleEvaluatorTests) \
  >"$output_dir/build.log" 2>&1

baseline_apple_kib="$(speech_service_rss)"
overall_status=0
for mode in unretained retained; do
  keep_warm=0
  [[ "$mode" == retained ]] && keep_warm=1
  csv="$output_dir/$mode-memory.csv"
  log="$output_dir/$mode.log"
  time_log="$output_dir/$mode-time.txt"
  results="$output_dir/$mode-results.json"
  echo "epoch,test_process_rss_kib,apple_service_rss_kib,baseline_adjusted_total_kib" >"$csv"
  peak_adjusted_kib=0

  (
    cd "$repo_root"
    /usr/bin/time -lp -o "$time_log" env \
      HARC_INTEGRATION_TESTS=1 \
      HARC_STT_CORPUS="$corpus_path" \
      HARC_STT_CORPUS_ENGINE=apple \
      HARC_STT_CORPUS_REPETITIONS="$repetitions" \
      HARC_STT_CORPUS_KEEP_WARM="$keep_warm" \
      HARC_STT_RESULTS_PATH="$results" \
      swift test --skip-build --filter \
        RealModelGoldenSampleTests/test_localCorpus_reportsPerCaseAccuracyTimingAndCompleteness
  ) >"$log" 2>&1 &
  command_pid=$!

  while kill -0 "$command_pid" 2>/dev/null; do
    read -r test_kib apple_kib <<<"$(sample_rss)"
    apple_delta_kib=$(( apple_kib > baseline_apple_kib ? apple_kib - baseline_apple_kib : 0 ))
    adjusted_kib=$(( test_kib + apple_delta_kib ))
    (( adjusted_kib > peak_adjusted_kib )) && peak_adjusted_kib=$adjusted_kib
    echo "$(date +%s),$test_kib,$apple_kib,$adjusted_kib" >>"$csv"
    sleep 1
  done
  if ! wait "$command_pid"; then
    overall_status=1
  fi
  echo "$peak_adjusted_kib" >"$output_dir/$mode-peak-adjusted-kib.txt"
done

{
  echo "Apple Speech qualification"
  echo "corpus=$corpus_path"
  echo "repetitions=$repetitions"
  echo "baseline_apple_service_rss_kib=$baseline_apple_kib"
  echo "unretained_peak_adjusted_kib=$(cat "$output_dir/unretained-peak-adjusted-kib.txt")"
  echo "retained_peak_adjusted_kib=$(cat "$output_dir/retained-peak-adjusted-kib.txt")"
  echo "classification=local diagnostic; inspect logs and JSON before making a release claim"
} >"$output_dir/summary.txt"

echo "Apple Speech qualification evidence: $output_dir"
exit "$overall_status"
