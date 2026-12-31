#!/usr/bin/env bash

set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
WORKFLOW=$ROOT/.github/workflows/release.yml
SWIFT_WORKFLOW=$ROOT/.github/workflows/swift.yml
SWIFT_GATE_WORKFLOW=$ROOT/.github/workflows/_swift-gate.yml
DOCC_WORKFLOW=$ROOT/.github/workflows/docc.yml
ACTIVATE_RELEASE_TOOLCHAIN=$ROOT/Scripts/activate-release-toolchain.sh
VERIFY_GENERATOR_DETERMINISM=$ROOT/Scripts/verify-generator-determinism.sh
WORKFLOW_DIRECTORY=$ROOT/.github/workflows
ACTIONS_DIRECTORY=$ROOT/.github/actions

required_release_executables=(
  Scripts/activate-release-toolchain.sh
  Scripts/release-tool-identity.sh
  Scripts/bootstrap-generator-environment.sh
  Scripts/bootstrap-release-tools.sh
  Scripts/extract-documentation-examples.sh
  Scripts/install-generated-documentation.sh
  Scripts/regenerate-generated.sh
  Scripts/run-api-compatibility.sh
  Scripts/validate-documentation.sh
  Scripts/verify-generator-determinism.sh
  Scripts/verify-generator-environment.sh
  Scripts/verify-owned-warnings.sh
  Scripts/verify-release-workflow-topology.sh
  Scripts/tests/validate-dependency-requirements-contract.sh
  Scripts/tests/validate-dependency-requirements-gate-test.sh
  Scripts/tests/validate-documentation-contract.sh
  Scripts/tests/release-tool-identity-contract.sh
  Tests/ReleaseScripts/dependency-workflow-coupling-test.sh
  Tests/ReleaseScripts/install-generated-documentation-test.sh
  Tests/ReleaseScripts/owned-warning-gate-test.sh
  Tests/ReleaseScripts/release-documentation-gate-test.sh
  Tests/ReleaseScripts/release-tag-ancestry-gate-test.sh
  Tests/ReleaseScripts/workflow-topology-negative-test.sh
)

for relative in "${required_release_executables[@]}"; do
  path=$ROOT/$relative
  [[ -f $path ]] || {
    echo "required release executable is missing: $relative" >&2
    exit 1
  }
  [[ -x $path ]] || {
    echo "required release executable is not executable: $relative" >&2
    exit 1
  }
done

"$ROOT/Scripts/tests/release-tool-identity-contract.sh"

[[ -f $WORKFLOW ]] || {
  echo "release workflow is missing: $WORKFLOW" >&2
  exit 1
}
[[ -f $SWIFT_WORKFLOW ]] || {
  echo "Swift compatibility workflow is missing: $SWIFT_WORKFLOW" >&2
  exit 1
}
[[ -f $SWIFT_GATE_WORKFLOW ]] || {
  echo "Reusable Swift gate workflow is missing: $SWIFT_GATE_WORKFLOW" >&2
  exit 1
}
[[ -f $DOCC_WORKFLOW ]] || {
  echo "DocC workflow is missing: $DOCC_WORKFLOW" >&2
  exit 1
}
[[ -x /usr/bin/ruby ]] || {
  echo "/usr/bin/ruby is required to validate release workflow YAML" >&2
  exit 1
}

/usr/bin/ruby - "$WORKFLOW" "$SWIFT_WORKFLOW" "$SWIFT_GATE_WORKFLOW" "$DOCC_WORKFLOW" \
  "$WORKFLOW_DIRECTORY" "$ACTIONS_DIRECTORY" "$ACTIVATE_RELEASE_TOOLCHAIN" "$VERIFY_GENERATOR_DETERMINISM" "$ROOT" <<'RUBY'
require "psych"
require "digest"
require "json"

canonicalize = nil
canonicalize = lambda do |value|
  case value
  when Hash
    value.keys.sort.to_h { |key| [key, canonicalize.call(value.fetch(key))] }
  when Array
    value.map { |entry| canonicalize.call(entry) }
  else
    value
  end
end
semantic_fingerprint = lambda do |value|
  Digest::SHA256.hexdigest(JSON.generate(canonicalize.call(value)))
end

workflow_path = ARGV.fetch(0)
swift_workflow_path = ARGV.fetch(1)
swift_gate_path = ARGV.fetch(2)
docc_workflow_path = ARGV.fetch(3)
workflow_directory = ARGV.fetch(4)
actions_directory = ARGV.fetch(5)
activation_path = ARGV.fetch(6)
verify_generator_determinism_path = ARGV.fetch(7)
repo_root = ARGV.fetch(8)
source = File.binread(workflow_path)
swift_source = File.binread(swift_workflow_path)
swift_gate_source = File.binread(swift_gate_path)
docc_source = File.binread(docc_workflow_path)
activation_source = File.binread(activation_path)
verify_generator_determinism_source = File.binread(verify_generator_determinism_path)

def fail!(message)
  abort "release workflow topology: #{message}"
end

def reject_unsafe_yaml!(node)
  fail!("YAML anchors are forbidden") if node.respond_to?(:anchor) && node.anchor
  fail!("YAML explicit tags are forbidden") if node.respond_to?(:tag) && node.tag
  case node
  when Psych::Nodes::Alias
    fail!("YAML aliases are forbidden")
  when Psych::Nodes::Mapping
    seen = {}
    node.children.each_slice(2) do |key, value|
      fail!("mapping keys must be scalars") unless key.is_a?(Psych::Nodes::Scalar)
      reject_unsafe_yaml!(key)
      fail!("duplicate YAML key #{key.value.inspect}") if seen.key?(key.value)
      seen[key.value] = true
      reject_unsafe_yaml!(value)
    end
  when Psych::Nodes::Sequence
    node.children.each { |child| reject_unsafe_yaml!(child) }
  end
end

def parse_checked_yaml(source, label)
  stream = Psych.parse_stream(source)
  fail!("expected one #{label} YAML document") unless stream.children.length == 1
  document = stream.children.fetch(0)
  fail!("#{label} document is empty") unless document.root
  reject_unsafe_yaml!(document.root)
  loaded = Psych.safe_load(
    source,
    permitted_classes: [],
    permitted_symbols: [],
    aliases: false
  )
  fail!("#{label} root must be a mapping") unless loaded.is_a?(Hash)
  loaded
end

workflow = parse_checked_yaml(source, "workflow")
swift_workflow = parse_checked_yaml(swift_source, "Swift workflow")
swift_gate = parse_checked_yaml(swift_gate_source, "Reusable Swift gate workflow")
docc_workflow = parse_checked_yaml(docc_source, "DocC workflow")

workflow_control_fingerprints = {
  "release" => "5be733be27da40f892fc26a55054fd291ff622b83cd602a993c186496f3d3048",
  "Swift compatibility" => "e4711f638ae2267604fbc94477652c9e6aad1a318d1743ef29631311e3f16329",
  "Reusable Swift gate" => "ec002397616d67d80d56f78e16788cfcf7da1b4c4daaabbb1637b98aefc858cf",
}
[
  ["release", workflow],
  ["Swift compatibility", swift_workflow],
  ["Reusable Swift gate", swift_gate],
].each do |label, parsed_workflow|
  control_metadata = parsed_workflow.reject { |key, _| key == "jobs" }
  fail!("#{label} workflow control metadata must be exact") unless
    semantic_fingerprint.call(control_metadata) == workflow_control_fingerprints.fetch(label)
end

expected_action_pins = {
  "actions/checkout" => "3d3c42e5aac5ba805825da76410c181273ba90b1", # v7.0.1
  "actions/cache" => "55cc8345863c7cc4c66a329aec7e433d2d1c52a9", # v6.1.0
  "actions/setup-python" => "a26af69be951a213d495a4c3e4e4022e16d87065", # v5.6.0
  "actions/setup-java" => "d1374f8ac74474200d16ef8ecee22c7ae7a51880", # v6.3.0
  "actions/create-github-app-token" => "acaece7d8da19e4b5d04e168913c70a76932682e", # v3.5.0
  "gradle/actions/setup-gradle" => "e8fca55a592a1b6a1217db26eec54c8faaf5aceb", # v6.5.0
  "peter-evans/create-pull-request" => "197560e40247a4a511e4a792e6dbcfbcabd37b03", # v8.1.4
  "anthropics/claude-code-action" => "bbf0250c9672175517039bce8e01e0ec1dfc7b23", # v1.0.298
  "actions/upload-artifact" => "cf430e030ddbb5b0abf93d22962f4752f3646cd9", # v7.0.2
  "actions/download-artifact" => "9000827ccba6bdab643e8b6fd33ac0654aef8333", # v8.0.2
  "actions/deploy-pages" => "368f82528645a54fb793d4d04e342629a3f51346", # v5.0.1
  "github/codeql-action/upload-sarif" => "536ab0cf61cdc964bbc218ac93b5274e7c297b2c", # v4.39.7
  "Swatinem/rust-cache" => "d1527c8f67ef9af357290475d4af4b0fab8f12e0", # v2.9.3
  "gitleaks/gitleaks-action" => "e0c47f4f8be36e29cdc102c57e68cb5cbf0e8d1e", # v3.0.0
}
expected_local_composite_actions = ["./.github/actions/setup-generator-tools"]
expected_local_reusable_workflows = ["./.github/workflows/_swift-gate.yml"]

action_paths = Dir.glob(File.join(actions_directory, "*", "action.yml")).sort
fail!("composite action inventory differs from [\"setup-generator-tools\"]") unless
  action_paths.map { |path| File.basename(File.dirname(path)) } == ["setup-generator-tools"]
action_paths.each do |path|
  action_name = File.basename(File.dirname(path))
  action_doc = parse_checked_yaml(File.binread(path), "composite action #{action_name}")
  steps = action_doc.dig("runs", "steps")
  fail!("composite action #{action_name} steps must be an array") unless steps.is_a?(Array)
  steps.each do |step|
    next unless step.is_a?(Hash) && step["uses"].is_a?(String)
    action, revision = step["uses"].split("@", 2)
    expected_revision = expected_action_pins[action]
    fail!("composite action #{action_name} uses an unreviewed action #{action.inspect}") unless expected_revision
    fail!("composite action #{action_name} action #{action} is not pinned to the reviewed commit") unless
      revision == expected_revision
  end
end

loaded_workflows = {}
workflow_paths = Dir.glob([
  File.join(workflow_directory, "*.yml"),
  File.join(workflow_directory, "*.yaml"),
]).sort
expected_workflow_inventory = [
  "_swift-gate.yml",
  "claude-code-review.yml",
  "claude.yml",
  "docc.yml",
  "docs-pages.yml",
  "generator.yml",
  "kotlin-release.yml",
  "kotlin.yml",
  "lint.yml",
  "live-network.yml",
  "oauth-server.yml",
  "release.yml",
  "rust.yml",
  "secret-scan.yml",
  "supply-chain-guardrails.yml",
  "swift-generator.yml",
  "swift.yml",
  "sync-lexicons.yml",
  "ts-interop.yml",
]
claude_workflow_inventory = ["claude-code-review.yml", "claude.yml"]
actual_workflow_inventory = workflow_paths.map { |path| File.basename(path) }
fail!("workflow inventory differs from #{expected_workflow_inventory.inspect}") unless
  actual_workflow_inventory == expected_workflow_inventory

workflow_paths.each do |path|
  label = File.basename(path)
  body = File.binread(path)
  parsed = Psych.parse_stream(body)
  fail!("#{label} must contain exactly one YAML document") unless parsed.children.length == 1
  root = parsed.children.fetch(0).root
  fail!("#{label} workflow document is empty") unless root
  reject_unsafe_yaml!(root)
  loaded = Psych.safe_load(body, permitted_classes: [], permitted_symbols: [], aliases: false)
  fail!("#{label} workflow root must be a mapping") unless loaded.is_a?(Hash)
  loaded_workflows[label] = loaded

  jobs_for_security = loaded["jobs"]
  fail!("#{label} jobs must be a mapping") unless jobs_for_security.is_a?(Hash)
  jobs_for_security.each do |job_name, job|
    # The Pages deploy job holds write scopes, the secret-scan gitleaks job
    # holds read-only pull-requests scope, and the supply-chain-guardrails
    # upload-sarif job holds security-events: write; exact shapes are checked below.
    pages_deploy_job = label == "docs-pages.yml" && job_name == "deploy"
    secret_scan_job = label == "secret-scan.yml" && job_name == "gitleaks"
    sarif_upload_job = label == "supply-chain-guardrails.yml" && job_name == "upload-sarif"
    fail!("#{label} #{job_name} must not declare job-level permissions") if
      job.key?("permissions") && !claude_workflow_inventory.include?(label) && !pages_deploy_job && !secret_scan_job && !sarif_upload_job
    if job.key?("uses")
      fail!("#{label} #{job_name} uses an unreviewed reusable workflow #{job['uses'].inspect}") unless
        expected_local_reusable_workflows.include?(job["uses"])
      fail!("#{label} #{job_name} reusable workflow caller must not define steps") if job.key?("steps")
      next
    end
    timeout_minutes = job["timeout-minutes"]
    fail!("#{label} #{job_name} must declare a positive integer timeout-minutes") unless
      timeout_minutes.is_a?(Integer) && timeout_minutes > 0
    steps = job["steps"]
    fail!("#{label} #{job_name} steps must be an array") unless steps.is_a?(Array)
    steps.each do |step|
      next unless step.is_a?(Hash) && step["uses"].is_a?(String)
      if step["uses"].start_with?("./")
        fail!("#{label} uses an unreviewed local action #{step['uses'].inspect}") unless
          expected_local_composite_actions.include?(step["uses"])
        next
      end

      action, revision = step["uses"].split("@", 2)
      expected_revision = expected_action_pins[action]
      fail!("#{label} uses an unreviewed action #{action.inspect}") unless expected_revision
      fail!("#{label} action #{action} is not pinned to the reviewed commit") unless
        revision == expected_revision
      if action == "actions/checkout"
        checkout_with = step["with"]
        fail!("#{label} #{job_name} checkout must define with") unless checkout_with.is_a?(Hash)
        fail!("#{label} #{job_name} checkout must disable persisted credentials") unless
          checkout_with["persist-credentials"] == false
      end
    end
  end
end

read_only_permissions = {"contents" => "read"}
[
  "_swift-gate.yml",
  "docc.yml",
  "docs-pages.yml",
  "generator.yml",
  "kotlin-release.yml",
  "kotlin.yml",
  "lint.yml",
  "live-network.yml",
  "oauth-server.yml",
  "release.yml",
  "rust.yml",
  "supply-chain-guardrails.yml",
  "swift-generator.yml",
  "swift.yml",
  "ts-interop.yml",
].each do |label|
  fail!("#{label} must use read-only default permissions") unless
    loaded_workflows.fetch(label)["permissions"] == read_only_permissions
end

secret_scan_workflow = loaded_workflows.fetch("secret-scan.yml")
fail!("secret-scan.yml must deny permissions by default") unless
  secret_scan_workflow["permissions"] == {}
fail!("secret-scan.yml must define exactly the gitleaks job") unless
  secret_scan_workflow.fetch("jobs").keys == ["gitleaks"]
secret_scan_job = secret_scan_workflow.fetch("jobs").fetch("gitleaks")
fail!("secret-scan.yml gitleaks job must hold only contents: read and pull-requests: read") unless
  secret_scan_job["permissions"] == {"contents" => "read", "pull-requests" => "read"}

supply_chain_workflow = loaded_workflows.fetch("supply-chain-guardrails.yml")
supply_chain_sarif_job = supply_chain_workflow.fetch("jobs").fetch("upload-sarif")
fail!("supply-chain-guardrails.yml upload-sarif job must hold only contents: read and security-events: write") unless
  supply_chain_sarif_job["permissions"] == {"contents" => "read", "security-events" => "write"}

# docs-pages.yml deploys the DocC site. It may run only for pushes to main or
# by hand, never for a pull request, and only its deploy job, whose sole step is
# the pinned deploy-pages action, holds the Pages and OIDC scopes.
pages_workflow = loaded_workflows.fetch("docs-pages.yml")
fail!("docs-pages.yml top-level topology must be exact") unless
  pages_workflow.keys == ["name", "on", "permissions", "concurrency", "jobs"]
fail!("docs-pages.yml must run only for pushes to main and by hand") unless
  pages_workflow["on"] == {
    "push" => {
      "branches" => ["main"],
      "paths" => ["Sources/**", "Package.swift", "docs/**", ".github/workflows/docs-pages.yml"],
    },
    "workflow_dispatch" => nil,
  }
pages_jobs = pages_workflow["jobs"]
fail!("docs-pages.yml jobs must be build-site and deploy") unless
  pages_jobs.keys == ["build-site", "deploy"]
fail!("docs-pages.yml build-site must inherit read-only permissions") if
  pages_jobs.fetch("build-site").key?("permissions")
pages_deploy = pages_jobs.fetch("deploy")
fail!("docs-pages.yml deploy job topology must be exact") unless
  pages_deploy.keys == ["name", "needs", "timeout-minutes", "runs-on", "permissions", "environment", "steps"] &&
    pages_deploy["needs"] == "build-site" &&
    pages_deploy["runs-on"] == "ubuntu-24.04"
fail!("docs-pages.yml deploy job must hold only pages: write and id-token: write") unless
  pages_deploy["permissions"] == {"pages" => "write", "id-token" => "write"}
fail!("docs-pages.yml deploy job must use the github-pages environment") unless
  pages_deploy.dig("environment", "name") == "github-pages"
pages_deploy_steps = pages_deploy["steps"]
fail!("docs-pages.yml deploy job must run only the pinned deploy-pages action") unless
  pages_deploy_steps.length == 1 &&
    pages_deploy_steps[0].keys.sort == ["id", "uses"] &&
    pages_deploy_steps[0]["uses"].start_with?("actions/deploy-pages@")

expected_claude_permissions = {
  "contents" => "read",
  "pull-requests" => "read",
  "issues" => "read",
  "id-token" => "write",
}
claude_review_workflow = loaded_workflows.fetch("claude-code-review.yml")
fail!("claude-code-review.yml top-level topology must be exact") unless
  claude_review_workflow.keys == ["name", "on", "permissions", "concurrency", "jobs"] &&
    claude_review_workflow["name"] == "Claude Code Review"
expected_claude_review_triggers = {
  "pull_request" => {
    "types" => ["opened", "synchronize", "ready_for_review", "reopened"],
  },
}
fail!("claude-code-review.yml triggers must be exact") unless
  claude_review_workflow["on"] == expected_claude_review_triggers
fail!("claude-code-review.yml must deny permissions by default") unless
  claude_review_workflow["permissions"] == {}
fail!("claude-code-review.yml must define exactly the reviewed job") unless
  claude_review_workflow.fetch("jobs").keys == ["claude-review"]
claude_review_job = claude_review_workflow.fetch("jobs").fetch("claude-review")
fail!("claude-code-review.yml job topology must be exact") unless
  claude_review_job.keys == ["if", "continue-on-error", "timeout-minutes", "runs-on", "permissions", "steps"]
fail!("claude-code-review.yml job condition must be exact") unless
  claude_review_job["if"] == [
    "github.event.pull_request.head.repo.full_name == github.repository &&",
    "!github.event.pull_request.draft &&",
    "github.event.pull_request.user.type != 'Bot' &&",
    "!endsWith(github.actor, '[bot]')",
  ].join(" ")
fail!("claude-code-review.yml job must be non-blocking") unless
  claude_review_job["continue-on-error"] == true
fail!("claude-code-review.yml runner must be exact") unless
  claude_review_job["runs-on"] == "ubuntu-24.04"
fail!("claude-code-review.yml must use the exact reviewed job permissions") unless
  claude_review_job["permissions"] == expected_claude_permissions
expected_checkout_step = {
  "name" => "Checkout repository",
  "uses" => "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1",
  "with" => {"fetch-depth" => 1, "persist-credentials" => false},
}
claude_review_steps = claude_review_job.fetch("steps")
fail!("claude-code-review.yml step inventory must be exact") unless
  claude_review_steps.length == 2 &&
    claude_review_steps.fetch(0) == expected_checkout_step &&
    claude_review_steps.fetch(1).keys == ["name", "id", "uses", "with"] &&
    claude_review_steps.fetch(1).slice("name", "id", "uses") == {
      "name" => "Run Claude Code Review",
      "id" => "claude-review",
      "uses" => "anthropics/claude-code-action@bbf0250c9672175517039bce8e01e0ec1dfc7b23",
    }
expected_claude_review_inputs = {
  "claude_code_oauth_token" => "${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}",
  "prompt" => "Review this pull request for correctness and security. Report actionable findings with severity and file/line evidence.",
  "claude_args" => [
    "--permission-mode default",
    '--allowedTools "Read,Glob,Grep"',
  ].join("\n") + "\n",
}
fail!("claude-code-review.yml action inputs must be the exact reviewed allowlist") unless
  claude_review_steps.fetch(1)["with"] == expected_claude_review_inputs

expected_interactive_claude_permissions = expected_claude_permissions.merge("actions" => "read")
interactive_claude_workflow = loaded_workflows.fetch("claude.yml")
fail!("claude.yml top-level topology must be exact") unless
  interactive_claude_workflow.keys == ["name", "on", "permissions", "jobs"] &&
    interactive_claude_workflow["name"] == "Claude Code"
expected_interactive_claude_triggers = {
  "issue_comment" => {"types" => ["created"]},
  "pull_request_review_comment" => {"types" => ["created"]},
  "issues" => {"types" => ["opened", "assigned"]},
  "pull_request_review" => {"types" => ["submitted"]},
}
fail!("claude.yml triggers must be exact") unless
  interactive_claude_workflow["on"] == expected_interactive_claude_triggers
fail!("claude.yml must deny permissions by default") unless
  interactive_claude_workflow["permissions"] == {}
fail!("claude.yml must define exactly the reviewed job") unless
  interactive_claude_workflow.fetch("jobs").keys == ["claude"]
interactive_claude_job = interactive_claude_workflow.fetch("jobs").fetch("claude")
fail!("claude.yml job topology must be exact") unless
  interactive_claude_job.keys == ["if", "timeout-minutes", "runs-on", "permissions", "steps"]
expected_interactive_condition = [
  "(github.event_name == 'issue_comment' &&",
  "  contains(github.event.comment.body, '@claude') &&",
  "  contains(fromJSON('[\"OWNER\",\"MEMBER\",\"COLLABORATOR\"]'), github.event.comment.author_association)) ||",
  "(github.event_name == 'pull_request_review_comment' &&",
  "  contains(github.event.comment.body, '@claude') &&",
  "  contains(fromJSON('[\"OWNER\",\"MEMBER\",\"COLLABORATOR\"]'), github.event.comment.author_association)) ||",
  "(github.event_name == 'pull_request_review' &&",
  "  contains(github.event.review.body, '@claude') &&",
  "  contains(fromJSON('[\"OWNER\",\"MEMBER\",\"COLLABORATOR\"]'), github.event.review.author_association)) ||",
  "(github.event_name == 'issues' &&",
  "  (contains(github.event.issue.body, '@claude') || contains(github.event.issue.title, '@claude')) &&",
  "  contains(fromJSON('[\"OWNER\",\"MEMBER\",\"COLLABORATOR\"]'), github.event.issue.author_association))",
].join("\n") + "\n"
fail!("claude.yml job condition must be exact") unless
  interactive_claude_job["if"] == expected_interactive_condition
fail!("claude.yml runner must be exact") unless
  interactive_claude_job["runs-on"] == "ubuntu-24.04"
fail!("claude.yml must use the exact reviewed job permissions") unless
  interactive_claude_job["permissions"] == expected_interactive_claude_permissions
interactive_claude_steps = interactive_claude_job.fetch("steps")
fail!("claude.yml step inventory must be exact") unless
  interactive_claude_steps.length == 2 &&
    interactive_claude_steps.fetch(0) == expected_checkout_step &&
    interactive_claude_steps.fetch(1).keys == ["name", "id", "uses", "with"] &&
    interactive_claude_steps.fetch(1).slice("name", "id", "uses") == {
      "name" => "Run Claude Code",
      "id" => "claude",
      "uses" => "anthropics/claude-code-action@bbf0250c9672175517039bce8e01e0ec1dfc7b23",
    }
expected_interactive_claude_inputs = {
  "claude_code_oauth_token" => "${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}",
  "additional_permissions" => "actions: read\n",
  "claude_args" => [
    "--permission-mode default",
    '--allowedTools "Read,Glob,Grep"',
  ].join("\n") + "\n",
}
fail!("claude.yml action inputs must be the exact reviewed allowlist") unless
  interactive_claude_steps.fetch(1)["with"] == expected_interactive_claude_inputs

expected_sync_permissions = {"contents" => "write", "pull-requests" => "write"}
sync_workflow = loaded_workflows.fetch("sync-lexicons.yml")
fail!("sync-lexicons.yml permissions must be the exact PR-writing set") unless
  sync_workflow["permissions"] == expected_sync_permissions
fail!("sync-lexicons.yml must serialize runs with a top-level concurrency group") unless
  sync_workflow["concurrency"] == {"group" => "sync-lexicons", "cancel-in-progress" => false}
sync_events = sync_workflow["on"]
expected_sync_events = ["schedule", "workflow_dispatch"]
fail!("sync workflow events must be exactly schedule and workflow_dispatch") unless
  sync_events.is_a?(Hash) && sync_events.keys == expected_sync_events
fail!("sync workflow schedule must remain the reviewed weekly cron") unless
  sync_events["schedule"] == [{"cron" => "17 6 * * 1"}]
sync_steps = sync_workflow.fetch("jobs").fetch("sync").fetch("steps")
app_creds_steps = sync_steps.select do |step|
  step.is_a?(Hash) && step["id"] == "app-creds"
end
fail!("sync workflow must have exactly one app-creds probe step") unless app_creds_steps.length == 1
app_creds_step = app_creds_steps.fetch(0)
app_token_steps = sync_steps.select do |step|
  step.is_a?(Hash) && step["uses"].to_s.start_with?("actions/create-github-app-token@")
end
fail!("sync workflow must have exactly one create-github-app-token action") unless app_token_steps.length == 1
app_token_step = app_token_steps.fetch(0)
create_pr_steps = sync_steps.select do |step|
  step.is_a?(Hash) && step["uses"].to_s.start_with?("peter-evans/create-pull-request@")
end
fail!("sync workflow must have exactly one create-pull-request action") unless create_pr_steps.length == 1
create_pr_step = create_pr_steps.fetch(0)
fail!("sync workflow app-creds probe must immediately precede create-github-app-token") unless
  sync_steps.index(app_creds_step) + 1 == sync_steps.index(app_token_step)
fail!("sync workflow GitHub App token step must be guarded by app-creds and immediately precede create-pull-request") unless
  sync_steps.index(app_token_step) + 1 == sync_steps.index(create_pr_step) &&
    app_token_step["id"] == "app-token" &&
    app_token_step["if"] == "${{ steps.app-creds.outputs.has_app_creds == 'true' }}"
fail!("create-pull-request token must use the minted GitHub App token with github.token fallback") unless
  create_pr_step.fetch("with", {})["token"] == "${{ steps.app-token.outputs.token || github.token }}"
fail!("sync-lexicons.yml must include rust/petrel-lexicon-fixture/src/generated/** in add-paths") unless
  create_pr_step.fetch("with", {})["add-paths"].to_s.include?("rust/petrel-lexicon-fixture/src/generated/**")
sync_steps.each do |step|
  next if step.equal?(create_pr_step)
  fail!("sync token must not be exposed before create-pull-request") if
    step.to_s.include?("${{ github.token }}") || step.to_s.include?("steps.app-token.outputs.token")
end

fail!("Kotlin workflow runner must be ubuntu-24.04") unless
  loaded_workflows.fetch("kotlin.yml").dig("jobs", "build", "runs-on") == "ubuntu-24.04"
fail!("lint swiftformat runner must be ubuntu-24.04") unless
  loaded_workflows.fetch("lint.yml").dig("jobs", "swiftformat", "runs-on") == "ubuntu-24.04"
fail!("lint hygiene runner must be ubuntu-24.04") unless
  loaded_workflows.fetch("lint.yml").dig("jobs", "hygiene", "runs-on") == "ubuntu-24.04"

expected_permissions = {"contents" => "read"}
fail!("workflow permissions must be contents: read") unless workflow["permissions"] == expected_permissions
fail!("Swift workflow permissions must be contents: read") unless swift_workflow["permissions"] == expected_permissions
fail!("Reusable Swift gate permissions must be contents: read") unless swift_gate["permissions"] == expected_permissions
fail!("DocC default permissions must be contents: read") unless docc_workflow["permissions"] == expected_permissions
fail!("expected release version must derive from the tag") unless
  workflow.dig("env", "EXPECTED_RELEASE_VERSION") == "${{ github.ref_name }}"
fail!("release workflow must trigger only on SemVer tags and workflow_dispatch") unless
  workflow["on"] == {"push" => {"tags" => ["*.*.*"]}, "workflow_dispatch" => nil}

jobs = workflow["jobs"]
fail!("jobs must be a mapping") unless jobs.is_a?(Hash)
expected_jobs = ["swift-gate", "release-checks", "generator-gate", "tagged-clean-consumer"]
fail!("job IDs or order differ from #{expected_jobs.inspect}") unless jobs.keys == expected_jobs

release_swift_gate = jobs.fetch("swift-gate")
release_checks = jobs.fetch("release-checks")
generator_gate = jobs.fetch("generator-gate")
tagged = jobs.fetch("tagged-clean-consumer")
fail!("release swift-gate must not declare needs") if release_swift_gate.key?("needs")
fail!("release-checks must not declare needs") if release_checks.key?("needs")
fail!("generator-gate must not declare needs") if generator_gate.key?("needs")
fail!("release swift-gate must call _swift-gate.yml in full tag mode") unless
  release_swift_gate == {
    "uses" => "./.github/workflows/_swift-gate.yml",
    "with" => {
      "dependency-gate-mode" => "tag",
      "macos-lane-set" => "full",
    },
  }
fail!("tagged-clean-consumer needs must be [swift-gate, release-checks, generator-gate]") unless
  tagged["needs"] == ["swift-gate", "release-checks", "generator-gate"]

fail!("release-checks timeout-minutes must be at least 60") unless
  release_checks["timeout-minutes"].is_a?(Integer) && release_checks["timeout-minutes"] >= 60

generator_workflow = loaded_workflows.fetch("generator.yml")
generator_regen_diff = generator_workflow.fetch("jobs").fetch("regen-diff")
generator_regen_timeout = generator_regen_diff["timeout-minutes"]
generator_gate_timeout = generator_gate["timeout-minutes"]
fail!("generator-gate timeout-minutes must be at least 75") unless
  generator_gate_timeout.is_a?(Integer) && generator_gate_timeout >= 75
fail!("generator-gate timeout-minutes must be at least generator.yml regen-diff timeout-minutes (#{generator_regen_timeout})") unless
  generator_gate_timeout >= generator_regen_timeout
expected_if = "${{ startsWith(github.ref, 'refs/tags/') }}"
fail!("tagged-clean-consumer has the wrong condition") unless tagged["if"] == expected_if

tagged_steps = tagged.fetch("steps")
fail!("tagged-clean-consumer must remain isolated from any cache action") if
  tagged_steps.any? { |step| step.is_a?(Hash) && step["uses"].to_s.start_with?("actions/cache@") }
tag_guard = tagged_steps.fetch(1)
fail!("tag guard must be the first step after checkout") unless tag_guard["name"] == "Validate exact release tag"
tag_guard_run = tag_guard["run"]
fail!("tag guard run body is missing") unless tag_guard_run.is_a?(String)
[
  "GITHUB_REF_NAME",
  "EXPECTED_RELEASE_VERSION",
  "CANDIDATE_COMMIT",
  "rev-parse HEAD",
  "rev-parse \"$GITHUB_REF_NAME^{commit}\"",
  "/usr/bin/git show-ref --verify --quiet refs/remotes/origin/main",
  "/usr/bin/git merge-base --is-ancestor \"$CANDIDATE_COMMIT\" refs/remotes/origin/main",
].each do |required|
  fail!("tag guard is missing #{required.inspect}") unless tag_guard_run.include?(required)
end

expected_checkout = "actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1"

[
  ["release-checks", release_checks],
  ["generator-gate", generator_gate],
  ["tagged-clean-consumer", tagged],
].each do |job_name, job|
  steps = job["steps"]
  fail!("#{job_name} steps must be an array") unless steps.is_a?(Array)
  checkouts = steps.select do |step|
    step.is_a?(Hash) && step["uses"].is_a?(String) && step["uses"].start_with?("actions/checkout@")
  end
  fail!("#{job_name} must have exactly one checkout action") unless checkouts.length == 1
  fail!("#{job_name} checkout is not pinned to reviewed checkout v4.3.1") unless checkouts.fetch(0)["uses"] == expected_checkout
  checkout_with = checkouts.fetch(0)["with"]
  fail!("#{job_name} checkout must define with.fetch-depth") unless checkout_with.is_a?(Hash)
  fail!("#{job_name} checkout fetch-depth must stringify to 0") unless checkout_with["fetch-depth"].to_s == "0"
  fail!("#{job_name} checkout must disable persisted credentials") unless checkout_with["persist-credentials"] == false
end

release_checks_steps = release_checks.fetch("steps")
release_checks_run_source = release_checks_steps.map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
[
  "Scripts/verify-release-workflow-topology.sh",
  "Tests/ReleaseScripts/workflow-topology-negative-test.sh",
  "Tests/ReleaseScripts/owned-warning-gate-test.sh",
  "Tests/ReleaseScripts/install-generated-documentation-test.sh",
  "Tests/ReleaseScripts/dependency-workflow-coupling-test.sh",
  "Scripts/tests/validate-documentation-contract.sh",
  "Tests/ReleaseScripts/release-documentation-gate-test.sh",
  "Tests/ReleaseScripts/release-tag-ancestry-gate-test.sh",
  "Scripts/validate-documentation.sh",
].each do |required|
  fail!("release-checks does not execute #{required.inspect}") unless release_checks_run_source.include?(required)
end

fail!("generator-gate must run on xcode-27") unless generator_gate["runs-on"] == "xcode-27"
generator_gate_steps = generator_gate.fetch("steps")
fail!("generator-gate must use ./.github/actions/setup-generator-tools") unless
  generator_gate_steps.any? { |step| step.is_a?(Hash) && step["uses"] == "./.github/actions/setup-generator-tools" }
generator_gate_run_source = generator_gate_steps.map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
fail!("generator-gate must execute Scripts/verify-generator-determinism.sh") unless
  generator_gate_run_source.include?("Scripts/verify-generator-determinism.sh")

expected_opt_in_pr_if = "${{ github.event_name != 'pull_request' || contains(github.event.pull_request.labels.*.name, 'run-ci') }}"

generator_events = generator_workflow["on"]
fail!("generator.yml events must be a mapping") unless generator_events.is_a?(Hash)
expected_generator_events = ["push", "pull_request", "merge_group", "workflow_dispatch"]
fail!("generator.yml events or order differ from #{expected_generator_events.inspect}") unless
  generator_events.keys == expected_generator_events
fail!("generator.yml push trigger must target only main") unless
  generator_events.dig("push", "branches") == ["main"]
fail!("generator.yml pull_request trigger must require labeled activity") unless
  generator_events.dig("pull_request", "types") == ["labeled"]
fail!("generator.yml merge_group trigger must not restrict activity types") unless
  generator_events["merge_group"].nil?
fail!("generator.yml workflow_dispatch trigger must not define unexpected config") unless
  generator_events["workflow_dispatch"].nil?
fail!("generator.yml regen-diff must require opt-in run-ci label on pull_request") unless
  generator_regen_diff["if"] == expected_opt_in_pr_if

generator_regen_run_source = generator_regen_diff.fetch("steps").map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
fail!("generator.yml regen-diff must execute Scripts/verify-generator-determinism.sh") unless
  generator_regen_run_source.include?("Scripts/verify-generator-determinism.sh")

generator_push_paths = generator_workflow.dig("on", "push", "paths")
generator_pr_paths = generator_workflow.dig("on", "pull_request", "paths")
fail!("generator.yml push.paths must be a non-empty array of strings") unless
  generator_push_paths.is_a?(Array) && !generator_push_paths.empty? && generator_push_paths.all? { |entry| entry.is_a?(String) }
fail!("generator.yml pull_request.paths must be a non-empty array of strings") unless
  generator_pr_paths.is_a?(Array) && !generator_pr_paths.empty? && generator_pr_paths.all? { |entry| entry.is_a?(String) }
fail!("generator.yml push.paths and pull_request.paths must be identical") unless
  generator_push_paths == generator_pr_paths
fail!("generator.yml paths must not contain duplicate entries") unless
  generator_push_paths.uniq == generator_push_paths

forbidden_generator_paths = [
  "kotlin/**",
  "lexicons/**",
  "rust/**",
  "rust/petrel-api/**",
  "rust/petrel-lexicon/**",
  "rust/petrel-ozone/**",
  "rust/petrel-groups/**",
  "rust/petrel-lexicon-fixture/**",
]
forbidden_generator_paths.each do |forbidden|
  fail!("generator.yml must not watch broad or nonexistent path #{forbidden.inspect}") if
    generator_push_paths.include?(forbidden) || generator_pr_paths.include?(forbidden)
end

path_covers_file = lambda do |paths, file_path|
  paths.include?(file_path) || paths.any? do |pattern|
    pattern.end_with?("/**") && file_path.start_with?(pattern.delete_suffix("**"))
  end
end
path_covers_directory = lambda do |paths, dir_path|
  normalized = dir_path.chomp("/")
  paths.include?("#{normalized}/**") || paths.any? do |pattern|
    pattern.end_with?("/**") && "#{normalized}/".start_with?(pattern.delete_suffix("**"))
  end
end

generator_manifests = [
  "generator/manifests/petrel-core.json",
  "generator/manifests/petrel-ozone.json",
  "generator/manifests/petrel-groups.json",
  "generator/manifests/petrel-groups-internal.json",
  "Tests/LexiconFixture/lexgen.json",
]
derived_output_globs = []
derived_input_dirs = []
generator_manifests.each do |manifest_relative|
  manifest_abs = File.join(repo_root, manifest_relative)
  fail!("generator manifest is missing: #{manifest_relative}") unless File.file?(manifest_abs)
  manifest = JSON.parse(File.binread(manifest_abs))
  fail!("generator manifest must be a JSON object: #{manifest_relative}") unless manifest.is_a?(Hash)
  fail!("generator.yml must cover manifest #{manifest_relative.inspect}") unless
    path_covers_file.call(generator_push_paths, manifest_relative)

  lexicons = manifest["lexicons"]
  if lexicons.is_a?(Hash)
    [lexicons["emit"], lexicons["reference"]].each do |entries|
      next unless entries.is_a?(Array)
      entries.each do |entry|
        next unless entry.is_a?(String) && !entry.empty? && !entry.include?(":")
        derived_input_dirs << entry.chomp("/")
      end
    end
  end

  [
    manifest.dig("swift", "output"),
    manifest.dig("swift", "lexicon_documents", "output"),
    manifest.dig("kotlin", "output"),
    manifest.dig("rust", "output"),
    manifest.dig("rust", "lexicon_documents", "output"),
  ].each do |output_dir|
    next unless output_dir.is_a?(String) && !output_dir.empty?
    derived_output_globs << "#{output_dir.chomp('/')}/**"
  end
end

derived_input_dirs.uniq.each do |input_dir|
  fail!("generator.yml must cover manifest lexicon input #{input_dir.inspect}") unless
    path_covers_directory.call(generator_push_paths, input_dir)
end

derived_output_globs.uniq.each do |output_glob|
  fail!("generator.yml must include manifest-derived generated output #{output_glob.inspect}") unless
    generator_push_paths.include?(output_glob)
end

required_generator_support_paths = [
  "generator/**",
  "SwiftGenerator/**",
  "run.py",
  "Scripts/regenerate-generated.sh",
  "Scripts/verify-generator-determinism.sh",
  "Scripts/activate-release-toolchain.sh",
  "Scripts/bootstrap-generator-environment.sh",
  "Scripts/verify-generator-environment.sh",
  "Scripts/bootstrap-release-tools.sh",
  ".github/actions/setup-generator-tools/**",
  ".github/workflows/generator.yml",
  "Mintfile",
  ".swiftformat",
]
required_generator_support_paths.each do |support_path|
  fail!("generator.yml must include generator support path #{support_path.inspect}") unless
    generator_push_paths.include?(support_path)
end

# Each projection must reject both changed tracked files and new untracked files.
[
  "Sources/Petrel/Generated Sources/PetrelLexicon/Generated Sources/PetrelOzone/Generated Sources/PetrelGroups/Generated Sources/PetrelGroupsInternal/Generated Tests/LexiconFixture/Generated",
  "rust/petrel-api/src/generated rust/petrel-lexicon/src/generated rust/petrel-ozone/src/generated rust/petrel-groups/src/generated rust/petrel-lexicon-fixture/src/generated",
].each do |paths|
  ["git diff --exit-code --", "git status --porcelain --untracked-files=all --"].each do |command|
    fail!("verify-generator-determinism.sh must guard generated paths with #{command}: #{paths}") unless
      verify_generator_determinism_source.include?("#{command} #{paths}")
  end
end

[
  "--manifest generator/manifests/petrel-core.json --model-only",
  "--manifest generator/manifests/petrel-ozone.json --model-only",
  "--manifest generator/manifests/petrel-groups.json --model-only",
  "--manifest generator/manifests/petrel-groups-internal.json --model-only",
  "--manifest Tests/LexiconFixture/lexgen.json --model-only",
  "--manifest generator/manifests/petrel-core.json --language kotlin --check",
  "--manifest generator/manifests/petrel-ozone.json --language kotlin --check",
  "--manifest generator/manifests/petrel-groups.json --language kotlin --check",
  "--manifest generator/manifests/petrel-groups-internal.json --language kotlin --check",
].each do |required|
  fail!("verify-generator-determinism.sh must include #{required.inspect}") unless
    verify_generator_determinism_source.include?(required)
end

api_compatibility_steps = release_checks_steps.select do |step|
  step.is_a?(Hash) && step["name"] == "Diagnose API compatibility against exact 0.1.0"
end
expected_api_compatibility_step = {
  "name" => "Diagnose API compatibility against exact 0.1.0",
  "shell" => "bash",
  "run" => "Scripts/run-api-compatibility.sh --current-git-checkout --breakage-allowlist-path api-breakage-allowlist.txt",
}
fail!("release API compatibility must run exactly once in release-checks") unless
  api_compatibility_steps == [expected_api_compatibility_step]

swift_jobs = swift_workflow["jobs"]
fail!("Swift workflow jobs must be a mapping") unless swift_jobs.is_a?(Hash)
fail!("Swift workflow must call _swift-gate.yml in pull_request mode") unless
  swift_jobs == {
    "swift-gate" => {
      "if" => expected_opt_in_pr_if,
      "uses" => "./.github/workflows/_swift-gate.yml",
      "with" => {
        "dependency-gate-mode" => "pull_request",
        "macos-lane-set" => "${{ github.event_name == 'pull_request' && 'pr' || 'full' }}",
      },
    },
  }

gate_jobs = swift_gate["jobs"]
fail!("Reusable Swift gate jobs must be [macos, linux]") unless
  gate_jobs.is_a?(Hash) && gate_jobs.keys == ["macos", "linux"]
macos = gate_jobs.fetch("macos")
linux = gate_jobs.fetch("linux")

gate_checkouts = gate_jobs.flat_map do |job_name, job|
  steps = job["steps"]
  fail!("Reusable Swift gate #{job_name} steps must be an array") unless steps.is_a?(Array)
  steps.select do |step|
    step.is_a?(Hash) && step["uses"].is_a?(String) && step["uses"].start_with?("actions/checkout@")
  end
end
fail!("Reusable Swift gate must have exactly two checkout actions") unless gate_checkouts.length == 2
gate_checkouts.each do |checkout|
  fail!("Reusable Swift gate checkout is not pinned to reviewed checkout v4.3.1") unless checkout["uses"] == expected_checkout
  checkout_with = checkout["with"]
  fail!("Reusable Swift gate checkout must define with") unless checkout_with.is_a?(Hash)
  fail!("Reusable Swift gate checkout fetch-depth must stringify to 0") unless checkout_with["fetch-depth"].to_s == "0"
  fail!("Reusable Swift gate checkout must disable persisted credentials") unless checkout_with["persist-credentials"] == false
end

dependency_gate = "Scripts/tests/validate-dependency-requirements-gate-test.sh"
dependency_contract = "Scripts/tests/validate-dependency-requirements-contract.sh"
expected_dependency_condition = "${{ (inputs.dependency-gate-mode == 'tag' && startsWith(github.ref, 'refs/tags/')) || (inputs.dependency-gate-mode == 'pull_request' && github.event_name == 'pull_request') }}"
gate_macos_steps = macos.fetch("steps")
activation_index = gate_macos_steps.index do |step|
  step["name"] == "Select and verify stable Xcode"
end
fail!("Reusable Swift gate stable Xcode activation step is missing") unless activation_index
dependency_step = gate_macos_steps.fetch(activation_index + 1)
fail!("Reusable Swift gate dependency gate must immediately follow Xcode activation") unless
  dependency_step["name"] == "Validate bounded dependency requirements"
fail!("Reusable Swift gate dependency gate has the wrong event condition") unless
  dependency_step["if"] == expected_dependency_condition
expected_dependency_run = [
  "set -euo pipefail",
  "/bin/test -x /usr/bin/python3",
  dependency_gate,
  dependency_contract,
].join("\n") + "\n"
fail!("Reusable Swift gate dependency gate has the wrong fail-closed run body") unless
  dependency_step["shell"] == "bash" && dependency_step["run"] == expected_dependency_run

gate_occurrences = gate_jobs.transform_values do |job|
  job.fetch("steps").sum do |step|
    step.is_a?(Hash) ? step.fetch("run", "").scan(dependency_gate).length : 0
  end
end
contract_occurrences = gate_jobs.transform_values do |job|
  job.fetch("steps").sum do |step|
    step.is_a?(Hash) ? step.fetch("run", "").scan(dependency_contract).length : 0
  end
end
fail!("Reusable Swift gate must invoke each dependency script exactly once in macOS") unless
  gate_occurrences.fetch("macos") == 1 && contract_occurrences.fetch("macos") == 1
fail!("Reusable Swift gate dependency scripts must not run in another job") unless
  gate_occurrences.reject { |job, _| job == "macos" }.values.all?(&:zero?) &&
    contract_occurrences.reject { |job, _| job == "macos" }.values.all?(&:zero?)

["docc.yml", "docs-pages.yml", "generator.yml", "kotlin.yml", "lint.yml", "sync-lexicons.yml"].each do |label|
  body = File.binread(File.join(workflow_directory, label))
  fail!("dependency gate must not run from #{label}") if body.include?(dependency_gate)
  fail!("dependency contract must not run from #{label}") if body.include?(dependency_contract)
end

docc_events = docc_workflow["on"]
fail!("DocC events must be a mapping") unless docc_events.is_a?(Hash)
expected_docc_events = ["push", "pull_request", "merge_group", "workflow_dispatch"]
fail!("DocC events or order differ from #{expected_docc_events.inspect}") unless docc_events.keys == expected_docc_events
fail!("DocC pull_request trigger must require labeled activity") unless
  docc_events.dig("pull_request", "types") == ["labeled"]
docc_jobs = docc_workflow["jobs"]
fail!("DocC jobs must be a mapping") unless docc_jobs.is_a?(Hash)
expected_docc_jobs = ["validate-docs"]
fail!("DocC jobs or order differ from #{expected_docc_jobs.inspect}") unless docc_jobs.keys == expected_docc_jobs
validate_docs = docc_jobs.fetch("validate-docs")
fail!("DocC validation must run on xcode-27") unless validate_docs["runs-on"] == "xcode-27"
fail!("DocC validation must inherit read-only permissions") if validate_docs.key?("permissions")
fail!("DocC validation must require opt-in run-ci label on pull_request") unless
  validate_docs["if"] == expected_opt_in_pr_if

docc_jobs.each do |job_name, job|
  steps = job["steps"]
  fail!("DocC #{job_name} steps must be an array") unless steps.is_a?(Array)
  checkouts = steps.select do |step|
    step.is_a?(Hash) && step["uses"].is_a?(String) && step["uses"].start_with?("actions/checkout@")
  end
  fail!("DocC #{job_name} must have exactly one checkout") unless checkouts.length == 1
  checkout = checkouts.fetch(0)
  fail!("DocC #{job_name} checkout is not pinned") unless checkout["uses"] == expected_checkout
  checkout_with = checkout["with"]
  fail!("DocC #{job_name} checkout must define with") unless checkout_with.is_a?(Hash)
  fail!("DocC #{job_name} checkout must disable persisted credentials") unless checkout_with["persist-credentials"] == false
end

validate_run_source = validate_docs.fetch("steps").map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
fail!("DocC validation must use the strict validator") unless validate_run_source.include?("Scripts/validate-documentation.sh")
[
  "contents: write",
  "github.token",
  "GITHUB_TOKEN",
  "git push",
  "push origin",
  "commit -m",
].each do |forbidden|
  fail!("DocC workflow contains forbidden mutation primitive #{forbidden.inspect}") if
    docc_source.include?(forbidden)
end

lane_set_input = swift_gate.dig("on", "workflow_call", "inputs", "macos-lane-set")
fail!("Reusable Swift gate must require string input macos-lane-set") unless
  lane_set_input.is_a?(Hash) &&
    lane_set_input["required"] == true &&
    lane_set_input["type"] == "string"

matrix = macos.dig("strategy", "matrix")
expected_lane_expression = "${{ fromJSON(inputs.macos-lane-set == 'pr' && '[\"shipping\"]' || '[\"minimum\", \"shipping\", \"newest-stable\"]') }}"
fail!("macos matrix must contain only lane") unless matrix.is_a?(Hash) && matrix.keys == ["lane"]
fail!("macos lanes must select shipping on pr and [minimum, shipping, newest-stable] otherwise") unless
  matrix.fetch("lane") == expected_lane_expression

expected_macos_test_branch = <<~'BASH'.chomp
  if [[ $RELEASE_TOOLCHAIN_LANE == minimum ]]; then
    Scripts/verify-owned-warnings.sh xctest -- \
      "$RELEASE_SWIFT" test --no-parallel --enable-xctest --disable-swift-testing
    Scripts/verify-owned-warnings.sh swift-testing -- \
      "$RELEASE_SWIFT" test --no-parallel --disable-xctest --enable-swift-testing
    Scripts/verify-owned-warnings.sh dag-cbor-bridge -- \
      "$RELEASE_SWIFT" test --no-parallel --disable-xctest --enable-swift-testing \
        --filter DAGCBORJSONBridgeTests
  else
    Scripts/verify-owned-warnings.sh tests -- "$RELEASE_SWIFT" test
    Scripts/verify-owned-warnings.sh dag-cbor-bridge -- \
      "$RELEASE_SWIFT" test --filter DAGCBORJSONBridgeTests
  fi
BASH

# Pin the complete parsed semantics and order of every non-build macOS step.
# This closes shell-indirection and custom-action bypasses that command-pattern
# matching cannot enumerate; the reviewed build step is validated in full below.
expected_other_step_fingerprints = [
  [nil, "3facce523aa8a0e29a937485282e18e07e2907c45914b4ce7745b674c765f3b7"],
  ["Select and verify stable Xcode", "483770b99b6e56ab088cd8181419c33b893fff34f9605204e3604dcc994d3c84"],
  ["Validate bounded dependency requirements", "4210504d7332ba7fee374c06fe59115445c94c4f1b08c4d52a44a43364294337"],
  ["Cache SwiftPM checkouts", "40e8d6ea73b228ad1fec1f63a4b495553e2a05d6f1da2d1ed92fb245cdf760ac"],
]
strategy = macos["strategy"]
fail!("Reusable Swift gate macOS job metadata must be exact") unless
  macos.keys.sort == ["name", "runs-on", "steps", "strategy", "timeout-minutes"] &&
    macos["name"] == "macOS (${{ matrix.lane }})" &&
    macos["timeout-minutes"] == 120 &&
    macos["runs-on"] == "xcode-27" &&
    strategy.is_a?(Hash) &&
    strategy.keys.sort == ["fail-fast", "matrix"] &&
    strategy["fail-fast"] == false
macos_steps = macos.fetch("steps")
build_steps = macos_steps.select do |step|
  step["name"] == "Build, test, and reject package-owned warnings"
end
fail!("Reusable Swift gate macOS must contain exactly one reviewed build step") unless
  build_steps.length == 1
build_step = build_steps.fetch(0)
build_step_metadata = build_step.reject { |key, _| key == "run" }
expected_build_step_metadata = {
  "name" => "Build, test, and reject package-owned warnings",
  "shell" => "bash",
}
fail!("Reusable Swift gate macOS reviewed build step metadata must be exact") unless
  build_step_metadata == expected_build_step_metadata
build_run = build_step.fetch("run")
activation_step = gate_macos_steps.fetch(activation_index)
activation_run = activation_step.fetch("run")
[
  ["Reusable Swift gate matrix", swift_gate_source, "export RELEASE_XCODE_BUILD='27A266a'", 1],
  ["release tagged consumer", source, "export RELEASE_XCODE_BUILD='27A266a'", 1],
  ["DocC", docc_source, "export RELEASE_XCODE_BUILD='27A266a'", 1],
].each do |label, workflow_source, required, count|
  fail!("#{label} must source-quote Xcode build identity '27A266a'") unless
    workflow_source.scan(required).length == count
end
fail!("Reusable Swift gate matrix must source-quote Xcode build identity '27A9275'") unless
  swift_gate_source.scan("export RELEASE_XCODE_BUILD='27A9275'").length == 1

expected_gate_minimum_exports = [
  "export RELEASE_TOOLCHAIN_LANE=minimum",
  "export RELEASE_TOOLCHAIN_SELECTION=pinned-minimum",
  "export RELEASE_EVIDENCE_CLASS=stable-release",
  "export RELEASE_DEVELOPER_DIR=/Applications/Xcode_27.0.app/Contents/Developer",
  "export RELEASE_XCODE_VERSION=27.0",
  "export RELEASE_XCODE_BUILD='27A266a'",
  "export RELEASE_IOS_RUNTIME=27.0",
  "export RELEASE_WATCHOS_RUNTIME=27.0",
  "export RELEASE_TVOS_RUNTIME=27.0",
  "export RELEASE_VISIONOS_RUNTIME=27.0",
]
expected_gate_shipping_exports = [
  "export RELEASE_TOOLCHAIN_LANE=shipping",
  "export RELEASE_TOOLCHAIN_SELECTION=pinned-shipping",
  "export RELEASE_EVIDENCE_CLASS=stable-release",
  "export RELEASE_DEVELOPER_DIR=/Applications/Xcode_27.1.app/Contents/Developer",
  "export RELEASE_XCODE_VERSION=27.1",
  "export RELEASE_XCODE_BUILD='27A9275'",
  "export RELEASE_IOS_RUNTIME=27.1",
  "export RELEASE_WATCHOS_RUNTIME=27.1",
  "export RELEASE_TVOS_RUNTIME=27.1",
  "export RELEASE_VISIONOS_RUNTIME=27.1",
]
expected_gate_newest_stable_exports = [
  "export RELEASE_TOOLCHAIN_LANE=newest-stable",
  "export RELEASE_TOOLCHAIN_SELECTION=official-runner-inventory",
  "export RELEASE_EVIDENCE_CLASS=stable-release",
  "export RELEASE_DEVELOPER_DIR=/Applications/Xcode_27.2.app/Contents/Developer",
  "export RELEASE_XCODE_VERSION=27.2",
  "export RELEASE_XCODE_BUILD='27B52'",
  "export RELEASE_IOS_RUNTIME=27.2",
  "export RELEASE_WATCHOS_RUNTIME=27.2",
  "export RELEASE_TVOS_RUNTIME=27.2",
  "export RELEASE_VISIONOS_RUNTIME=27.2",
]
expected_gate_minimum_exports.each do |required|
  fail!("Reusable Swift gate minimum Apple toolchain tuple must be exact Xcode 27.0") unless
    activation_run.scan(required).length == 1 || (required == "export RELEASE_EVIDENCE_CLASS=stable-release" && activation_run.scan(required).length == 3)
end
expected_gate_shipping_exports.each do |required|
  fail!("Reusable Swift gate shipping Apple toolchain tuple must be exact Xcode 27.1") unless
    activation_run.scan(required).length == 1 || (required == "export RELEASE_EVIDENCE_CLASS=stable-release" && activation_run.scan(required).length == 3)
end
expected_gate_newest_stable_exports.each do |required|
  fail!("Reusable Swift gate newest-stable Apple toolchain tuple must be exact") unless
    activation_run.scan(required).length == 1 || (required == "export RELEASE_EVIDENCE_CLASS=stable-release" && activation_run.scan(required).length == 3)
end

other_step_fingerprints = macos_steps.reject { |step| step.equal?(build_step) }.map do |step|
  canonical_step = JSON.generate(canonicalize.call(step))
  [step["name"], Digest::SHA256.hexdigest(canonical_step)]
end
fail!("Reusable Swift gate macOS other run steps must not contain build or platform proof primitives") unless
  other_step_fingerprints == expected_other_step_fingerprints
fail!("Reusable Swift gate macOS must preserve the exact minimum/newest-stable test branch") unless
  build_run.scan(expected_macos_test_branch).length == 1
expected_platform_proof = <<~'BASH'.chomp
  if [[ $RELEASE_TOOLCHAIN_LANE == minimum ]]; then
    SDK_PATH=$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-path)
    test -d "$SDK_PATH"
    test "$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-version)" = '27.0'
    "$RELEASE_SWIFT" build \
      --scratch-path .build/xcode270-iphoneos-cross \
      --triple arm64-apple-ios18.0 \
      --sdk "$SDK_PATH"
  else
    Scripts/verify-owned-warnings.sh ios-simulator -- "$RELEASE_XCODEBUILD" \
      -scheme Petrel \
      -destination 'generic/platform=iOS Simulator' \
      -skipMacroValidation \
      build
  fi
BASH
cardinality_fragments = [
  'SDK_PATH=$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-path)',
  'test -d "$SDK_PATH"',
  'test "$("$RELEASE_XCRUN" --sdk iphoneos --show-sdk-version)" = \'27.0\'',
  "  \"$RELEASE_SWIFT\" build \\\n",
  '--scratch-path .build/xcode270-iphoneos-cross',
  '--triple arm64-apple-ios18.0',
  '--sdk "$SDK_PATH"',
  'Scripts/verify-owned-warnings.sh ios-simulator -- "$RELEASE_XCODEBUILD"',
  "-destination 'generic/platform=iOS Simulator'",
]
fail!("Reusable Swift gate platform proof paths, triple, SDK, scratch, and simulator destination must occur exactly once") unless
  cardinality_fragments.all? { |fragment| build_run.scan(fragment).length == 1 } &&
    build_run.scan("SDK_PATH=").length == 1
fail!("Reusable Swift gate platform proof must keep minimum SwiftPM-cross and newest simulator xcodebuild isolated") unless
  build_run.scan(expected_platform_proof).length == 1
outside_platform_proof = build_run.sub(expected_platform_proof, "")
forbidden_outside = [
  'SDK_PATH',
  'iphoneos',
  '--scratch-path',
  '--triple',
  '--sdk',
  '-destination',
  'RELEASE_XCODEBUILD',
  'xcodebuild',
]
expected_common_swift_builds = [
  'Scripts/verify-owned-warnings.sh debug-build -- "$RELEASE_SWIFT" build',
  'Scripts/verify-owned-warnings.sh release-build -- "$RELEASE_SWIFT" build -c release',
]
common_builds_exact = expected_common_swift_builds.all? do |command|
  outside_platform_proof.scan(command).length == 1
end
unreviewed_builds = expected_common_swift_builds.reduce(outside_platform_proof) do |body, command|
  body.sub(command, "")
end
alternate_swift_build =
  unreviewed_builds.match?(/(?<![[:alnum:]_])swift["'}]*[[:space:]]+build\b/i) ||
  unreviewed_builds.match?(/RELEASE_SWIFT["'}]*[[:space:]]+build\b/)
fail!("Reusable Swift gate platform proof commands must not occur outside reviewed lane conditional") if
  forbidden_outside.any? { |fragment| outside_platform_proof.include?(fragment) } ||
    !common_builds_exact || alternate_swift_build
expected_build_run = [
  "set -euo pipefail",
  'Scripts/verify-owned-warnings.sh debug-build -- "$RELEASE_SWIFT" build',
  expected_macos_test_branch,
  'Scripts/verify-owned-warnings.sh release-build -- "$RELEASE_SWIFT" build -c release',
  expected_platform_proof,
].join("\n") + "\n"
fail!("Reusable Swift gate platform proof commands must not occur outside reviewed lane conditional") unless
  build_run == expected_build_run

expected_minimum_exports = [
  "export RELEASE_DEVELOPER_DIR=/Applications/Xcode_27.0.app/Contents/Developer",
  "export RELEASE_XCODE_VERSION=27.0",
  "export RELEASE_XCODE_BUILD='27A266a'",
  "export RELEASE_IOS_RUNTIME=27.0",
  "export RELEASE_WATCHOS_RUNTIME=27.0",
  "export RELEASE_TVOS_RUNTIME=27.0",
  "export RELEASE_VISIONOS_RUNTIME=27.0",
]
[["DocC", validate_run_source]].each do |label, run_source|
  expected_minimum_exports.each do |required|
    fail!("#{label} minimum Apple toolchain tuple must be exact Xcode 27.0") unless
      run_source.scan(required).length == 1
  end
end

expected_activation_tuple = [
  '$RELEASE_DEVELOPER_DIR != /Applications/Xcode_27.0.app/Contents/Developer',
  '$RELEASE_XCODE_VERSION != 27.0',
  '$RELEASE_XCODE_BUILD != 27A266a',
  '${RELEASE_IOS_RUNTIME:-} != 27.0',
  '${RELEASE_WATCHOS_RUNTIME:-} != 27.0',
  '${RELEASE_TVOS_RUNTIME:-} != 27.0',
  '${RELEASE_VISIONOS_RUNTIME:-} != 27.0',
]
expected_activation_tuple.each do |required|
  fail!("activation minimum Apple toolchain tuple must be exact Xcode 27.0") unless
    activation_source.scan(required).length == 1
end

expected_shipping_activation_tuple = [
  '${RELEASE_TOOLCHAIN_SELECTION:-} != pinned-shipping',
  '$RELEASE_DEVELOPER_DIR != /Applications/Xcode_27.1.app/Contents/Developer',
  '$RELEASE_XCODE_VERSION != 27.1',
  '$RELEASE_XCODE_BUILD != 27A9275',
  '${RELEASE_IOS_RUNTIME:-} != 27.1',
  '${RELEASE_WATCHOS_RUNTIME:-} != 27.1',
  '${RELEASE_TVOS_RUNTIME:-} != 27.1',
  '${RELEASE_VISIONOS_RUNTIME:-} != 27.1',
]
expected_shipping_activation_tuple.each do |required|
  fail!("activation shipping Apple toolchain tuple must be exact Xcode 27.1") unless
    activation_source.scan(required).length == 1
end

minimum_test_commands = [
  '"$RELEASE_SWIFT" test --no-parallel --enable-xctest --disable-swift-testing',
  '"$RELEASE_SWIFT" test --no-parallel --disable-xctest --enable-swift-testing',
]
linux_run_source = linux.fetch("steps").map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
minimum_test_commands.each do |command|
  fail!("Reusable Swift gate Linux is missing serialized minimum test command #{command.inspect}") unless
    linux_run_source.include?(command)
end

expected_container = "swift:6.4.2-jammy@sha256:c8aedc4833f4fd5d79446200df904e572c311b6e1ec36cc148bb91f422e643f4"
fail!("linux container is not the pinned Swift image") unless linux["container"] == expected_container

consumer = "Tests/ReleaseConsumers/PetrelURLConsumer"
run_occurrences = {}
jobs.each do |job_name, job|
  steps = job["steps"] || []
  run_occurrences[job_name] = steps.sum do |step|
    step.is_a?(Hash) ? step.fetch("run", "").scan(consumer).length : 0
  end
end
fail!("consumer path appears in a pre-tag job") unless
  run_occurrences["swift-gate"] == 0 && run_occurrences["release-checks"] == 0 && run_occurrences["generator-gate"] == 0
fail!("consumer path is absent from tagged-clean-consumer run steps") unless run_occurrences["tagged-clean-consumer"] > 0
fail!("consumer path occurs outside tagged-clean-consumer run steps") unless source.scan(consumer).length == run_occurrences["tagged-clean-consumer"]

tagged_run_source = tagged_steps.map do |step|
  step.is_a?(Hash) ? step.fetch("run", "") : ""
end.join("\n")
expected_minimum_exports.each do |required|
  fail!("tagged clean consumer minimum Apple toolchain tuple must be exact Xcode 27.0") unless
    tagged_run_source.scan(required).length == 1
end
[
  "Package.resolved",
  "EXPECTED_RELEASE_VERSION",
  "CANDIDATE_COMMIT",
  'state.fetch("version")',
  'state.fetch("revision")',
].each do |required|
  fail!("tagged consumer does not verify #{required.inspect}") unless tagged_run_source.include?(required)
end

# Final fail-closed inventory gate: detailed checks above retain actionable
# messages, while these canonical fingerprints cover every remaining parsed
# workflow, job, and step control surface without depending on shell spellings.
complete_workflow_fingerprints = {
  "release" => "c77ba799890a09985e49bc90b9cbd7bd13c3551e5ee3c82266982ba91a91e032",
  "Swift compatibility" => "d8dac432e0a7e0ffb61726f4b8abfd2c620e300503179f5f45f29da5db80385d",
  "Reusable Swift gate" => "6b2f5ea99ae647c2aa3155a24c24a3854d60657fdf9a0490d30bc34a7b7c4e14",
  "DocC" => "54396bab4700adb7d5e1ba3eb847c56c864f5384a7ad686bb6e1a0518cf70830",
}
[
  ["release", workflow],
  ["Swift compatibility", swift_workflow],
  ["Reusable Swift gate", swift_gate],
  ["DocC", docc_workflow],
].each do |label, parsed_workflow|
  fail!("#{label} complete parsed workflow semantics must be exact") unless
    semantic_fingerprint.call(parsed_workflow) == complete_workflow_fingerprints.fetch(label)
end
RUBY
