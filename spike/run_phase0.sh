#!/bin/zsh
# Phase 0 replay suite: real-time paced, four configurations, sequential.
cd "$(dirname "$0")"
B=../bench/audio
FILES=($B/libri_10s_0.wav $B/libri_10s_1.wav $B/libri_30s_0.wav $B/libri_30s_1.wav $B/libri_60s_0.wav $B/libri_60s_1.wav
       $B/real_1aa76f34.wav $B/real_d5339fc9.wav $B/real_0af93e20.wav $B/real_c21b30a0.wav $B/real_390f36a4.wav $B/real_efef3754.wav)
S=./.build/release/spike
M=(--manifest ../bench/manifest.json)
run() { local name=$1; shift; echo "===== $name"; rm -f results/$name.jsonl; $S replay "$@" $M --json results/$name.jsonl $FILES; }
run longlived_cleanup --cleanup
run longlived_fm_concurrent --fm-concurrent
run per_take --per-take
run longlived_fast --fast
