#!/bin/sh
# Run every test with the given shell: sh router/tests/run.sh [dash|sh|busybox sh]
here=$(cd "$(dirname "$0")" && pwd)
sh=${1:-sh}
export GL_SH=$sh
rc=0
for t in "$here"/*_test.sh; do
    $sh "$t" || rc=1
done
exit "$rc"
