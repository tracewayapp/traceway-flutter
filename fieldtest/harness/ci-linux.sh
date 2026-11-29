#!/usr/bin/env bash
# Runs on the GitHub runner (the linux-xvfb job of fieldtest.yml) after the
# workflow built the Linux apps, with the field-test gateway listening on
# 127.0.0.1:18190 in capture mode and Xvfb on $FM_DISPLAY. The same harness
# as the runs on a workstation (fmh.py), without the measurement lock: the
# runner runs nothing else. Inputs come from the workflow's environment.
set -uo pipefail
cd "$(dirname "$0")/../.."
H=fieldtest/harness/fmh.py
export FM_PLATFORM=flutter-linux@ci
D="${FM_DISPLAY:-:78}"
common=(--results "$RESULTS" --tools fieldtest/shared --capture --target linux-xvfb-ci)
relaunch=()
[ "${FM_RELAUNCH:-0}" != "0" ] && relaunch=(--expire-and-relaunch "$FM_RELAUNCH")
evidence=()
[ "${FM_EVIDENCE:-false}" = "true" ] && evidence=(--evidence "${relaunch[@]}")
echo "runner: $(nproc) cores, $(free -m | awk '/Mem:/ {print $2}') MB; $(python3 --version); node $(node --version)"
fps=()
[ -n "${FM_FPS:-}" ] && fps=(--fps "$FM_FPS")
status=0
python3 $H proof-off --results "$RESULTS" || status=1
case "$FM_MODE" in
  smoke)
    python3 $H --display "$D" run "${common[@]}" --scenario S6 --variant stream-img --evidence "${relaunch[@]}" "${fps[@]}" || status=1
    python3 $H --display "$D" block "${common[@]}" --scenario S1 --variants off,off2 --block 1 --seed "$FM_SEED" "${fps[@]}" || status=1
    ;;
  plan)
    # One warm-up block (flagged warmup), then the repetitions, per scenario.
    IFS=, read -ra scenarios <<< "$FM_SCENARIOS"
    for scenario in "${scenarios[@]}"; do
      if [ "$scenario" = S0 ]; then
        # The startup procedure (03-MEASUREMENT.md section 4): every variant
        # from a cold process, in a seeded order, FM_STARTUP_REPS times.
        for rep in $(seq 1 "${FM_STARTUP_REPS:-10}"); do
          python3 $H --display "$D" startup "${common[@]}" --variants "$FM_VARIANTS" --block "$rep" \
            --seed "$FM_SEED" || status=1
        done
        continue
      fi
      for block in $(seq 0 "$FM_REPETITIONS"); do
        warmup=()
        [ "$block" = 0 ] && warmup=(--warmup)
        python3 $H --display "$D" block "${common[@]}" --scenario "$scenario" --variants "$FM_VARIANTS" \
          --block "$block" --seed "$FM_SEED" "${warmup[@]}" "${evidence[@]}" "${fps[@]}" || status=1
      done
    done
    ;;
  quick)
    # The quick benchmark: one run of each variant, in the order given, all
    # in one block so they pair (the repetitions input names it, 1 by
    # default), without a warm-up.
    IFS=, read -ra scenarios <<< "$FM_SCENARIOS"
    IFS=, read -ra variants <<< "$FM_VARIANTS"
    order=0
    for variant in "${variants[@]}"; do
      python3 $H --display "$D" run "${common[@]}" --scenario "${scenarios[0]}" --variant "$variant" \
        --block "${FM_REPETITIONS:-1}" --order "$order" "${fps[@]}" || status=1
      order=$((order + 1))
      sleep 3
    done
    ;;
esac
exit $status
