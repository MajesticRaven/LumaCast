#!/bin/bash
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
destination="${1:?Expected destination .app}/Contents/Helpers"
mkdir -p "$destination"
compiler=(xcrun --sdk macosx clang -std=c11 -D_DARWIN_C_SOURCE -O2 -Wall -Wextra -Werror)
for architecture in ${ARCHS:-}; do compiler+=(-arch "$architecture"); done
"${compiler[@]}" "$root/Sources/MediaRunner/main.c" -o "$destination/LumaMediaRunner"
