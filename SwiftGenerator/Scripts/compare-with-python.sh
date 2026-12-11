#!/usr/bin/env bash
# Runs the Python generator and the Swift generator on the same manifest and requires
# identical output, before formatting, for every language the manifest declares.
#
#   SwiftGenerator/Scripts/compare-with-python.sh MANIFEST
#
# Run from the Petrel repository root, the directory the manifest's paths are relative to.
# It works for core and overlay manifests alike, including one in a sibling repository
# (`../PetrelCatbird/manifests/petrel-catbird.json`, with that repository checked out next to
# Petrel). Nothing is written to the manifest's own output directories: both runs write
# under a temporary directory.
#   Swift:          petrel-gen-swift --swift-output  vs  python3 run.py --language swift
#   Kotlin, Rust:   python3 run.py on the Swift lexicon model (PETREL_LEXICON_MODEL)
#                   vs  python3 run.py reading the lexicon files itself
set -euo pipefail

manifest="${1:?usage: compare-with-python.sh MANIFEST}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The same manifest with every output directory moved under $work/<side>.
redirect() {
    python3 - "$manifest" "$work/$1" "$work/manifest-$1.json" <<'EOF'
import json, sys
source, root, target = sys.argv[1:]
with open(source, 'rb') as f:
    manifest = json.loads(f.read())
for language in ('swift', 'kotlin', 'rust'):
    section = manifest.get(language)
    if not section:
        continue
    section['output'] = f'{root}/{language}'
    for extra in ('lexicon_documents',):
        if isinstance(section.get(extra), dict):
            section[extra]['output'] = f'{root}/{language}-{extra}'
with open(target, 'w') as f:
    json.dump(manifest, f, indent=2)
EOF
}
redirect python
redirect swift

languages=$(python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); print(" ".join(l for l in ("swift","kotlin","rust") if m.get(l)))' "$manifest")

swift build --package-path SwiftGenerator -c release
SwiftGenerator/.build/release/petrel-gen-swift \
    --manifest "$work/manifest-swift.json" \
    --generator-dir generator \
    --swift-output "$work/swift/swift" \
    --model-out "$work/model.json"

status=0
for language in $languages; do
    python3 run.py --manifest "$work/manifest-python.json" --language "$language" > /dev/null
    if [ "$language" != swift ]; then
        PETREL_LEXICON_MODEL="$work/model.json" \
            python3 run.py --manifest "$work/manifest-swift.json" --language "$language" > /dev/null
    fi
    for side in "$language" "$language-lexicon_documents"; do
        [ -d "$work/python/$side" ] || continue
        count=$(find "$work/python/$side" -type f | wc -l | tr -d ' ')
        if diff -r "$work/python/$side" "$work/swift/$side" > "$work/diff-$side.txt"; then
            echo "same: $side ($count files)"
        else
            echo "DIFFERENT: $side"
            head -40 "$work/diff-$side.txt"
            status=1
        fi
    done
done
exit "$status"
