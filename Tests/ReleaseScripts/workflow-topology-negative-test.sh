#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/petrel-workflow-topology-negative.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

make_fixture() {
  local fixture=$1
  local relative

  mkdir -p \
    "$fixture/Scripts/tests" \
    "$fixture/Tests/ReleaseScripts" \
    "$fixture/Tests/LexiconFixture" \
    "$fixture/generator/manifests" \
    "$fixture/.github/workflows" \
    "$fixture/.github/actions"
  for relative in \
    Scripts/activate-release-toolchain.sh \
    Scripts/release-tool-identity.sh \
    Scripts/bootstrap-generator-environment.sh \
    Scripts/bootstrap-release-tools.sh \
    Scripts/extract-documentation-examples.sh \
    Scripts/install-generated-documentation.sh \
    Scripts/regenerate-generated.sh \
    Scripts/run-api-compatibility.sh \
    Scripts/tests/validate-dependency-requirements-contract.sh \
    Scripts/tests/validate-dependency-requirements-gate-test.sh \
    Scripts/validate-documentation.sh \
    Scripts/verify-generator-determinism.sh \
    Scripts/verify-generator-environment.sh \
    Scripts/verify-owned-warnings.sh \
    Scripts/verify-release-workflow-topology.sh \
    Scripts/tests/validate-documentation-contract.sh \
    Scripts/tests/release-tool-identity-contract.sh \
    Tests/ReleaseScripts/dependency-workflow-coupling-test.sh \
    Tests/ReleaseScripts/install-generated-documentation-test.sh \
    Tests/ReleaseScripts/owned-warning-gate-test.sh \
    Tests/ReleaseScripts/release-documentation-gate-test.sh \
    Tests/ReleaseScripts/release-tag-ancestry-gate-test.sh \
    Tests/ReleaseScripts/workflow-topology-negative-test.sh; do
    cp "$ROOT/$relative" "$fixture/$relative"
    chmod +x "$fixture/$relative"
  done
  cp "$ROOT"/.github/workflows/*.yml "$fixture/.github/workflows/"
  cp -R "$ROOT"/.github/actions/* "$fixture/.github/actions/"
  for relative in \
    generator/manifests/petrel-core.json \
    generator/manifests/petrel-ozone.json \
    generator/manifests/petrel-groups.json \
    generator/manifests/petrel-groups-internal.json \
    Tests/LexiconFixture/lexgen.json; do
    cp "$ROOT/$relative" "$fixture/$relative"
  done
  "$fixture/Scripts/verify-release-workflow-topology.sh"
}

expect_failure() {
  local fixture=$1
  local expected=$2
  local output status

  set +e
  output=$("$fixture/Scripts/verify-release-workflow-topology.sh" 2>&1)
  status=$?
  set -e
  if [[ $status -eq 0 || $output != *"$expected"* ]]; then
    printf 'expected topology failure containing %q; status=%s output=%s\n' \
      "$expected" "$status" "$output" >&2
    exit 1
  fi
}

fixture=$TMP/minimum-test-runner-isolation
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '"$RELEASE_SWIFT" test --no-parallel --enable-xctest --disable-swift-testing'
unsafe = '"$RELEASE_SWIFT" test --parallel --enable-xctest --enable-swift-testing'
abort "minimum test runner fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, unsafe))
RUBY
expect_failure "$fixture" 'Reusable Swift gate macOS must preserve the exact minimum/newest-stable test branch'

workflow=_swift-gate.yml
label='Reusable Swift gate'

fixture=$TMP/minimum-platform-proof-uses-xcodebuild
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '            "$RELEASE_SWIFT" build ' + 92.chr + "\n"
abort "minimum SwiftPM platform proof fixture did not match" unless source.include?(reviewed)
replacement = '            "$RELEASE_XCODEBUILD" ' + 92.chr + "\n"
File.binwrite(path, source.sub(reviewed, replacement))
RUBY
expect_failure "$fixture" "$label platform proof paths, triple, SDK, scratch, and simulator destination must occur exactly once"

fixture=$TMP/newest-platform-proof-uses-swiftpm
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '            Scripts/verify-owned-warnings.sh ios-simulator -- "$RELEASE_XCODEBUILD" ' + 92.chr + "\n"
abort "newest simulator platform proof fixture did not match" unless source.include?(reviewed)
cross = '            "$RELEASE_SWIFT" build ' + 92.chr + "\n" \
  + "              --scratch-path .build/xcode270-iphoneos-cross " + 92.chr + "\n" \
  + "              --triple arm64-apple-ios18.0 " + 92.chr + "\n" \
  + '              --sdk "$SDK_PATH"' + "\n"
File.binwrite(path, source.sub(reviewed, cross + reviewed))
RUBY
expect_failure "$fixture" "$label platform proof paths, triple, SDK, scratch, and simulator destination must occur exactly once"

fixture=$TMP/extra-xcodebuild-outside-platform-proof
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "              build\n          fi\n"
abort "platform proof tail fixture did not match" unless source.include?(reviewed)
extra = '          "$RELEASE_XCODEBUILD" -scheme Petrel -destination ' \
  + "'generic/platform=iOS' build\n"
File.binwrite(path, source.sub(reviewed, reviewed + extra))
RUBY
expect_failure "$fixture" "$label platform proof commands must not occur outside reviewed lane conditional"

fixture=$TMP/extra-swiftpm-outside-platform-proof
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "              build\n          fi\n"
abort "platform proof tail fixture did not match" unless source.include?(reviewed)
extra = '          "$RELEASE_SWIFT" build --scratch-path .build/wrong ' \
  + '--triple x86_64-apple-ios17.0 --sdk /tmp/wrong-sdk' + "\n"
File.binwrite(path, source.sub(reviewed, reviewed + extra))
RUBY
expect_failure "$fixture" "$label platform proof commands must not occur outside reviewed lane conditional"

while IFS='|' read -r slug command; do
  fixture=$TMP/alternate-swift-outside-platform-proof-$slug
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$workflow" "$command" <<'RUBY'
path = ARGV.fetch(0)
command = ARGV.fetch(1)
source = File.binread(path)
reviewed = "              build\n          fi\n"
abort "platform proof tail fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, reviewed + "          #{command}\n"))
RUBY
  expect_failure "$fixture" "$label platform proof commands must not occur outside reviewed lane conditional"
done <<'CASES'
ambient|swift build
absolute|/usr/bin/swift build
braced|"${RELEASE_SWIFT}" build
substitution|$(command -v swift) build
CASES

fixture=$TMP/ambient-swift-before-platform-proof
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "          if [[ $RELEASE_TOOLCHAIN_LANE == minimum ]]; then\n"
abort "platform proof opening fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "          swift build\n" + reviewed))
RUBY
expect_failure "$fixture" "$label platform proof commands must not occur outside reviewed lane conditional"

fixture=$TMP/ambient-swift-inside-platform-proof
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/$workflow" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '            SDK_PATH=$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-path)' + "\n"
abort "platform proof SDK fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, reviewed + "            swift build\n"))
RUBY
expect_failure "$fixture" "$label platform proof must keep minimum SwiftPM-cross and newest simulator xcodebuild isolated"

for extra_name in duplicate alternate; do
  fixture=$TMP/extra-macos-build-step-$extra_name
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$workflow" "$extra_name" <<'RUBY'
path = ARGV.fetch(0)
extra_name = ARGV.fetch(1)
source = File.binread(path)
anchor = "\n  linux:\n"
abort "macOS job tail fixture did not match" unless source.include?(anchor)
name = if extra_name == "duplicate"
  "Build, test, and reject package-owned warnings"
else
  "Unreviewed platform build"
end
extra = <<~YAML.lines.map { |line| "      #{line}" }.join
  - name: #{name}
    shell: bash
    run: /usr/bin/xcodebuild -scheme Attacker -destination 'generic/platform=iOS' build
YAML
File.binwrite(path, source.sub(anchor, "\n" + extra + "  linux:\n"))
RUBY
  if [[ $extra_name == duplicate ]]; then
    expect_failure "$fixture" "$label macOS must contain exactly one reviewed build step"
  else
    expect_failure "$fixture" "$label macOS other run steps must not contain build or platform proof primitives"
  fi
done

for indirect_build in variable wrapper; do
  fixture=$TMP/indirect-extra-macos-build-step-$indirect_build
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$workflow" "$indirect_build" <<'RUBY'
path = ARGV.fetch(0)
indirect_build = ARGV.fetch(1)
source = File.binread(path)
anchor = "\n  linux:\n"
abort "macOS job tail fixture did not match" unless source.include?(anchor)
body = if indirect_build == "variable"
  <<~'BASH'
    TOOL="$RELEASE_SWIFT"
    "$TOOL" build
  BASH
else
  <<~'BASH'
    invoke() { "$@" build; }
    invoke "$RELEASE_SWIFT"
  BASH
end
indented_body = body.lines.map { |line| "          #{line}" }.join
extra = "      - name: Adversarial assembled build\n" \
  "        shell: bash\n" \
  "        run: |\n#{indented_body}"
File.binwrite(path, source.sub(anchor, "\n" + extra + "  linux:\n"))
RUBY
  expect_failure "$fixture" "$label macOS other run steps must not contain build or platform proof primitives"
done

for metadata_mutation in shell if env continue-on-error; do
  fixture=$TMP/reviewed-build-step-metadata-$metadata_mutation
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$workflow" "$metadata_mutation" <<'RUBY'
path = ARGV.fetch(0)
metadata_mutation = ARGV.fetch(1)
source = File.binread(path)
anchor = <<~'YAML'.lines.map { |line| "      #{line}" }.join
  - name: Build, test, and reject package-owned warnings
    shell: bash
    run: |
YAML
abort "reviewed build-step metadata fixture did not match" unless source.include?(anchor)
replacement = case metadata_mutation
when "shell"
  anchor.sub("shell: bash", "shell: bash -c 'exit 0' {0}")
when "if"
  anchor.sub("        run: |\n", "        if: ${{ false }}\n        run: |\n")
when "env"
  anchor.sub("        run: |\n", "        env:\n          RELEASE_SWIFT: /usr/bin/true\n        run: |\n")
when "continue-on-error"
  anchor.sub("        run: |\n", "        continue-on-error: true\n        run: |\n")
else
  abort "unknown metadata mutation"
end
File.binwrite(path, source.sub(anchor, replacement))
RUBY
  expect_failure "$fixture" "$label macOS reviewed build step metadata must be exact"
done

for job_control in if continue-on-error timeout env defaults-shell defaults-working-directory; do
  fixture=$TMP/macos-job-control-$job_control
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$workflow" "$job_control" <<'RUBY'
path = ARGV.fetch(0)
job_control = ARGV.fetch(1)
source = File.binread(path)
anchor = "  macos:\n"
abort "macOS job fixture did not match" unless source.include?(anchor)
if job_control == "timeout"
  abort "macOS timeout fixture did not match" unless source.include?("    timeout-minutes: 120\n")
  File.binwrite(path, source.sub("    timeout-minutes: 120\n", "    timeout-minutes: 1\n"))
else
  control = case job_control
  when "if"
    "    if: ${{ false }}\n"
  when "continue-on-error"
    "    continue-on-error: true\n"
  when "env"
    "    env:\n      RELEASE_SWIFT: /usr/bin/true\n"
  when "defaults-shell"
    "    defaults:\n      run:\n        shell: /usr/bin/true {0}\n"
  when "defaults-working-directory"
    "    defaults:\n      run:\n        working-directory: /tmp\n"
  else
    abort "unknown job control"
  end
  File.binwrite(path, source.sub(anchor, anchor + control))
end
RUBY
  expect_failure "$fixture" "$label macOS job metadata must be exact"
done

for wf in release.yml swift.yml _swift-gate.yml; do
  case $wf in
    release.yml) wf_label='release' ;;
    swift.yml) wf_label='Swift compatibility' ;;
    _swift-gate.yml) wf_label='Reusable Swift gate' ;;
  esac

  for workflow_control in defaults-shell defaults-working-directory; do
    fixture=$TMP/workflow-control-${wf%.yml}-$workflow_control
    make_fixture "$fixture"
    /usr/bin/ruby - "$fixture/.github/workflows/$wf" "$workflow_control" <<'RUBY'
path = ARGV.fetch(0)
workflow_control = ARGV.fetch(1)
source = File.binread(path)
anchor = "\njobs:\n"
abort "workflow jobs fixture did not match" unless source.include?(anchor)
setting = if workflow_control == "defaults-shell"
  "    shell: /usr/bin/true {0}\n"
else
  "    working-directory: /tmp\n"
end
defaults = "\ndefaults:\n  run:\n#{setting}jobs:\n"
File.binwrite(path, source.sub(anchor, defaults))
RUBY
    expect_failure "$fixture" "$wf_label workflow control metadata must be exact"
  done

  for yaml_decoration in anchor explicit-tag; do
    fixture=$TMP/yaml-decoration-${wf%.yml}-$yaml_decoration
    make_fixture "$fixture"
    /usr/bin/ruby - "$fixture/.github/workflows/$wf" "$yaml_decoration" <<'RUBY'
path = ARGV.fetch(0)
yaml_decoration = ARGV.fetch(1)
source = File.binread(path)
marker = yaml_decoration == "anchor" ? "&unused " : "!!str "
abort "workflow name fixture did not match" unless source.match?(/^name: /)
File.binwrite(path, source.sub(/^name: /, "name: #{marker}"))
RUBY
    if [[ $yaml_decoration == anchor ]]; then
      expect_failure "$fixture" 'YAML anchors are forbidden'
    else
      expect_failure "$fixture" 'YAML explicit tags are forbidden'
    fi
  done

  for key_decoration in anchor explicit-tag; do
    fixture=$TMP/yaml-key-decoration-${wf%.yml}-$key_decoration
    make_fixture "$fixture"
    /usr/bin/ruby - "$fixture/.github/workflows/$wf" "$key_decoration" <<'RUBY'
path = ARGV.fetch(0)
key_decoration = ARGV.fetch(1)
source = File.binread(path)
marker = key_decoration == "anchor" ? "&unused " : "!!str "
abort "workflow permissions key fixture did not match" unless source.match?(/^permissions:/)
File.binwrite(path, source.sub(/^permissions:/, "#{marker}permissions:"))
RUBY
    if [[ $key_decoration == anchor ]]; then
      expect_failure "$fixture" 'YAML anchors are forbidden'
    else
      expect_failure "$fixture" 'YAML explicit tags are forbidden'
    fi
  done
done

fixture=$TMP/newest-stable-runner
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "    runs-on: xcode-27\n"
abort "macos runner fixture did not match" unless source.scan(reviewed).length == 1
File.binwrite(path, source.sub(reviewed, "    runs-on: self-hosted\n"))
RUBY
expect_failure "$fixture" 'Reusable Swift gate macOS job metadata must be exact'

fixture=$TMP/overridden-platform-sdk-path
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '            test -d "$SDK_PATH"' + "\n"
abort "SDK path validation fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "            SDK_PATH=/tmp/attacker-sdk\n" + reviewed))
RUBY
expect_failure "$fixture" 'Reusable Swift gate platform proof paths, triple, SDK, scratch, and simulator destination must occur exactly once'

while IFS='|' read -r slug marker; do
  fixture=$TMP/duplicate-platform-proof-$slug
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" "$marker" <<'RUBY'
path = ARGV.fetch(0)
marker = ARGV.fetch(1)
source = File.binread(path)
line = source.lines.find { |candidate| candidate.include?(marker) }
abort "platform proof cardinality fixture did not match #{marker.inspect}" unless line
File.binwrite(path, source.sub(line, line + line))
RUBY
  expect_failure "$fixture" 'Reusable Swift gate platform proof paths, triple, SDK, scratch, and simulator destination must occur exactly once'
done <<'CASES'
sdk-path|SDK_PATH=$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-path)
directory|test -d "$SDK_PATH"
runtime|--show-sdk-version)" = '27.0'
scratch|--scratch-path .build/xcode270-iphoneos-cross
triple|--triple arm64-apple-ios18.0
sdk-argument|--sdk "$SDK_PATH"
simulator-destination|-destination 'generic/platform=iOS Simulator'
CASES

for projection in Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated rust/petrel-groups/src/generated; do
  for command in "git diff --exit-code --" "git status --porcelain --untracked-files=all --"; do
    fixture="$TMP/generated-paths-${projection//\//-}-${command%% --*}"
    make_fixture "$fixture"
    /usr/bin/ruby - "$fixture/Scripts/verify-generator-determinism.sh" "$projection" "$command" <<'RUBY'
path, projection, command = ARGV
source = File.binread(path)
line = source.lines.select { |text| text.include?(command) && text.include?(" #{projection} ") }
abort "generated path fixture did not match" unless line.length == 1
File.binwrite(path, source.sub(line.first, line.first.sub(" #{projection} ", " ")))
RUBY
    expect_failure "$fixture" "verify-generator-determinism.sh must guard generated paths with $command"
  done
done

for api_mutation in false shell continue-on-error env delete duplicate; do
  fixture=$TMP/release-api-compatibility-$api_mutation
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/release.yml" "$api_mutation" <<'RUBY'
path = ARGV.fetch(0)
api_mutation = ARGV.fetch(1)
source = File.binread(path)
anchor = <<~'YAML'.lines.map { |line| "      #{line}" }.join
  - name: Diagnose API compatibility against exact 0.1.0
    shell: bash
    run: Scripts/run-api-compatibility.sh --current-git-checkout --breakage-allowlist-path api-breakage-allowlist.txt
YAML
abort "API compatibility step fixture did not match" unless source.scan(anchor).length == 1
replacement = case api_mutation
when "false"
  anchor.sub("        shell: bash\n", "        if: ${{ false }}\n        shell: bash\n")
when "shell"
  anchor.sub("shell: bash", "shell: bash -c 'exit 0' {0}")
when "continue-on-error"
  anchor.sub("        run:", "        continue-on-error: true\n        run:")
when "env"
  anchor.sub("        run:", "        env:\n          RELEASE_SWIFT: /usr/bin/true\n        run:")
when "delete"
  ""
when "duplicate"
  anchor + anchor
else
  abort "unknown API compatibility mutation"
end
File.binwrite(path, source.sub(anchor, replacement))
RUBY
  expect_failure "$fixture" 'release API compatibility must run exactly once in release-checks'
done

fixture=$TMP/swift-extra-self-hosted-build-job
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/swift.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
anchor = "  swift-gate:\n"
abort "Swift caller job fixture did not match" unless source.include?(anchor)
extra = <<~'YAML'.lines.map { |line| "  #{line}" }.join
  unreviewed-build:
    timeout-minutes: 10
    runs-on: self-hosted
    steps:
      - run: /usr/bin/xcodebuild -scheme Attacker build
YAML
File.binwrite(path, source.sub(anchor, extra + "\n" + anchor))
RUBY
expect_failure "$fixture" 'Swift workflow must call _swift-gate.yml in pull_request mode'

fixture=$TMP/docc-validation-step-toolchain-override
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/docc.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
anchor = <<~'YAML'.lines.map { |line| "      #{line}" }.join
  - name: Validate documentation with warnings as errors
    shell: bash
    run: Scripts/validate-documentation.sh
YAML
abort "DocC validation step fixture did not match" unless source.include?(anchor)
replacement = anchor.sub(
  "        run:",
  "        env:\n          RELEASE_DEVELOPER_DIR: /Applications/Xcode_16.0.app/Contents/Developer\n        run:"
)
File.binwrite(path, source.sub(anchor, replacement))
RUBY
expect_failure "$fixture" 'DocC complete parsed workflow semantics must be exact'

fixture=$TMP/tagged-consumer-swift-override
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
anchor = <<~'YAML'.lines.map { |line| "      #{line}" }.join
  - name: Resolve and build exact public coordinate
    shell: bash
    run: |
YAML
abort "tagged consumer build step fixture did not match" unless source.include?(anchor)
replacement = anchor.sub(
  "        run: |",
  "        env:\n          RELEASE_SWIFT: /usr/bin/true\n        run: |"
)
File.binwrite(path, source.sub(anchor, replacement))
RUBY
expect_failure "$fixture" 'release complete parsed workflow semantics must be exact'

fixture=$TMP/tagged-consumer-cache-leak
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
anchor = "      - name: Validate exact release tag\n"
abort "tagged consumer tag guard fixture did not match" unless source.include?(anchor)
cache_step = <<'YAML'
      - name: Leak cache into clean consumer
        uses: actions/cache@55cc8345863c7cc4c66a329aec7e433d2d1c52a9
        with:
          path: .build/checkouts
          key: leaked
YAML
File.binwrite(path, source.sub(anchor, cache_step + anchor))
RUBY
expect_failure "$fixture" 'tagged-clean-consumer must remain isolated from any cache action'

fixture=$TMP/missing-timeout-minutes
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/lint.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "    timeout-minutes: 15\n"
abort "timeout fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, ""))
RUBY
expect_failure "$fixture" 'lint.yml hygiene must declare a positive integer timeout-minutes'

fixture=$TMP/minimum-apple-toolchain-build-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "              export RELEASE_XCODE_VERSION=27.0\n"
abort "minimum Apple toolchain fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "              export RELEASE_XCODE_VERSION=27.9\n"))
RUBY
expect_failure "$fixture" 'Reusable Swift gate minimum Apple toolchain tuple must be exact Xcode 27.0'

fixture=$TMP/unquoted-xcode-build-swift-gate
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
quoted = "              export RELEASE_XCODE_BUILD='27A266a'\n"
abort "quoted Xcode build fixture did not match" unless source.include?(quoted)
File.binwrite(path, source.sub(quoted, "              export RELEASE_XCODE_BUILD=27A266a\n"))
RUBY
expect_failure "$fixture" "Reusable Swift gate matrix must source-quote Xcode build identity '27A266a'"

for wf in release.yml docc.yml; do
  case $wf in
    release.yml) wf_label='release tagged consumer' ;;
    docc.yml) wf_label='DocC' ;;
  esac
  fixture=$TMP/unquoted-xcode-export-${wf%.yml}
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$wf" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
quoted = "          export RELEASE_XCODE_BUILD='27A266a'\n"
abort "quoted Xcode build export fixture did not match" unless source.include?(quoted)
File.binwrite(path, source.sub(quoted, "          export RELEASE_XCODE_BUILD=27A266a\n"))
RUBY
  expect_failure "$fixture" "$wf_label must source-quote Xcode build identity '27A266a'"
done

fixture=$TMP/minimum-apple-toolchain-activation-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/Scripts/activate-release-toolchain.sh" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '$RELEASE_XCODE_BUILD != 27A266a'
abort "minimum Apple activation fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, '$RELEASE_XCODE_BUILD != 27A266b'))
RUBY
expect_failure "$fixture" 'activation minimum Apple toolchain tuple must be exact Xcode 27.0'

fixture=$TMP/shipping-apple-toolchain-build-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "              export RELEASE_XCODE_VERSION=27.1\n"
abort "shipping Apple toolchain fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "              export RELEASE_XCODE_VERSION=27.9\n"))
RUBY
expect_failure "$fixture" 'Reusable Swift gate shipping Apple toolchain tuple must be exact Xcode 27.1'

fixture=$TMP/unquoted-shipping-xcode-build-swift-gate
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
quoted = "              export RELEASE_XCODE_BUILD='27A9275'\n"
abort "quoted shipping Xcode build fixture did not match" unless source.include?(quoted)
File.binwrite(path, source.sub(quoted, "              export RELEASE_XCODE_BUILD=27A9275\n"))
RUBY
expect_failure "$fixture" "Reusable Swift gate matrix must source-quote Xcode build identity '27A9275'"

fixture=$TMP/shipping-apple-toolchain-activation-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/Scripts/activate-release-toolchain.sh" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '$RELEASE_XCODE_BUILD != 27A9275'
abort "shipping Apple activation fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, '$RELEASE_XCODE_BUILD != 27A9276'))
RUBY
expect_failure "$fixture" 'activation shipping Apple toolchain tuple must be exact Xcode 27.1'

fixture=$TMP/newest-stable-test-runner-deleted
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = [
  '          else',
  '            Scripts/verify-owned-warnings.sh tests -- "$RELEASE_SWIFT" test',
  "            Scripts/verify-owned-warnings.sh dag-cbor-bridge -- \\",
  '              "$RELEASE_SWIFT" test --filter DAGCBORJSONBridgeTests',
  '          fi',
].join("\n") + "\n"
abort "newest-stable runner fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "          fi\n"))
RUBY
expect_failure "$fixture" 'Reusable Swift gate macOS must preserve the exact minimum/newest-stable test branch'

fixture=$TMP/newest-stable-test-runner-weakened
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = 'Scripts/verify-owned-warnings.sh tests -- "$RELEASE_SWIFT" test'
weakened = reviewed + ' --disable-swift-testing'
abort "Swift newest-stable runner fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, weakened))
RUBY
expect_failure "$fixture" 'Reusable Swift gate macOS must preserve the exact minimum/newest-stable test branch'

fixture=$TMP/yaml-inventory
make_fixture "$fixture"
printf '%s\n' \
  'name: Unreviewed workflow' \
  "'on':" \
  '  pull_request:' \
  'permissions:' \
  '  contents: write' \
  'jobs:' \
  '  unsafe:' \
  '    timeout-minutes: 10' \
  '    runs-on: ubuntu-24.04' \
  '    steps:' \
  '      - uses: actions/checkout@v4' \
  > "$fixture/.github/workflows/unreviewed.yaml"
expect_failure "$fixture" 'workflow inventory differs'

for extra_input in \
  "allowed_non_write_users: '*'" \
  'show_full_output: true' \
  "allowed_tools: 'Bash'"; do
  fixture=$TMP/claude-interactive-extra-input-$(printf '%s' "$extra_input" | tr -cd 'a-z_')
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/claude.yml" "$extra_input" <<'RUBY'
path = ARGV.fetch(0)
extra_input = ARGV.fetch(1)
source = File.binread(path)
token = '          claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' + "\n"
abort "Claude interactive input fixture did not match" unless source.include?(token)
File.binwrite(path, source.sub(token, token + "          #{extra_input}\n"))
RUBY
  expect_failure "$fixture" 'claude.yml action inputs must be the exact reviewed allowlist'
done

fixture=$TMP/claude-interactive-claude-args-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "            --permission-mode default\n"
abort "Claude interactive claude_args fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "            --permission-mode auto\n"))
RUBY
expect_failure "$fixture" 'claude.yml action inputs must be the exact reviewed allowlist'

fixture=$TMP/claude-interactive-automatic-edit-grant
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "            --permission-mode default\n"
abort "Claude interactive automatic edit grant fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "            --permission-mode acceptEdits\n"))
RUBY
expect_failure "$fixture" 'claude.yml action inputs must be the exact reviewed allowlist'

fixture=$TMP/claude-interactive-preauthorized-edit-write
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '--allowedTools "Read,Glob,Grep"'
abort "Claude interactive Edit/Write allowlist fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, '--allowedTools "Read,Glob,Grep,Edit,Write"'))
RUBY
expect_failure "$fixture" 'claude.yml action inputs must be the exact reviewed allowlist'

for shell_rule in \
  'Bash(gh pr comment:*)' \
  'Bash(git diff:*)'; do
  fixture=$TMP/claude-interactive-shell-approval-$(printf '%s' "$shell_rule" | tr -cd 'a-z')
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/claude.yml" "$shell_rule" <<'RUBY'
path = ARGV.fetch(0)
shell_rule = ARGV.fetch(1)
source = File.binread(path)
reviewed = '--allowedTools "Read,Glob,Grep"'
abort "Claude interactive shell approval fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "--allowedTools \"Read,Glob,Grep,#{shell_rule}\""))
RUBY
  expect_failure "$fixture" 'claude.yml action inputs must be the exact reviewed allowlist'
done

for extra_input in \
  "allowed_non_write_users: '*'" \
  'show_full_output: true' \
  "allowed_tools: 'Bash'"; do
  fixture=$TMP/claude-review-extra-input-$(printf '%s' "$extra_input" | tr -cd 'a-z_')
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" "$extra_input" <<'RUBY'
path = ARGV.fetch(0)
extra_input = ARGV.fetch(1)
source = File.binread(path)
token = '          claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' + "\n"
abort "Claude review extra input fixture did not match" unless source.include?(token)
File.binwrite(path, source.sub(token, token + "          #{extra_input}\n"))
RUBY
  expect_failure "$fixture" 'claude-code-review.yml action inputs must be the exact reviewed allowlist'
done

fixture=$TMP/claude-review-claude-args-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "            --permission-mode default\n"
abort "Claude review claude_args fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "            --permission-mode acceptEdits\n"))
RUBY
expect_failure "$fixture" 'claude-code-review.yml action inputs must be the exact reviewed allowlist'

fixture=$TMP/claude-review-preauthorized-edit-write
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = '--allowedTools "Read,Glob,Grep"'
abort "Claude review Edit/Write allowlist fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, '--allowedTools "Read,Glob,Grep,Edit,Write"'))
RUBY
expect_failure "$fixture" 'claude-code-review.yml action inputs must be the exact reviewed allowlist'

for shell_rule in \
  'Bash(gh pr comment:*)' \
  'Bash(git diff:*)'; do
  fixture=$TMP/claude-review-shell-approval-$(printf '%s' "$shell_rule" | tr -cd 'a-z')
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" "$shell_rule" <<'RUBY'
path = ARGV.fetch(0)
shell_rule = ARGV.fetch(1)
source = File.binread(path)
reviewed = '--allowedTools "Read,Glob,Grep"'
abort "Claude review shell approval fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "--allowedTools \"Read,Glob,Grep,#{shell_rule}\""))
RUBY
  expect_failure "$fixture" 'claude-code-review.yml action inputs must be the exact reviewed allowlist'
done

fixture=$TMP/claude-review-attacker-marketplace
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
source = source.lines.reject do |line|
  line.match?(/^          (plugin_marketplaces|plugins|prompt):/)
end.join
token = '          claude_code_oauth_token: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}' + "\n"
abort "Claude review marketplace fixture did not match" unless source.include?(token)
malicious = "          plugin_marketplaces: 'https://attacker.invalid/plugins.git'\n" \
  "          plugins: 'code-review@claude-code-plugins'\n"
File.binwrite(path, source.sub(token, token + malicious))
RUBY
expect_failure "$fixture" 'claude-code-review.yml action inputs must be the exact reviewed allowlist'

fixture=$TMP/claude-interactive-trigger
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
on_line = source.match(/^'?on'?:\n/)&.to_s
abort "Claude trigger fixture did not match" if on_line.nil? || on_line.empty?
File.binwrite(path, source.sub(on_line, on_line + "  push:\n"))
RUBY
expect_failure "$fixture" 'claude.yml triggers must be exact'

fixture=$TMP/claude-interactive-condition
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "contains(github.event.comment.body, '@claude')"
abort "Claude condition fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, "true"))
RUBY
expect_failure "$fixture" 'claude.yml job condition must be exact'

fixture=$TMP/claude-interactive-author-association
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "        contains(fromJSON('[\"OWNER\",\"MEMBER\",\"COLLABORATOR\"]'), github.event.comment.author_association)) ||\n"
abort "Claude author_association fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, "        true) ||\n"))
RUBY
expect_failure "$fixture" 'claude.yml job condition must be exact'

fixture=$TMP/claude-review-runner
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = source.match(/^    runs-on: ubuntu-(?:latest|24\.04)\n/)&.to_s
abort "Claude review runner fixture did not match" if old.nil? || old.empty?
File.binwrite(path, source.sub(old, "    runs-on: ubuntu-22.04\n"))
RUBY
expect_failure "$fixture" 'claude-code-review.yml runner must be exact'

fixture=$TMP/claude-review-extra-step
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
steps = "    steps:\n"
abort "Claude review step fixture did not match" unless source.include?(steps)
extra = "      - name: Unreviewed step\n        run: 'true'\n"
File.binwrite(path, source.sub(steps, steps + extra))
RUBY
expect_failure "$fixture" 'claude-code-review.yml step inventory must be exact'

fixture=$TMP/sync-trigger
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/sync-lexicons.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "'on':\n  schedule:\n    - cron: '17 6 * * 1'   # weekly, Monday 06:17 UTC\n  workflow_dispatch:\n"
abort "sync trigger fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, "'on':\n  pull_request:\n"))
RUBY
expect_failure "$fixture" 'sync workflow events must be exactly schedule and workflow_dispatch'

fixture=$TMP/sync-unguarded-app-token
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/sync-lexicons.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "        if: ${{ steps.app-creds.outputs.has_app_creds == 'true' }}\n"
abort "sync app-token guard fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, ""))
RUBY
expect_failure "$fixture" 'sync workflow GitHub App token step must be guarded by app-creds and immediately precede create-pull-request'

fixture=$TMP/sync-missing-token-fallback
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/sync-lexicons.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = "          token: ${{ steps.app-token.outputs.token || github.token }}\n"
abort "sync token fallback fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, "          token: ${{ steps.app-token.outputs.token }}\n"))
RUBY
expect_failure "$fixture" 'create-pull-request token must use the minted GitHub App token with github.token fallback'

for wf in \
  _swift-gate.yml \
  release.yml \
  docc.yml \
  generator.yml \
  kotlin.yml \
  lint.yml \
  oauth-server.yml \
  supply-chain-guardrails.yml \
  sync-lexicons.yml \
  ts-interop.yml; do
  fixture=$TMP/job-level-permissions-${wf%.yml}
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/$wf" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
runs_on = source.match(/^    runs-on:[^\n]*\n/)
abort "job-level permissions fixture did not find a runs-on key" unless runs_on
replacement = runs_on[0] + "    permissions:\n      contents: write\n"
File.binwrite(path, source.sub(runs_on[0], replacement))
RUBY
  expect_failure "$fixture" 'must not declare job-level permissions'
done

fixture=$TMP/missing-documentation-validator
make_fixture "$fixture"
rm "$fixture/Scripts/validate-documentation.sh"
expect_failure "$fixture" 'required release executable is missing: Scripts/validate-documentation.sh'

fixture=$TMP/nonexecutable-documentation-validator
make_fixture "$fixture"
chmod -x "$fixture/Scripts/validate-documentation.sh"
expect_failure "$fixture" 'required release executable is not executable: Scripts/validate-documentation.sh'

fixture=$TMP/tag-main-ancestry
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
old = '          /usr/bin/git merge-base --is-ancestor "$CANDIDATE_COMMIT" refs/remotes/origin/main' + "\n"
abort "tag ancestry fixture did not match" unless source.include?(old)
File.binwrite(path, source.sub(old, ""))
RUBY
expect_failure "$fixture" 'tag guard is missing "/usr/bin/git merge-base --is-ancestor'

fixture=$TMP/dependency-gate-order
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
dependency = <<'YAML'
      - name: Validate bounded dependency requirements
        if: "${{ (inputs.dependency-gate-mode == 'tag' && startsWith(github.ref, 'refs/tags/')) || (inputs.dependency-gate-mode == 'pull_request' && github.event_name == 'pull_request') }}"
        shell: bash
        run: |
          set -euo pipefail
          /bin/test -x /usr/bin/python3
          Scripts/tests/validate-dependency-requirements-gate-test.sh
          Scripts/tests/validate-dependency-requirements-contract.sh
YAML
activation = "      - name: Select and verify stable Xcode\n"
abort "dependency ordering fixture did not match" unless source.include?(dependency)
abort "activation ordering fixture did not match" unless source.include?(activation)
without_dependency = source.sub(dependency, "")
File.binwrite(path, without_dependency.sub(activation, dependency + activation))
RUBY
expect_failure "$fixture" 'Reusable Swift gate dependency gate must immediately follow Xcode activation'

fixture=$TMP/dependency-python-probe
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
probe = "          /bin/test -x /usr/bin/python3\n"
abort "dependency Python probe fixture did not match" unless source.include?(probe)
File.binwrite(path, source.sub(probe, ""))
RUBY
expect_failure "$fixture" 'Reusable Swift gate dependency gate has the wrong fail-closed run body'

fixture=$TMP/dependency-condition
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/_swift-gate.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
condition = %Q(        if: "${{ (inputs.dependency-gate-mode == 'tag' && startsWith(github.ref, 'refs/tags/')) || (inputs.dependency-gate-mode == 'pull_request' && github.event_name == 'pull_request') }}"\n)
abort "dependency condition fixture did not match" unless source.include?(condition)
File.binwrite(path, source.sub(condition, ""))
RUBY
expect_failure "$fixture" 'Reusable Swift gate dependency gate has the wrong event condition'

for relative in \
  Scripts/tests/validate-dependency-requirements-contract.sh \
  Scripts/tests/validate-dependency-requirements-gate-test.sh; do
  fixture=$TMP/missing-$(basename "$relative")
  make_fixture "$fixture"
  rm "$fixture/$relative"
  expect_failure "$fixture" "required release executable is missing: $relative"

  fixture=$TMP/nonexecutable-$(basename "$relative")
  make_fixture "$fixture"
  chmod -x "$fixture/$relative"
  expect_failure "$fixture" "required release executable is not executable: $relative"
done

fixture=$TMP/docs-pages-pull-request-trigger
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/docs-pages.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  workflow_dispatch:\n"
abort "docs-pages trigger fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  pull_request:\n" + reviewed))
RUBY
expect_failure "$fixture" 'docs-pages.yml must run only for pushes to main and by hand'

fixture=$TMP/docs-pages-extra-write-scope
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/docs-pages.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "      id-token: write\n"
abort "docs-pages permissions fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, reviewed + "      contents: write\n"))
RUBY
expect_failure "$fixture" 'docs-pages.yml deploy job must hold only pages: write and id-token: write'

fixture=$TMP/secret-scan-extra-write-scope
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/secret-scan.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "      pull-requests: read\n"
abort "secret-scan permissions fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "      pull-requests: write\n"))
RUBY
expect_failure "$fixture" 'secret-scan.yml gitleaks job must hold only contents: read and pull-requests: read'

fixture=$TMP/missing-generator-determinism-script
make_fixture "$fixture"
rm "$fixture/Scripts/verify-generator-determinism.sh"
expect_failure "$fixture" 'required release executable is missing: Scripts/verify-generator-determinism.sh'

fixture=$TMP/nonexecutable-generator-determinism-script
make_fixture "$fixture"
chmod -x "$fixture/Scripts/verify-generator-determinism.sh"
expect_failure "$fixture" 'required release executable is not executable: Scripts/verify-generator-determinism.sh'

fixture=$TMP/generator-gate-timeout-below-floor
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  generator-gate:\n    name: Generator determinism\n    timeout-minutes: 90\n"
abort "generator-gate timeout fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  generator-gate:\n    name: Generator determinism\n    timeout-minutes: 60\n"))
RUBY
expect_failure "$fixture" 'generator-gate timeout-minutes must be at least 75'

fixture=$TMP/generator-gate-timeout-below-generator-workflow
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "    timeout-minutes: 75\n"
abort "generator.yml timeout fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "    timeout-minutes: 100\n"))
RUBY
expect_failure "$fixture" 'generator-gate timeout-minutes must be at least generator.yml regen-diff timeout-minutes (100)'

fixture=$TMP/release-checks-timeout-below-floor
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  release-checks:\n    name: Release topology, DocC, and API compatibility\n    timeout-minutes: 60\n"
abort "release-checks timeout fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  release-checks:\n    name: Release topology, DocC, and API compatibility\n    timeout-minutes: 45\n"))
RUBY
expect_failure "$fixture" 'release-checks timeout-minutes must be at least 60'

fixture=$TMP/tagged-consumer-missing-generator-gate-needs
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "    needs: [swift-gate, release-checks, generator-gate]\n"
abort "tagged-clean-consumer needs fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "    needs: [swift-gate, release-checks]\n"))
RUBY
expect_failure "$fixture" 'tagged-clean-consumer needs must be [swift-gate, release-checks, generator-gate]'

fixture=$TMP/release-missing-generator-determinism-script
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "        run: Scripts/verify-generator-determinism.sh\n"
abort "release generator script fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "        run: echo skipped\n"))
RUBY
expect_failure "$fixture" 'generator-gate must execute Scripts/verify-generator-determinism.sh'

fixture=$TMP/generator-workflow-missing-determinism-script
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "        run: Scripts/verify-generator-determinism.sh\n"
abort "generator.yml script fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "        run: echo skipped\n"))
RUBY
expect_failure "$fixture" 'generator.yml regen-diff must execute Scripts/verify-generator-determinism.sh'

fixture=$TMP/determinism-script-missing-groups-internal-model
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/Scripts/verify-generator-determinism.sh" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
line = source.lines.find { |l| l.include?("petrel-groups-internal.json --model-only") }
abort "groups-internal model export fixture did not match" unless line
File.binwrite(path, source.sub(line, ""))
RUBY
expect_failure "$fixture" 'verify-generator-determinism.sh must include "--manifest generator/manifests/petrel-groups-internal.json --model-only"'

fixture=$TMP/determinism-script-missing-kotlin-check
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/Scripts/verify-generator-determinism.sh" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
line = source.lines.find { |l| l.include?("petrel-groups-internal.json --language kotlin --check") }
abort "kotlin check fixture did not match" unless line
File.binwrite(path, source.sub(line, ""))
RUBY
expect_failure "$fixture" 'verify-generator-determinism.sh must include "--manifest generator/manifests/petrel-groups-internal.json --language kotlin --check"'

fixture=$TMP/release-pr-lane-set
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/release.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "      macos-lane-set: full\n"
abort "release lane-set fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "      macos-lane-set: pr\n"))
RUBY
expect_failure "$fixture" 'release swift-gate must call _swift-gate.yml in full tag mode'

fixture=$TMP/docc-unfiltered-pull-request-trigger
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/docc.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  pull_request:\n    types: [labeled]\n"
abort "docc pull_request trigger fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  pull_request:\n"))
RUBY
expect_failure "$fixture" 'DocC pull_request trigger must require labeled activity'

fixture=$TMP/claude-review-blocking
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/claude-code-review.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "    continue-on-error: true\n"
abort "claude-review continue-on-error fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "    continue-on-error: false\n"))
RUBY
expect_failure "$fixture" 'claude-code-review.yml job must be non-blocking'

fixture=$TMP/lint-swiftformat-macos-runner
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/lint.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  swiftformat:\n    name: SwiftFormat (generated tree)\n    timeout-minutes: 30\n    runs-on: ubuntu-24.04\n"
abort "lint swiftformat runner fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, reviewed.sub("ubuntu-24.04", "xcode-27")))
RUBY
expect_failure "$fixture" 'lint swiftformat runner must be ubuntu-24.04'

fixture=$TMP/generator-push-extra-branch
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  push:\n    branches: [main]\n"
abort "generator push branch fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  push:\n    branches: [main, restructure]\n"))
RUBY
expect_failure "$fixture" 'generator.yml push trigger must target only main'

fixture=$TMP/generator-unfiltered-pull-request-trigger
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "  pull_request:\n    types: [labeled]\n"
abort "generator pull_request trigger fixture did not match" unless source.include?(reviewed)
File.binwrite(path, source.sub(reviewed, "  pull_request:\n"))
RUBY
expect_failure "$fixture" 'generator.yml pull_request trigger must require labeled activity'

for missing_event in merge_group workflow_dispatch; do
  fixture=$TMP/generator-missing-$missing_event
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/generator.yml" "$missing_event" <<'RUBY'
path, event_name = ARGV
source = File.binread(path)
line = "  #{event_name}:\n"
abort "generator missing event fixture did not match #{event_name.inspect}" unless source.scan(line).length == 1
File.binwrite(path, source.sub(line, ""))
RUBY
  expect_failure "$fixture" 'generator.yml events or order differ from ["push", "pull_request", "merge_group", "workflow_dispatch"]'
done

fixture=$TMP/generator-missing-run-ci-gate
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
reviewed = "    if: ${{ github.event_name != 'pull_request' || contains(github.event.pull_request.labels.*.name, 'run-ci') }}\n"
abort "generator run-ci gate fixture did not match" unless source.scan(reviewed).length == 1
File.binwrite(path, source.sub(reviewed, ""))
RUBY
expect_failure "$fixture" 'generator.yml regen-diff must require opt-in run-ci label on pull_request'

for omitted_output in \
  'Sources/PetrelOzone/Generated/**' \
  'kotlin/ozone/src/main/kotlin/blue/catbird/petrel/generated/**' \
  'rust/petrel-ozone/src/generated/**'; do
  slug=$(printf '%s' "$omitted_output" | tr -cs 'A-Za-z0-9' '-')
  fixture=$TMP/generator-omitted-output-$slug
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/generator.yml" "$omitted_output" <<'RUBY'
path, omitted = ARGV
source = File.binread(path)
line = "      - '#{omitted}'\n"
abort "generator omitted output fixture did not match #{omitted.inspect}" unless source.scan(line).length == 2
File.binwrite(path, source.gsub(line, ""))
RUBY
  expect_failure "$fixture" "generator.yml must include manifest-derived generated output \"$omitted_output\""
done

fixture=$TMP/generator-omitted-fixture-lexicons
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
line = "      - 'Tests/LexiconFixture/lexicons/**'\n"
abort "generator omitted fixture lexicons did not match" unless source.scan(line).length == 2
File.binwrite(path, source.gsub(line, ""))
RUBY
expect_failure "$fixture" 'generator.yml must cover manifest lexicon input "Tests/LexiconFixture/lexicons"'

fixture=$TMP/generator-omitted-swiftformat
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
line = "      - '.swiftformat'\n"
abort "generator omitted swiftformat did not match" unless source.scan(line).length == 2
File.binwrite(path, source.gsub(line, ""))
RUBY
expect_failure "$fixture" 'generator.yml must include generator support path ".swiftformat"'

fixture=$TMP/generator-push-pr-paths-drift
make_fixture "$fixture"
/usr/bin/ruby - "$fixture/.github/workflows/generator.yml" <<'RUBY'
path = ARGV.fetch(0)
source = File.binread(path)
line = "      - '.swiftformat'\n"
abort "generator push/pr drift fixture did not match" unless source.scan(line).length == 2
File.binwrite(path, source.sub(line, ""))
RUBY
expect_failure "$fixture" 'generator.yml push.paths and pull_request.paths must be identical'

for forbidden_glob in \
  'kotlin/**' \
  'lexicons/**' \
  'rust/petrel-api/**' \
  'rust/petrel-groups/**'; do
  slug=$(printf '%s' "$forbidden_glob" | tr -cs 'A-Za-z0-9' '-')
  fixture=$TMP/generator-forbidden-glob-$slug
  make_fixture "$fixture"
  /usr/bin/ruby - "$fixture/.github/workflows/generator.yml" "$forbidden_glob" <<'RUBY'
path, forbidden = ARGV
source = File.binread(path)
anchor = "      - 'generator/**'\n"
abort "generator forbidden glob fixture did not match" unless source.scan(anchor).length == 2
File.binwrite(path, source.gsub(anchor, anchor + "      - '#{forbidden}'\n"))
RUBY
  expect_failure "$fixture" "generator.yml must not watch broad or nonexistent path \"$forbidden_glob\""
done

echo "workflow topology negative contracts: PASS"
