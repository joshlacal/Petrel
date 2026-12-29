#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)
SWIFT_WORKFLOW=$ROOT/.github/workflows/swift.yml
RELEASE_WORKFLOW=$ROOT/.github/workflows/release.yml
SWIFT_GATE_WORKFLOW=$ROOT/.github/workflows/_swift-gate.yml
GATE=Scripts/tests/validate-dependency-requirements-gate-test.sh
CONTRACT=Scripts/tests/validate-dependency-requirements-contract.sh

/usr/bin/ruby - "$SWIFT_WORKFLOW" "$RELEASE_WORKFLOW" "$SWIFT_GATE_WORKFLOW" "$GATE" "$CONTRACT" <<'RUBY'
require "psych"

swift_path, release_path, swift_gate_path, gate, contract = ARGV

def load_workflow(path)
  Psych.safe_load(
    File.binread(path),
    permitted_classes: [],
    permitted_symbols: [],
    aliases: false
  )
end

def verify_caller(workflow, label, expected_mode)
  caller_job = workflow.fetch("jobs").fetch("swift-gate")
  abort "#{label} must call ./.github/workflows/_swift-gate.yml" unless
    caller_job["uses"] == "./.github/workflows/_swift-gate.yml"
  abort "#{label} must pass dependency-gate-mode=#{expected_mode}" unless
    caller_job.dig("with", "dependency-gate-mode") == expected_mode
end

verify_caller(load_workflow(swift_path), "Swift compatibility", "pull_request")
verify_caller(load_workflow(release_path), "release", "tag")

gate_workflow = load_workflow(swift_gate_path)
jobs = gate_workflow.fetch("jobs")
macos_steps = jobs.fetch("macos").fetch("steps")
activation_index = macos_steps.index do |step|
  step["name"] == "Select and verify stable Xcode"
end
abort "Reusable Swift gate stable Xcode activation step is missing" unless activation_index
dependency_step = macos_steps.fetch(activation_index + 1)
abort "Reusable Swift gate dependency gate must immediately follow Xcode activation" unless
  dependency_step["name"] == "Validate bounded dependency requirements"
expected_condition = "${{ (inputs.dependency-gate-mode == 'tag' && startsWith(github.ref, 'refs/tags/')) || (inputs.dependency-gate-mode == 'pull_request' && github.event_name == 'pull_request') }}"
abort "Reusable Swift gate dependency gate has the wrong event condition" unless
  dependency_step["if"] == expected_condition
expected_run = <<~SH
  set -euo pipefail
  /bin/test -x /usr/bin/python3
  #{gate}
  #{contract}
SH
abort "Reusable Swift gate dependency gate has the wrong fail-closed run body" unless
  dependency_step["shell"] == "bash" && dependency_step["run"] == expected_run

gate_occurrences = jobs.transform_values do |job|
  job.fetch("steps").sum { |step| step.fetch("run", "").scan(gate).length }
end
contract_occurrences = jobs.transform_values do |job|
  job.fetch("steps").sum { |step| step.fetch("run", "").scan(contract).length }
end
abort "Reusable Swift gate must invoke each dependency script exactly once in macOS" unless
  gate_occurrences.fetch("macos") == 1 && contract_occurrences.fetch("macos") == 1
abort "Reusable Swift gate dependency scripts leaked into another job" unless
  gate_occurrences.reject { |job, _| job == "macos" }.values.all?(&:zero?) &&
    contract_occurrences.reject { |job, _| job == "macos" }.values.all?(&:zero?)
RUBY

for workflow in \
  docc.yml \
  generator.yml \
  kotlin.yml \
  lint.yml \
  oauth-server.yml \
  sync-lexicons.yml \
  ts-interop.yml; do
  if /usr/bin/grep -F "$GATE" "$ROOT/.github/workflows/$workflow" >/dev/null; then
    echo "dependency gate must not run from $workflow" >&2
    exit 1
  fi
  if /usr/bin/grep -F "$CONTRACT" "$ROOT/.github/workflows/$workflow" >/dev/null; then
    echo "dependency contract must not run from $workflow" >&2
    exit 1
  fi
done

echo "dependency workflow coupling contracts: PASS"
