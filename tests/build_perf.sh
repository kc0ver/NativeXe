#!/bin/bash
# SPDX-License-Identifier: BSD-2-Clause
# Build NativeXe M4 unified GPU microbenchmark (m4_perf).
set -euo pipefail
R=$(cd "$(dirname "$0")/.." && pwd)
B=${NX_OUT:-$R/out}
mkdir -p "$B"

xcrun clang++ -arch x86_64 -x objective-c++ -std=c++17 -fobjc-arc -O2 \
  -mmacosx-version-min=26.0 -Wall -Wextra \
  -o "$B/m4_perf" "$R/tests/m4_perf.m" \
  -framework Foundation -framework Metal -framework IOKit -framework IOSurface

echo "built: $B/m4_perf"
