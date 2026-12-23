#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
out="$PWD/.build/blood/native"
core=Packages/OtoniKit/Sources/OtoniCore
sources=("$core"/{Messages,Constants,RemoteControls,SessionPolicy,SwipeLexicon}.swift Blood/Benchmark.swift)
swiftc -O "${sources[@]}" -o "$out/swift"
swiftc -O -D C3_BLOOD -I "$out" "${sources[@]}" "$out/libC3Blood.a" -o "$out/blood"
for engine in swift blood; do
    "$out/$engine" > "$out/$engine.tsv"
    cut -f1,4 "$out/$engine.tsv" > "$out/$engine.results"
    cat "$out/$engine.tsv"
done
diff -u "$out/swift.results" "$out/blood.results"
