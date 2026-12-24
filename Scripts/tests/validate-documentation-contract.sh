#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
VALIDATOR="$ROOT/Scripts/validate-documentation.sh"
EXTRACTOR="$ROOT/Scripts/extract-documentation-examples.sh"
DOC_COMMENT_EXTRACTOR="$ROOT/Scripts/extract-doc-comment-examples.py"
DOC_COMMENT_SUPPORT="$ROOT/Scripts/doc-comment-examples"
README="$ROOT/README.md"
GUIDE="$ROOT/GETTING_STARTED.md"
GETTING_STARTED="$ROOT/Sources/Petrel/Petrel.docc/GettingStarted.md"
AUTHENTICATION="$ROOT/Sources/Petrel/Petrel.docc/OAuthClient.md"
ARCHITECTURE="$ROOT/Sources/Petrel/Petrel.docc/ArchitectureAndMentalModel.md"
ROSETTA="$ROOT/Sources/Petrel/Petrel.docc/LexiconTypesInSwift.md"
STREAMING="$ROOT/Sources/Petrel/Petrel.docc/StreamingAndVerification.md"
RELEASE_NOTES="$ROOT/docs/releases/0.2.0.md"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/petrel-documentation-contract.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

[[ -x $VALIDATOR ]]
[[ -x $EXTRACTOR ]] || {
    echo "documentation example extractor is missing or not executable" >&2
    exit 1
}
[[ -x $DOC_COMMENT_EXTRACTOR ]] || {
    echo "documentation-comment example extractor is missing or not executable" >&2
    exit 1
}
[[ -f "$DOC_COMMENT_SUPPORT/contexts.json" && -f "$DOC_COMMENT_SUPPORT/Support.swift" ]] || {
    echo "documentation-comment example contexts or stand-in types are missing" >&2
    exit 1
}
/bin/bash -n "$VALIDATOR"
/bin/bash -n "$EXTRACTOR"

for required_article in "$ARCHITECTURE" "$ROSETTA" "$STREAMING"; do
    [[ -f $required_article ]] || {
        echo "missing required DocC article: $required_article" >&2
        exit 1
    }
done

/usr/bin/grep -F 'set -euo pipefail' "$VALIDATOR" >/dev/null
# The following patterns intentionally assert literal shell expressions.
# shellcheck disable=SC2016
/usr/bin/grep -F 'source "$ROOT/Scripts/activate-release-toolchain.sh"' "$VALIDATOR" >/dev/null
# shellcheck disable=SC2016
/usr/bin/grep -F '"$RELEASE_SWIFT" package' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'Petrel' "$VALIDATOR" >/dev/null
/usr/bin/grep -F -- '--warnings-as-errors' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'RELEASE_TOOLCHAIN_LANE:-' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'RELEASE_SWIFT_VERSION:-' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'RELEASE_XCODE_VERSION:-' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'RELEASE_XCODE_BUILD:-' "$VALIDATOR" >/dev/null
/usr/bin/grep -F -- '--build-system native' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'swiftlang/swift-package-manager/issues/10285' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'Scripts/extract-documentation-examples.sh' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'Scripts/extract-doc-comment-examples.py' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'Scripts/doc-comment-examples/Support.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F -- '-suppress-warnings' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'doc-comment example inventory mismatch' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'README.md' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'GETTING_STARTED.md' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'CONNECTION_POLICY_ADAPTER.md' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'SERVICE_DID_CONFIGURATION.md' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'LINUX_SUPPORT.md' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'readme-package-manifest.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'readme-oauth.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'readme-public-profile.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'guide-package-manifest.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'guide-public-profile.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'guide-oauth.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'compile-example: getting-started-basic' "$GETTING_STARTED" >/dev/null
/usr/bin/grep -F 'compile-example: package-manifest' "$GETTING_STARTED" >/dev/null
/usr/bin/grep -F 'compile-example: oauth-authentication' "$AUTHENTICATION" >/dev/null
/usr/bin/grep -F 'compile-example: oauth-callback' "$AUTHENTICATION" >/dev/null
/usr/bin/grep -F 'compile-example: readme-package-manifest' "$README" >/dev/null
/usr/bin/grep -F 'compile-example: readme-oauth' "$README" >/dev/null
/usr/bin/grep -F 'compile-example: readme-public-profile' "$README" >/dev/null
/usr/bin/grep -F 'compile-example: guide-package-manifest' "$GUIDE" >/dev/null
/usr/bin/grep -F 'compile-example: guide-public-profile' "$GUIDE" >/dev/null
/usr/bin/grep -F 'compile-example: guide-oauth' "$GUIDE" >/dev/null
# SwiftPM consumers can find the separate Rust and Kotlin installation paths.
for guide in "$README" "$GUIDE"; do
    /usr/bin/grep -F '(rust/README.md)' "$guide" >/dev/null
    /usr/bin/grep -F '(kotlin/README.md)' "$guide" >/dev/null
done
/usr/bin/grep -F 'loginWithPassword' "$AUTHENTICATION" >/dev/null
/usr/bin/grep -F 'Prefer' "$AUTHENTICATION" >/dev/null
/usr/bin/grep -F 'OAuth' "$AUTHENTICATION" >/dev/null
/usr/bin/grep -F 'Kotlin publication and parity are outside this release gate.' "$RELEASE_NOTES" >/dev/null
/usr/bin/grep -F 'Pages deployment remains deferred' "$RELEASE_NOTES" >/dev/null
if /usr/bin/grep -F 'not exposed by the public API' "$AUTHENTICATION" >/dev/null; then
    echo "authentication documentation denies the public password API" >&2
    exit 1
fi
if /usr/bin/grep -F 'API_REFERENCE.md' "$README" "$GUIDE" >/dev/null; then
    echo "launch guides must not link the unvalidated API reference as authoritative" >&2
    exit 1
fi
/usr/bin/grep -F -- '-typecheck' "$VALIDATOR" >/dev/null
/usr/bin/grep -F -- '-parse-as-library' "$VALIDATOR" >/dev/null
/usr/bin/grep -F -- '-warnings-as-errors' "$VALIDATOR" >/dev/null
# shellcheck disable=SC2016
/usr/bin/grep -F '$(dirname "$RELEASE_SWIFT")/swiftc' "$VALIDATOR" >/dev/null
# shellcheck disable=SC2016
/usr/bin/grep -F -- '-sdk "$macos_sdk"' "$VALIDATOR" >/dev/null
# shellcheck disable=SC2016
/usr/bin/grep -F -- '-target "$target"' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'getting-started-basic.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'package-manifest.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'oauth-authentication.swift' "$VALIDATOR" >/dev/null
/usr/bin/grep -F 'oauth-callback.swift' "$VALIDATOR" >/dev/null

catalog_files=()
while IFS= read -r md_file; do
    catalog_files+=("$md_file")
done < <(find "$ROOT/Sources/Petrel/Petrel.docc" -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort)

documentation_sources=(
    "$README" "$GUIDE" "$ROOT/docs/Spaces.md"
    "$ROOT/CONNECTION_POLICY_ADAPTER.md" "$ROOT/SERVICE_DID_CONFIGURATION.md" "$ROOT/LINUX_SUPPORT.md"
)
while IFS= read -r catalog_article; do
    documentation_sources+=("$catalog_article")
done < <(find "$ROOT/Sources" -path '*/*.docc/*' -type f -name '*.md' | LC_ALL=C sort)

mkdir "$TMP/examples"
"$EXTRACTOR" "$TMP/examples" "${documentation_sources[@]}"

fence_count=$(cat "${documentation_sources[@]}" | /usr/bin/grep -c '^```swift$' || true)
example_count=$(find "$TMP/examples" -type f -name '*.swift' | /usr/bin/wc -l | /usr/bin/tr -d ' ')
[[ $example_count == "$fence_count" ]] || {
    printf 'extracted %s examples from %s Swift fences\n' "$example_count" "$fence_count" >&2
    exit 1
}
for required_example in \
    getting-started-basic.swift \
    guide-oauth.swift \
    guide-package-manifest.swift \
    guide-public-profile.swift \
    oauth-authentication.swift \
    oauth-callback.swift \
    package-manifest.swift \
    readme-oauth.swift \
    readme-package-manifest.swift \
    readme-public-profile.swift; do
    [[ -f "$TMP/examples/$required_example" ]] || {
        echo "required documentation example is missing: $required_example" >&2
        exit 1
    }
done
# The DocC manifest must ask for the same Petrel version as the README, so the
# expected version is read from there instead of being repeated here.
readme_version=$(
    /usr/bin/sed -nE \
        's|.*url: "https://github\.com/joshlacal/Petrel\.git", from: "([0-9]+\.[0-9]+\.[0-9]+)".*|\1|p' \
        "$TMP/examples/readme-package-manifest.swift"
)
[[ $readme_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    printf 'README package manifest must name exactly one Petrel version; got: %s\n' "$readme_version" >&2
    exit 1
}
while IFS= read -r required_manifest_fragment; do
    /usr/bin/grep -F \
        "$required_manifest_fragment" \
        "$TMP/examples/package-manifest.swift" >/dev/null || {
        echo "DocC package manifest is missing: $required_manifest_fragment" >&2
        exit 1
    }
done <<MANIFEST
.macOS(.v15)
.iOS(.v18)
from: "$readme_version"
.product(name: "Petrel", package: "Petrel")
MANIFEST

cp "$README" "$TMP/unmarked.md"
# The fenced Markdown is intentionally literal test data.
# shellcheck disable=SC2016
printf '\n```swift\nlet unmarked = true\n```\n' >> "$TMP/unmarked.md"
set +e
unmarked_output=$("$EXTRACTOR" "$TMP/unmarked-output" "$TMP/unmarked.md" 2>&1)
unmarked_status=$?
set -e
if [[ $unmarked_status -eq 0 || $unmarked_output != *"unmarked Swift fence"* ]]; then
    printf 'extractor must reject an unmarked Swift fence; status=%s output=%s\n' \
        "$unmarked_status" "$unmarked_output" >&2
    exit 1
fi

# Every Swift fence in a `///` comment is extracted or explicitly skipped.
"$DOC_COMMENT_EXTRACTOR" "$TMP/doc-comments" >/dev/null
doc_comment_fences=$(
    find "$ROOT/Sources" -type f -name '*.swift' -not -path '*/Generated/*' -not -path '*.docc/*' \
        -exec /usr/bin/grep -hE '^[[:space:]]*///[[:space:]]?```swift[[:space:]]*$' {} + |
        /usr/bin/wc -l | /usr/bin/tr -d ' '
)
doc_comment_files=$(
    find "$TMP/doc-comments" -type f \( -name '*.swift' -o -name '*.skipped' \) |
        /usr/bin/wc -l | /usr/bin/tr -d ' '
)
[[ $doc_comment_fences -gt 0 && $doc_comment_files == "$doc_comment_fences" ]] || {
    printf 'extracted %s documentation-comment examples from %s Swift fences\n' \
        "$doc_comment_files" "$doc_comment_fences" >&2
    exit 1
}

# A context must not drift onto a different example, and must not outlive its example.
mkdir -p "$TMP/drift/Sources/Example"
# The fenced comment is intentionally literal test data.
# shellcheck disable=SC2016
printf '/// ```swift\n/// let value = input\n/// ```\nfunc documented() {}\n' \
    > "$TMP/drift/Sources/Example/Documented.swift"
expect_doc_comment_failure() {
    local label=$1 contexts=$2 expected=$3 output status
    printf '%s\n' "$contexts" > "$TMP/drift/contexts.json"
    rm -rf "$TMP/drift/output"
    set +e
    output=$("$DOC_COMMENT_EXTRACTOR" "$TMP/drift/output" \
        --root "$TMP/drift" --contexts "$TMP/drift/contexts.json" 2>&1)
    status=$?
    set -e
    if [[ $status -eq 0 || $output != *"$expected"* ]]; then
        printf 'doc-comment extractor must reject %s; status=%s output=%s\n' \
            "$label" "$status" "$output" >&2
        exit 1
    fi
}
expect_doc_comment_failure 'a context written for a different example' \
    '{"imports": ["Foundation"], "examples": {"Sources/Example/Documented.swift#1": {"starts": "let other = input", "parameters": "input: Int"}}}' \
    'was written for an example beginning'
expect_doc_comment_failure 'a context for an example that does not exist' \
    '{"imports": ["Foundation"], "examples": {"Sources/Example/Documented.swift#2": {"starts": "let value = input", "parameters": "input: Int"}}}' \
    'names examples that do not exist'
printf '%s\n' '{"imports": ["Foundation"], "examples": {"Sources/Example/Documented.swift#1": {"starts": "let value = input", "parameters": "input: Int"}}}' \
    > "$TMP/drift/contexts.json"
rm -rf "$TMP/drift/output"
"$DOC_COMMENT_EXTRACTOR" "$TMP/drift/output" --root "$TMP/drift" --contexts "$TMP/drift/contexts.json" >/dev/null
/usr/bin/grep -F 'func docCommentExample_example_documented_1(input: Int) async throws {' \
    "$TMP/drift/output/example-documented-1.swift" >/dev/null

if /usr/bin/grep -Eq '(^|[[:space:]])swift[[:space:]]+package' "$VALIDATOR"; then
    echo "documentation validator must not resolve ambient Swift" >&2
    exit 1
fi

if /usr/bin/grep -Eq '(exclude|resources|rm|mv).*[.]docc|Package[.]swift' "$VALIDATOR"; then
    echo "documentation validator must preserve the DocC catalog" >&2
    exit 1
fi

if /usr/bin/env -i PATH=/usr/bin:/bin /bin/bash "$VALIDATOR" >/dev/null 2>&1; then
    echo "documentation validator must fail closed without a release tuple" >&2
    exit 1
fi
