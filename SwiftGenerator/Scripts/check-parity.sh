#!/usr/bin/env bash
# Checks that the Swift generator reproduces what the Python generator committed.
#
#   SwiftGenerator/Scripts/check-parity.sh [SWIFTFORMAT]
#
# Run from the Petrel repository root. It
#   1. builds petrel-gen-swift and loads generator/manifests/petrel-core.json,
#   2. formats the Swift files it writes with the pinned SwiftFormat (0.61.1; pass its
#      path, default `swiftformat`) and the repository .swiftformat, and compares each
#      with Sources/Petrel/Generated and Sources/PetrelLexicon/Generated,
#   3. runs the Python Rust and Kotlin generators on the exported lexicon model
#      (PETREL_LEXICON_MODEL) and requires an empty diff under rust/ and kotlin/.
# Every file under Sources/Petrel/Generated must be written, and nothing else.
set -euo pipefail

swiftformat="${1:-swiftformat}"
manifest=generator/manifests/petrel-core.json
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

swift build --package-path SwiftGenerator -c release
SwiftGenerator/.build/release/petrel-gen-swift \
    --manifest "$manifest" \
    --generator-dir generator \
    --swift-output "$work/swift" \
    --lexicon-documents-output "$work/docs" \
    --model-out "$work/model.json"

cp .swiftformat "$work/swift/.swiftformat"
"$swiftformat" "$work/swift" --quiet
rm "$work/swift/.swiftformat"

status=0
written=$(find "$work/swift" -type f -name '*.swift' | wc -l | tr -d ' ')
echo "petrel-gen-swift wrote $written Swift files"
while IFS= read -r -d '' file; do
    relative="${file#"$work/swift/"}"
    if cmp -s "$file" "Sources/Petrel/Generated/$relative"; then
        echo "same: Sources/Petrel/Generated/$relative"
    else
        echo "DIFFERENT: Sources/Petrel/Generated/$relative"
        status=1
    fi
done < <(find "$work/swift" -type f -name '*.swift' -print0 | sort -z)

while IFS= read -r -d '' file; do
    relative="${file#Sources/Petrel/Generated/}"
    if [ ! -e "$work/swift/$relative" ]; then
        echo "NOT WRITTEN: $file"
        status=1
    fi
done < <(find Sources/Petrel/Generated -type f -name '*.swift' -print0 | sort -z)

for file in "$work"/docs/*.swift; do
    target="Sources/PetrelLexicon/Generated/$(basename "$file")"
    if cmp -s "$file" "$target"; then echo "same: $target"; else echo "DIFFERENT: $target"; status=1; fi
done

PETREL_LEXICON_MODEL="$work/model.json" python3 run.py --manifest "$manifest" --language kotlin > /dev/null
PETREL_LEXICON_MODEL="$work/model.json" python3 run.py --manifest "$manifest" --language rust > /dev/null
if git diff --quiet -- rust kotlin && [ -z "$(git status --porcelain -- rust kotlin)" ]; then
    echo "same: rust/ and kotlin/ regenerated from the Swift lexicon model"
else
    echo "DIFFERENT: rust/ or kotlin/ changed when generated from the Swift lexicon model"
    git status --short -- rust kotlin
    status=1
fi
exit "$status"
