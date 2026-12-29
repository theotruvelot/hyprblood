#!/bin/sh
# Runs the real program against a pretend macOS (sim/shim.m) that opens, closes and focuses windows
# by script. Your own windows aren't touched, and no permission is needed.
set -eu
cd "$(dirname "$0")/.."
export PATH="$HOME/.blood/bin:$PATH"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/mac"
cp ./*.blood "$tmp/"
cp mac/shim.h sim/shim.m "$tmp/mac/"
conf="$PWD/hyprblood.conf"
cd "$tmp"
blood build hyprblood.main -o sim
export HYPRBLOOD_CONFIG="$conf" HYPRBLOOD_STATE="$tmp/state/layout"
run() { perl -e 'alarm 20; exec "./sim"' | tee "$1"; grep -q ' fails 0$' "$1"; }
run first
# After a restart, every window is back where it was.
(export SIM_AGAIN=1; run second)
for f in first second; do awk '/^WIN/ { if ($7 == 1) $5 = $6 = "-"; print }' "$f" > "$f.wins"; done
diff first.wins second.wins && echo "restart: same layout"
# A damaged file is ignored.
echo garbage > "$HYPRBLOOD_STATE"
rm "$tmp/state/toured"
run third > /dev/null
echo "damaged file: fine"
