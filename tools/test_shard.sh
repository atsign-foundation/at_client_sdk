#!/usr/bin/env bash
#
# Print this runner's share of a package's test files, one path per line.
#
# Usage, from a package directory two levels below the repo root:
#   ../../tools/test_shard.sh SHARD_INDEX SHARD_COUNT
#
# Every `*_test.dart` under `test/` is sorted by path and dealt round robin:
# the file at position p (from 0) goes to shard p mod SHARD_COUNT. Each file
# lands in exactly one shard, and a new file needs no list kept up to date.
#
# Exits non-zero when the arguments are wrong, when `test/` holds no test
# file, or when this shard's share is empty, so a runner can never pass by
# running nothing.

set -euo pipefail

if [[ $# -ne 2 || ! "$1" =~ ^[0-9]+$ || ! "$2" =~ ^[1-9][0-9]*$ ]]; then
  echo "usage: $0 SHARD_INDEX SHARD_COUNT" >&2
  exit 2
fi
index=$1
count=$2
if ((index >= count)); then
  echo "shard index $index is not below the shard count $count" >&2
  exit 2
fi
if [[ ! -d test ]]; then
  echo "no test/ directory in $(pwd)" >&2
  exit 1
fi

mapfile -t files < <(find test -name '*_test.dart' -type f | LC_ALL=C sort)
if ((${#files[@]} == 0)); then
  echo "no *_test.dart file under $(pwd)/test" >&2
  exit 1
fi

share=()
for p in "${!files[@]}"; do
  if ((p % count == index)); then
    share+=("${files[$p]}")
  fi
done
if ((${#share[@]} == 0)); then
  echo "shard $index of $count gets none of the ${#files[@]} test files" >&2
  exit 1
fi

printf '%s\n' "${share[@]}"
