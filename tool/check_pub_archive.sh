#!/usr/bin/env bash
# check_pub_archive.sh [MAX_KB]: fails when the archive `dart pub publish`
# would upload for the traceway package is larger than MAX_KB (700 by
# default) or holds what .pubignore keeps out of it: the SDK's tests, its
# tooling, the example's benchmarks and their video. The size is the one the
# dry run prints; its other findings (a hint about the version, files
# modified in a working tree) are not this check's.
set -euo pipefail
max_kb=${1:-700}
cd "$(dirname "$0")/.."
out=$(flutter pub publish --dry-run 2>&1 || true)
line=$(printf '%s\n' "$out" | grep -E '^Total compressed archive size: ' || true)
if [ -z "$line" ]; then
  printf '%s\n' "$out"
  echo "check_pub_archive: the dry run printed no archive size" >&2
  exit 1
fi
echo "$line"
size=$(printf '%s\n' "$line" | sed -E 's/^Total compressed archive size: <?([0-9]+) ?([A-Za-z]+)\.?$/\1 \2/')
number=${size% *}
unit=${size#* }
case "$unit" in
  KB) kb=$number ;;
  MB) kb=$((number * 1024)) ;;
  GB) kb=$((number * 1024 * 1024)) ;;
  *) kb=1 ;;
esac
status=0
if [ "$kb" -gt "$max_kb" ]; then
  echo "check_pub_archive: the archive is $number $unit, over the $max_kb KB allowed" >&2
  status=1
fi
# Top-level entries in the dry run are not indented. Use a here-string
# so an early match by grep -q cannot break a writer under pipefail.
for unwanted in '^[├└]── test$' '^[├└]── tool$' '^[├└]── publish\.sh' 'integration_test' 'benchmark_.*_test\.dart' '\.mp4 \(' '^[├└]── packages$' '^[├└]── fieldtest$'; do
  if grep -Eq "$unwanted" <<< "$out"; then
    echo "check_pub_archive: the archive holds what .pubignore should keep out ($unwanted)" >&2
    status=1
  fi
done
exit $status
