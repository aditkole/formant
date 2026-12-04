#!/bin/zsh
cd "$(dirname "$0")"
B=../bench/audio
FILES=($B/libri_10s_0.wav $B/libri_10s_1.wav $B/libri_30s_0.wav $B/libri_30s_1.wav $B/libri_60s_0.wav $B/libri_60s_1.wav
       $B/real_1aa76f34.wav $B/real_d5339fc9.wav $B/real_0af93e20.wav $B/real_c21b30a0.wav $B/real_390f36a4.wav $B/real_efef3754.wav)
run() { local name=$1; shift; echo "===== $name"; rm -f results/$name.jsonl; timeout 900 ./.build/release/spike replay "$@" --manifest ../bench/manifest.json --json results/$name.jsonl $FILES; }
run per_take --per-take
run longlived_fast --fast
