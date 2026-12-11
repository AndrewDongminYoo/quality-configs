#!/bin/bash

set -euo pipefail

repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
test_root=$(mktemp -d "${TMPDIR:-/tmp}/quality-configs-test.XXXXXX")
plugin_root="$test_root/plugin"
plugin_id="quality-configs-test-$$"

mkdir -p "$plugin_root"
cp "$repo_root/plugin.yaml" "$plugin_root/plugin.yaml"
cp -R "$repo_root/configs" "$plugin_root/configs"
# Actions resolve the same way: actions/<id>/plugin.yaml, run from that directory
# through ${cwd}, so the staged copy must carry the script beside its definition.
cp -R "$repo_root/actions" "$plugin_root/actions"

# Shut the current workspace's trunk daemon down and wait, bounded at 10 s,
# until `trunk daemon status` reports it stopped: `shutdown` returns before
# the process is gone, and a daemon still winding down recreates its
# workspace's .trunk/ after an rm -rf, or answers an action run with a Trunk
# Internal Error. The status is captured, not piped into grep -q, because
# status exits 1 while stopped and under pipefail an early-exiting grep would
# hide the match. Returns 1 when the daemon is still up after the wait.
stop_daemon() {
  local status
  trunk daemon shutdown --no-progress --color=false >/dev/null 2>&1 || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    status=$(trunk daemon status --no-progress --color=false 2>&1 || true)
    [[ "$status" == *"Daemon stopped"* ]] && return 0
    sleep 1
  done
  return 1
}

cleanup() {
  if [[ -n "${test_root:-}" && -d "$test_root" && "$(basename "$test_root")" == quality-configs-test.* ]]; then
    # Each consumer's trunk daemon was started with a test-only environment
    # (CLAUDE_CONFIG_DIR under $test_root); stop them, and wait until they are
    # gone, before their workspaces are deleted.
    local consumer
    for consumer in "$test_root"/*/; do
      [[ -d "$consumer/.trunk" ]] || continue
      (cd "$consumer" && stop_daemon) || printf 'warning: a trunk daemon in %s did not stop; it may recreate .trunk/ there\n' "$consumer" >&2
    done
    rm -rf "$test_root"
  fi
}

trap cleanup EXIT

initialize_repository() {
  local consumer_root=$1
  local marker_name="$plugin_id-${consumer_root##*/}.yaml"

  mkdir -p "$consumer_root"
  git init -q -b main "$consumer_root"
  git -C "$consumer_root" config user.name "Quality Configs Test"
  git -C "$consumer_root" config user.email "quality-configs-test@example.invalid"
  cp "$repo_root/tests/fixtures/clean/README.md" "$consumer_root/README.md"
  cp "$repo_root/tests/fixtures/clean/config.yaml" "$consumer_root/config.yaml"
  cp "$repo_root/tests/fixtures/clean/data.json" "$consumer_root/data.json"
  cp "$repo_root/tests/fixtures/clean/icon.svg" "$consumer_root/icon.svg"
  cp "$plugin_root/plugin.yaml" "$consumer_root/$marker_name"
  git -C "$consumer_root" add README.md config.yaml data.json icon.svg "$marker_name"
  git -C "$consumer_root" commit -q -m "test: add clean fixtures"
}

assert_resolved_baseline() {
  trunk config print --no-progress --color=false | ruby -ryaml -e '
    raw = STDIN.read
    yaml_start = raw.index(/^version:/)
    abort "resolved config did not contain a YAML document: #{raw.lines.first(3).inspect}" unless yaml_start
    data = YAML.safe_load(raw[yaml_start..], aliases: true)
    abort "resolved config was not a mapping" unless data.is_a?(Hash)
    expected_linters = %w[
      actionlint@1.7.12
      checkov@3.3.16
      cspell@10.2.0
      git-diff-check
      markdownlint@0.49.1
      osv-scanner@2.4.0
      pinact@4.0.0
      prettier@3.9.6
      trufflehog@3.96.0
      yamllint@1.38.0
    ]
    enabled = Array(data.dig("lint", "enabled"))
    # An entry with settings resolves to a one-key mapping, such as pinact with its commands.
    enabled_names = enabled.map { |entry| entry.is_a?(Hash) ? entry.keys.first : entry }
    missing = expected_linters - enabled_names
    abort "missing baseline linters: #{missing.join(", ")}" unless missing.empty?

    pinact = enabled.find { |entry| entry.is_a?(Hash) && entry.keys.first.start_with?("pinact@") }
    pinact_commands = Array(pinact && pinact.values.first && pinact.values.first["commands"])
    unless pinact_commands.include?("upgrade")
      abort "pinact upgrade is not enabled by default; resolved commands: #{pinact_commands.inspect}"
    end

    expected_runtimes = %w[node@22.22.3 python@3.14.4]
    actual_runtimes = Array(data.dig("runtimes", "enabled"))
    missing_runtimes = expected_runtimes - actual_runtimes
    unless missing_runtimes.empty?
      warn "plugin source:\n#{File.read(ENV.fetch("QUALITY_CONFIGS_PLUGIN_YAML"))}"
      warn "consumer config:\n#{File.read(".trunk/trunk.yaml")}"
      abort "missing baseline runtimes: #{missing_runtimes.join(", ")}; actual: #{actual_runtimes.inspect}"
    end

    exported = Array(data.dig("lint", "exported_configs")).flat_map { |entry| Array(entry["configs"]) }
    expected_configs = %w[
      configs/cspell.config.yaml
      configs/.markdownlint.yaml
      configs/prettier.config.mjs
      configs/svgo.config.mjs
      configs/.yamllint.yaml
    ]
    missing_configs = expected_configs - exported
    abort "missing exported configs: #{missing_configs.join(", ")}" unless missing_configs.empty?
  '
}

# A consumer merges a profile into its existing .trunk/trunk.yaml, so the
# generated plugin sources survive, with the `trunk` source moved to the fork
# that carries the linter definitions this plugin relies on. Copying the
# profile over the file would discard the sources, and the runtime pins and
# linter definitions resolve only through that source.
apply_profile() {
  local profile_name=$1
  local target_file=$2

  awk '
    /^runtimes:$/ && !inserted {
      print "plugins:"
      print "  sources:"
      print "    - id: trunk"
      print "      ref: v1.11.0-fork.5"
      print "      uri: https://github.com/AndrewDongminYoo/trunk-plugins"
      print ""
      inserted = 1
    }
    { print }
  ' "$repo_root/profiles/$profile_name/trunk.yaml" >"$target_file"
}

expect_failure() {
  local linter_id=$1
  local target_file=$2
  local expected_issue=${3:-}
  local expected_message=${4:-}
  local expected_location=${5:-}
  local output_file="$test_root/${linter_id//\//-}-failure.log"

  # EXPECT_UNSTAGED keeps the target out of the index, for a linter that reads
  # the working tree against the index.
  [[ -n "${EXPECT_UNSTAGED:-}" ]] || git add -- "$target_file"
  if trunk check --no-fix --no-progress --color=false --print-failures --verbose --cache=false --filter="$linter_id" "$target_file" 2>&1 | tee "$output_file"; then
    find .trunk/out -maxdepth 1 -type f -name '*.yaml' -print -exec sed -n '1,240p' {} \;
    find .trunk/logs -maxdepth 2 -type f -print -exec tail -n 160 {} \;
    printf 'Expected %s to reject %s\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if ! grep -Eq '(^|[^0-9])[1-9][0-9]* (new |existing )?(lint|security) issues?' "$output_file"; then
    printf '%s rejected %s without reporting a lint or security issue\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if grep -Eq 'Some tools failed to run|(^|[^0-9])[1-9][0-9]* failures?' "$output_file"; then
    printf '%s rejected %s because a tool failed\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if [[ -n "$expected_issue" ]] && ! grep -Fq -- "$expected_issue" "$output_file"; then
    printf '%s rejected %s without the expected issue marker: %s\n' "$linter_id" "$target_file" "$expected_issue" >&2
    exit 1
  fi

  if [[ -n "$expected_message" ]] && ! grep -Fq -- "$expected_message" "$output_file"; then
    printf '%s rejected %s without the expected message: %s\n' "$linter_id" "$target_file" "$expected_message" >&2
    exit 1
  fi

  if [[ -n "$expected_location" ]] && ! grep -Fq -- "$expected_location:" "$output_file"; then
    printf '%s rejected %s without reporting the expected location: %s\n' "$linter_id" "$target_file" "$expected_location" >&2
    exit 1
  fi
}

expect_success() {
  local linter_id=$1
  local target_file=$2

  git add -- "$target_file"
  trunk check --no-fix --no-progress --cache=false --filter="$linter_id" "$target_file"
}

# A linter that cannot run must fail the check, not pass it. This requires a
# non-zero exit, a reported tool failure, and the tool's own message, so a run
# that only reports a lint issue does not satisfy it.
expect_tool_failure() {
  local linter_id=$1
  local target_file=$2
  local expected_message=$3
  local output_file="$test_root/${linter_id//\//-}-tool-failure.log"

  git add -- "$target_file"
  if trunk check --no-fix --no-progress --color=false --print-failures --verbose --cache=false --filter="$linter_id" "$target_file" >"$output_file" 2>&1; then
    cat "$output_file" >&2
    printf 'Expected %s to fail on %s, but the check passed\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if ! grep -Eq '(^|[^0-9])[1-9][0-9]* failures?' "$output_file"; then
    cat "$output_file" >&2
    printf '%s did not report a tool failure for %s\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if ! grep -Fq -- "$expected_message" "$output_file"; then
    cat "$output_file" >&2
    printf '%s failed on %s without the expected message: %s\n' "$linter_id" "$target_file" "$expected_message" >&2
    exit 1
  fi
}

expect_format_failure() {
  local linter_id=$1
  local target_file=$2
  local output_file="$test_root/${linter_id//\//-}-format-failure.log"

  git add -- "$target_file"
  if trunk fmt --no-fix --diff=full --no-progress --color=false --filter="$linter_id" "$target_file" 2>&1 | tee "$output_file"; then
    printf 'Expected %s to reject the formatting of %s\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if ! grep -Eq '(^|[^0-9])[1-9][0-9]* (new |existing )?unformatted files?' "$output_file"; then
    printf '%s rejected %s without reporting an unformatted file\n' "$linter_id" "$target_file" >&2
    exit 1
  fi

  if grep -Eq 'Some tools failed to run|(^|[^0-9])[1-9][0-9]* failures?' "$output_file"; then
    printf '%s rejected %s because a tool failed\n' "$linter_id" "$target_file" >&2
    exit 1
  fi
}

expect_format_success() {
  local linter_id=$1
  local target_file=$2

  git add -- "$target_file"
  trunk fmt --no-fix --no-progress --filter="$linter_id" "$target_file"
}

# A lint run reports an autofix but does not apply it, so it passes whether or
# not the fix lands on the right bytes. This applies the fix and compares the
# file with the expected result byte for byte.
expect_fix_result() {
  local linter_id=$1
  local target_file=$2
  local expected_file=$3
  local output_file="$test_root/${linter_id//\//-}-fix.log"

  git add -- "$target_file"
  if ! trunk check --fix --no-progress --color=false --cache=false --filter="$linter_id" "$target_file" >"$output_file" 2>&1; then
    cat "$output_file" >&2
    printf '%s failed while fixing %s\n' "$linter_id" "$target_file" >&2
    exit 1
  fi
  if ! cmp -s -- "$target_file" "$expected_file"; then
    cat "$output_file" >&2
    od -c "$target_file" >&2
    printf '%s autofix of %s did not match %s\n' "$linter_id" "$target_file" "$expected_file" >&2
    exit 1
  fi
}

# The security-review-findings action is an adapter around a hook shipped by a
# separate Claude Code plugin, so what this script can prove is the adapter's
# contract: the action is defined and enabled for the consumer, it is silent
# when nothing points at that plugin, and it relays the hook's stdout when
# something does. The hook itself is tested in its own repository.
expect_action_enabled() {
  local action_id=$1
  local output_file="$test_root/actions-list.log"

  trunk actions list --no-progress --color=false 2>&1 | tee "$output_file" >/dev/null
  # Process substitution, not a pipe: under pipefail an early-exiting grep -q
  # closes the pipe while awk still writes, which fails the pipeline although
  # the action matched.
  if ! grep -Fq "  $action_id" < <(awk '/^Enabled actions:/{on=1; next} /^Disabled actions:/{on=0} on' "$output_file"); then
    printf 'Expected %s among the enabled actions\n' "$action_id" >&2
    exit 1
  fi
}

# Stop the consumer's trunk daemon so the next invocation starts a fresh one
# under that invocation's environment (see stop_daemon).
restart_daemon() {
  if ! stop_daemon; then
    printf 'trunk daemon did not stop within 10 s\n' >&2
    exit 1
  fi
}

expect_action_silent() {
  local action_id=$1
  local output_file="$test_root/${action_id}-silent.log"

  # An empty config dir: no plugin manifest, so the adapter must exit 0 quietly.
  # The action's ${env.CLAUDE_CONFIG_DIR} forward reads the environment the
  # trunk daemon was started with, so the daemon is stopped first and restarts
  # under this invocation's variable (otherwise the run silently uses the
  # authoring machine's real ~/.claude).
  restart_daemon
  if ! CLAUDE_CONFIG_DIR="$test_root/empty-claude" trunk actions run "$action_id" --no-progress --color=false >"$output_file" 2>&1; then
    printf '%s failed instead of staying silent without a plugin\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
  if grep -Fq 'Automatic security review' "$output_file"; then
    printf '%s printed findings with no plugin installed\n' "$action_id" >&2
    exit 1
  fi
}

expect_action_prints() {
  local action_id=$1
  local output_file="$test_root/${action_id}-prints.log"
  local fake_claude="$test_root/fake-claude"
  local fake_plugin="$fake_claude/plugins/cache/cc-agents-kit/guard-hooks/0.0.0-test"

  # A manifest that points at a stand-in hook, which records what it was
  # called with; the adapter must find it through installed_plugins.json and
  # pass --print plus the repository root. The stand-in writes its arguments to
  # a file as well as stdout, so "the adapter never ran the hook" and "trunk did
  # not relay the hook's stdout" fail as two different messages. It also exits
  # nonzero after printing: the action is warn-only, so the hook's status must
  # not become the action's, or trunk would fail the commit.
  local called_file="$test_root/${action_id}-called.log"
  mkdir -p "$fake_plugin/hooks" "$fake_claude/plugins"
  cat >"$fake_plugin/hooks/security-review-findings.sh" <<STAND_IN
#!/usr/bin/env bash
printf '%s %s\n' "\$1" "\$2" >"$called_file"
printf 'Automatic security review stand-in: %s %s\n' "\$1" "\$2"
exit 3
STAND_IN
  # A stale entry first — its cache directory is gone — and the live one
  # second: the manifest keeps one entry per scope, and the adapter must not
  # stop at element zero.
  printf '{"version":2,"plugins":{"guard-hooks@cc-agents-kit":[{"installPath":"%s"},{"installPath":"%s"}]}}\n' "$fake_claude/plugins/cache/cc-agents-kit/guard-hooks/0.0.0-removed" "$fake_plugin" >"$fake_claude/plugins/installed_plugins.json"

  # Same daemon restart as expect_action_silent, for the same reason.
  restart_daemon
  if ! CLAUDE_CONFIG_DIR="$fake_claude" trunk actions run "$action_id" --no-progress --color=false >"$output_file" 2>&1; then
    printf '%s failed with a plugin installed (the stand-in exits 3; a warn-only action must not fail with it)\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
  if [[ ! -f "$called_file" ]]; then
    printf '%s never ran the plugin hook: CLAUDE_CONFIG_DIR did not reach the action, or the adapter did not resolve the manifest\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
  if ! grep -Fqx -- "--print $(git rev-parse --show-toplevel)" "$called_file"; then
    printf '%s called the plugin hook with the wrong arguments (want --print and the repository root): %s\n' "$action_id" "$(cat "$called_file")" >&2
    exit 1
  fi
  if ! grep -Fq "Automatic security review stand-in: --print $(git rev-parse --show-toplevel)" "$output_file"; then
    printf '%s ran the plugin hook but trunk did not relay its stdout\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
}

# The pinact-outdated action is opt-in, so the consumer enables it here. With
# no workflow file in the consumer there is nothing for pinact to look up, so
# the run is offline and deterministic: the action must clear its own
# notification rather than stay silent, which proves the definition resolved,
# the script ran, and its notification_v1 document reached trunk. The report
# format itself is covered by tests/pinact-outdated.test.sh.
expect_action_clears_notification() {
  local action_id=$1
  local output_file="$test_root/${action_id}-clears.log"

  trunk actions enable "$action_id" --no-progress >/dev/null
  expect_action_enabled "$action_id"
  if ! trunk actions run "$action_id" --no-progress --color=false >"$output_file" 2>&1; then
    printf '%s failed on a consumer without workflows\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
  if ! grep -Fq "notifications_to_delete" "$output_file"; then
    printf '%s ran but did not emit a notifications_to_delete document\n' "$action_id" >&2
    cat "$output_file" >&2
    exit 1
  fi
}

assert_generated_output_contains() {
  local expected_text=$1

  if ! grep -Fq -- "$expected_text" .trunk/out/*.yaml; then
    printf 'Generated Trunk output did not contain: %s\n' "$expected_text" >&2
    exit 1
  fi
}

baseline_root="$test_root/baseline"
initialize_repository "$baseline_root"
(
  cd "$baseline_root"
  trunk init --no-to-all --only-detected-linters --no-progress
  apply_profile baseline .trunk/trunk.yaml
  trunk plugins add "$plugin_root" --id="$plugin_id" --no-progress
  QUALITY_CONFIGS_PLUGIN_YAML="$plugin_root/plugin.yaml" assert_resolved_baseline

  expect_action_enabled security-review-findings
  expect_action_silent security-review-findings
  expect_action_prints security-review-findings
  expect_action_clears_notification pinact-outdated

  # The consumer has no pinact entry of its own, so it inherits the plugin's
  # `commands: [lint, upgrade]`. The clean fixture is SHA-pinned to an old
  # release: lint accepts it (see the fork linter scenario), so only the upgrade
  # command can report it.
  mkdir -p .github/actions/fixture
  cp "$repo_root/tests/fixtures/clean/action.yaml" .github/actions/fixture/action.yaml
  expect_failure pinact .github/actions/fixture/action.yaml pinact/unpinned-action "# v4.2.2 ->"
  git rm --quiet --force -- .github/actions/fixture/action.yaml

  mkdir -p .github/workflows
  cp "$repo_root/tests/fixtures/violations/workflow.yaml" .github/workflows/ci.yaml
  expect_failure actionlint .github/workflows/ci.yaml actionlint/expression 'undefined variable "undefined_context"'
  cp "$repo_root/tests/fixtures/clean/workflow.yaml" .github/workflows/ci.yaml
  expect_success actionlint .github/workflows/ci.yaml
  git rm --quiet --force -- .github/workflows/ci.yaml

  cp "$repo_root/tests/fixtures/violations/Dockerfile" Dockerfile
  expect_failure checkov Dockerfile checkov/CKV_DOCKER_3
  cp "$repo_root/tests/fixtures/clean/Dockerfile" Dockerfile
  expect_success checkov Dockerfile

  # git-diff-check runs `git diff --check`, which compares the working tree with
  # the index, so the conflict markers stay unstaged; once staged they pass.
  cp "$repo_root/tests/fixtures/clean/README.md" diff.md
  git add -- diff.md
  printf '<<<<<<< ours\nseed\n=======\nother\n>>>>>>> theirs\n' >diff.md
  EXPECT_UNSTAGED=1 expect_failure git-diff-check diff.md git-diff-check/error "leftover conflict marker"
  cp "$repo_root/tests/fixtures/clean/README.md" diff.md
  expect_success git-diff-check diff.md

  # trufflehog has no failure canary: the baseline runs it with
  # --only-verified, so a failing fixture would need a live credential.

  cp "$repo_root/tests/fixtures/violations/cspell.md" spell.md
  expect_failure cspell spell.md
  cp "$repo_root/tests/fixtures/clean/README.md" spell.md
  expect_success cspell spell.md
  cp "$repo_root/tests/fixtures/clean/cspell-shared.md" spell.md
  expect_success cspell spell.md

  cp "$repo_root/tests/fixtures/violations/markdownlint.md" markdown.md
  expect_failure markdownlint markdown.md
  cp "$repo_root/tests/fixtures/clean/README.md" markdown.md
  expect_success markdownlint markdown.md

  cp "$repo_root/tests/fixtures/violations/prettier.json" format.json
  expect_format_failure prettier format.json
  cp "$repo_root/tests/fixtures/clean/data.json" format.json
  expect_format_success prettier format.json

  cp "$repo_root/tests/fixtures/violations/yamllint.yaml" lint.yaml
  expect_failure yamllint lint.yaml
  cp "$repo_root/tests/fixtures/clean/config.yaml" lint.yaml
  expect_success yamllint lint.yaml

  cp "$repo_root/tests/fixtures/violations/cspell.md" spell.md
  cp "$repo_root/tests/fixtures/overrides/cspell.config.yaml" cspell.config.yaml
  expect_success cspell spell.md

  if [[ ! -f "$repo_root/configs/cspell/vgv.config.yaml" ]]; then
    printf 'Missing optional VGV CSpell config: %s\n' "$repo_root/configs/cspell/vgv.config.yaml" >&2
    exit 1
  fi
  awk -v shared_config="$plugin_root/configs/cspell.config.yaml" -v vgv_config="$repo_root/configs/cspell/vgv.config.yaml" '
    { gsub("__SHARED_CONFIG__", shared_config) }
    { gsub("__VGV_CONFIG__", vgv_config) }
    { print }
  ' "$repo_root/tests/fixtures/overrides/cspell-shared-vgv.config.yaml" >cspell.config.yaml
  cp "$repo_root/tests/fixtures/violations/cspell.md" spell.md
  expect_success cspell spell.md
  cp "$repo_root/tests/fixtures/clean/cspell-shared.md" spell.md
  expect_success cspell spell.md
  cp "$repo_root/tests/fixtures/violations/cspell-vgv.md" spell.md
  expect_failure cspell spell.md cspell/error "Forbidden word (meta-data)" spell.md
  cp "$repo_root/tests/fixtures/clean/AndroidManifest.xml" AndroidManifest.xml
  expect_success cspell AndroidManifest.xml

  if grep -Eq 'very_good_dictionaries/(refs/heads/)?main/' "$repo_root/configs/cspell/vgv.config.yaml"; then
    printf 'Optional VGV CSpell config used a mutable main URL\n' >&2
    exit 1
  fi
)

# The linter definitions this plugin relies on beyond the baseline (dart's JSON
# analyze parser, gdformat and gdlint, ktlint's lint command, toml-tidy 0.7.0,
# osv-scanner's lockfile locations, pinact, and shellcheck's autofix columns)
# live in the fork that every consumer uses as its `trunk` source. This
# consumer enables them beside this plugin, exactly as a consumer would.
fork_root="$test_root/fork-linters"
initialize_repository "$fork_root"
mkdir -p "$fork_root/.trunk"
apply_profile baseline "$fork_root/.trunk/trunk.yaml"
cat >>"$fork_root/.trunk/trunk.yaml" <<'LINTERS'

lint:
  enabled:
    - dart@3.10.8
    - gdformat@4.5.0
    - gdlint@4.5.0
    - ktlint@1.8.0:
        commands: [format, lint]
    - osv-scanner@2.4.0
    # Lint only: the clean fixture is pinned to an old release, which the
    # default upgrade command reports. This also proves the consumer-side opt-out.
    - pinact@4.0.0:
        commands: [lint]
    - shellcheck@0.11.0
    - toml-tidy@0.7.0
LINTERS
(
  cd "$fork_root"
  trunk plugins add "$plugin_root" --id="$plugin_id" --no-progress
  trunk config print --no-progress --color=false >/dev/null

  mkdir -p lib
  cp "$repo_root/tests/fixtures/violations/main.dart" lib/main.dart
  expect_failure dart lib/main.dart dart/undefined_identifier
  assert_generated_output_contains 'analyze --no-fatal-warnings --format=json'
  cp "$repo_root/tests/fixtures/clean/main.dart" lib/main.dart
  expect_success dart lib/main.dart

  cp "$repo_root/tests/fixtures/violations/pyproject.toml" pyproject.toml
  expect_format_failure toml-tidy pyproject.toml
  cp "$repo_root/tests/fixtures/clean/pyproject.toml" pyproject.toml
  expect_format_success toml-tidy pyproject.toml

  # toml-tidy 0.7.0 also reads toml-tidy.toml: the default natural order
  # rejects item10 before item2, and the alpha order from that file accepts it
  # only if the Trunk run reads the file.
  printf 'item10 = 1\nitem2 = 2\n' >settings.toml
  expect_format_failure toml-tidy settings.toml
  printf 'order = "alpha"\n' >toml-tidy.toml
  git add -- toml-tidy.toml
  expect_format_success toml-tidy settings.toml
  git rm --quiet --force -- toml-tidy.toml settings.toml

  mkdir -p .github/actions/fixture
  cp "$repo_root/tests/fixtures/violations/action.yaml" .github/actions/fixture/action.yaml
  export PINACT_DISABLE_GH_AUTH=1
  expect_failure pinact .github/actions/fixture/action.yaml pinact/parse-error "action can't be pinned"
  cp "$repo_root/tests/fixtures/clean/action.yaml" .github/actions/fixture/action.yaml
  expect_success pinact .github/actions/fixture/action.yaml
  unset PINACT_DISABLE_GH_AUTH

  cp "$repo_root/tests/fixtures/violations/Gemfile.lock" Gemfile.lock
  expect_failure osv-scanner Gemfile.lock osv-scanner/ "vulnerable: 2.2.6.2." Gemfile.lock
  cp "$repo_root/tests/fixtures/clean/Gemfile.lock" Gemfile.lock
  expect_success osv-scanner Gemfile.lock

  # gdlint exits 1 for an unparsable file as well as for a finding, so the
  # parse-error fixture proves that such a file surfaces as an issue rather
  # than as a clean result.
  cp "$repo_root/tests/fixtures/violations/main.gd" main.gd
  expect_failure gdlint main.gd gdlint/class-variable-name
  expect_format_failure gdformat main.gd
  cp "$repo_root/tests/fixtures/violations/parse-error.gd" main.gd
  expect_failure gdlint main.gd gdlint/parse-error "Unexpected token" main.gd
  cp "$repo_root/tests/fixtures/clean/main.gd" main.gd
  expect_success gdlint main.gd
  expect_format_success gdformat main.gd

  # Both tools read their rc file from the working directory upward, so a
  # consumer's line limit applies only if run_from reaches it.
  cp "$repo_root/tests/fixtures/violations/long-line.gd" main.gd
  expect_failure gdlint main.gd gdlint/max-line-length
  expect_format_failure gdformat main.gd
  cp "$repo_root/tests/fixtures/overrides/gdlintrc" gdlintrc
  cp "$repo_root/tests/fixtures/overrides/gdformatrc" gdformatrc
  git add gdlintrc gdformatrc
  expect_success gdlint main.gd
  expect_format_success gdformat main.gd

  # ktlint's lint command reports the rules `ktlint -F` cannot fix, which its
  # format command accepts.
  cp "$repo_root/tests/fixtures/violations/Naming.kt" Naming.kt
  expect_failure ktlint Naming.kt ktlint/standard:function-naming
  # ktlint places this parse error one line past the end of the file, which
  # Trunk would file as an existing issue unless the parser moves it back.
  cp "$repo_root/tests/fixtures/violations/parse-error.kt" Naming.kt
  expect_failure ktlint Naming.kt ktlint/parse-error "Not a valid Kotlin file" Naming.kt
  cp "$repo_root/tests/fixtures/clean/Naming.kt" Naming.kt
  expect_success ktlint Naming.kt

  # The CLI used to apply shellcheck's character columns as byte offsets, so
  # this autofix landed inside the multi-byte character before it.
  cp "$repo_root/tests/fixtures/violations/unicode.sh" unicode.sh
  expect_failure shellcheck unicode.sh shellcheck/SC2086
  expect_fix_result shellcheck unicode.sh "$repo_root/tests/fixtures/clean/unicode.sh"
  expect_success shellcheck unicode.sh
)

for profile_name in flutter react-native next; do
  profile_root="$test_root/profile-$profile_name"
  initialize_repository "$profile_root"
  mkdir -p "$profile_root/.trunk"
  apply_profile "$profile_name" "$profile_root/.trunk/trunk.yaml"
  if [[ -f "$repo_root/profiles/$profile_name/prettier.config.mjs" ]]; then
    cp "$repo_root/profiles/$profile_name/prettier.config.mjs" "$profile_root/prettier.config.mjs"
  fi
  (
    cd "$profile_root"
    trunk plugins add "$plugin_root" --id="$plugin_id" --no-progress
    trunk config print --no-progress --color=false >/dev/null
  )
done

flutter_root="$test_root/profile-flutter"
(
  cd "$flutter_root"
  cp "$repo_root/tests/fixtures/violations/markdown-dart.md" dart.md
  expect_format_failure prettier dart.md
  cp "$repo_root/tests/fixtures/clean/markdown-dart.md" dart.md
  expect_format_success prettier dart.md

  # The profile enables dart@SYSTEM with only its format command. The fixture
  # that is formatted but reads an undefined name passes, which proves analyze
  # stays off.
  cp "$repo_root/tests/fixtures/violations/unformatted.dart" main.dart
  expect_format_failure dart main.dart
  cp "$repo_root/tests/fixtures/violations/main.dart" main.dart
  expect_format_success dart main.dart
  expect_success dart main.dart

  # The profile enables ktlint with its default commands, so ktlint's lint
  # command stays off: the fixture with a rule `ktlint -F` cannot fix passes
  # both. A repository opts into lint with `commands: [format, lint]`.
  cp "$repo_root/tests/fixtures/violations/Naming.kt" Naming.kt
  expect_format_success ktlint Naming.kt
  expect_success ktlint Naming.kt
)

next_root="$test_root/profile-next"
(
  cd "$next_root"
  cp "$repo_root/tests/fixtures/violations/svgo.svg" optimize.svg
  expect_format_failure svgo optimize.svg
  trunk fmt --no-progress --filter=svgo optimize.svg
  expect_format_success svgo optimize.svg

  cp "$repo_root/tests/fixtures/violations/tailwind.jsx" tailwind.jsx
  expect_format_failure prettier tailwind.jsx
  cp "$repo_root/tests/fixtures/clean/tailwind.jsx" tailwind.jsx
  expect_format_success prettier tailwind.jsx
)

# A consumer's own runtime pin overrides the plugin's, and `trunk init` against
# trunk-io/plugins v1.11.0 writes node@22.16.0, below the minimum that cspell 10
# accepts. cspell then stops before it reads a file and exits 1, the code it
# also uses for findings. The fork's definition must report that as a tool
# failure: the definition before v1.11.0-fork.5 accepted exit code 1 and
# printed "No issues" for this misspelled file.
low_node_root="$test_root/low-node"
initialize_repository "$low_node_root"
mkdir -p "$low_node_root/.trunk"
apply_profile baseline "$low_node_root/.trunk/trunk.yaml"
sed -i.bak -e 's/^\([[:space:]]*- node@\).*$/\122.16.0/' "$low_node_root/.trunk/trunk.yaml"
rm "$low_node_root/.trunk/trunk.yaml.bak"
(
  cd "$low_node_root"
  trunk plugins add "$plugin_root" --id="$plugin_id" --no-progress
  cp "$repo_root/tests/fixtures/violations/cspell.md" spell.md
  expect_tool_failure cspell spell.md "Unsupported NodeJS version (22.16.0)"
)

printf 'Plugin and profile verification passed.\n'
