#!/bin/zsh
# SPDX-FileCopyrightText: 2026 Joe Kramer
# SPDX-License-Identifier: Apache-2.0
#
# Runs a keynav probe subcommand through LaunchServices so the probe gets
# KeyNavProbe.app's own Accessibility grant, and prints its output.
#
#   examples/keynav_probe/run.sh hints com.apple.finder --runs 3
#   KEYNAV_BG=1 examples/keynav_probe/run.sh hang 30 /tmp/pid   # do not wait

set -euo pipefail
here=${0:A:h}
build=${KEYNAV_BUILD_DIR:-$here/../../build/ninja-debug}
app=$build/KeyNavProbe.app
[[ -d $app ]] || { echo "build first: cmake --build --preset ninja-debug --target KeyNavProbe" >&2; exit 1; }

out=$(mktemp -t keynav-probe-out)
err=$(mktemp -t keynav-probe-err)
if [[ -n ${KEYNAV_BG:-} ]]; then
  open -g -n --stdout "$out" --stderr "$err" "$app" --args "$@"
  echo "started in background; output: $out"
  exit 0
fi
open -g -n -W --stdout "$out" --stderr "$err" "$app" --args "$@"
cat "$out"
cat "$err" >&2
rm -f "$out" "$err"
