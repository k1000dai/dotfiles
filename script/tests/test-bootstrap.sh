#!/usr/bin/env bash
# Isolated regression tests: no network, installers, or changes to the real HOME.
# Mocks and configuration variables are consumed by the sourced library.
# shellcheck disable=SC2034,SC2329
set -euo pipefail

if [[ "${1:-}" != --isolated ]]; then
  test_root="$(mktemp -d)"
  trap 'rm -rf "$test_root"' EXIT
  mkdir -p "$test_root/home" "$test_root/tmp"
  env -i HOME="$test_root/home" TMPDIR="$test_root/tmp" \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin \
    /bin/bash "$0" --isolated "$test_root"
  exit
fi

TEST_ROOT="$2"
BOOTSTRAP_LIB="$(cd -- "$(dirname -- "$0")/../lib" && pwd)/bootstrap-common.sh"
export TEST_ROOT BOOTSTRAP_LIB
# shellcheck source=/dev/null
source "$BOOTSTRAP_LIB"

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
pass() { printf 'PASS: %s\n' "$*"; }
assert_calls() {
  [[ "$(cat "$TEST_ROOT/calls")" == "$1" ]] || fail "unexpected command: $(cat "$TEST_ROOT/calls")"
}
stub_binary() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<STUB
#!/bin/bash
printf '%s:%s\n' '$2' "\$*" >> "\${TEST_ROOT}/calls"
exit ${3:-0}
STUB
  chmod +x "$1"
}

# Exercise the actual download wrapper, including a failing installer under -e.
curl() {
  while [[ "$1" != -o ]]; do shift; done
  printf '%s\n' "$2" > "$TEST_ROOT/download-path"
  printf 'exit %s\n' "${INSTALLER_STATUS:-0}" > "$2"
  return "${DOWNLOAD_STATUS:-0}"
}
export -f curl
for outcome in success download-failure installer-failure; do
  download_status=0 installer_status=0 expected_status=0
  case "$outcome" in
    download-failure) download_status=22 expected_status=1 ;;
    installer-failure) installer_status=17 expected_status=17 ;;
  esac
  status=0
  # The child shell evaluates these variable references.
  # shellcheck disable=SC2016
  env DOWNLOAD_STATUS="$download_status" INSTALLER_STATUS="$installer_status" \
    /bin/bash -ec '
      source "$BOOTSTRAP_LIB"
      trap '\''printf "caller-exit\n" >> "$TEST_ROOT/traps"'\'' EXIT
      trap '\''printf "caller-return\n" >> "$TEST_ROOT/traps"'\'' RETURN
      before=$(trap -p EXIT RETURN)
      safe_curl_run https://example.invalid/installer test
      [[ "$(trap -p EXIT RETURN)" == "$before" ]]
    ' || status=$?
  [[ "$status" == "$expected_status" ]] || fail "$outcome returned $status"
  [[ ! -e "$(cat "$TEST_ROOT/download-path")" ]] || fail "$outcome left installer behind"
  [[ "$(tail -n 1 "$TEST_ROOT/traps")" == caller-exit ]] || fail "caller EXIT trap lost"
  pass "download cleanup and trap isolation: $outcome"
done

# Keep PATH shadows executable so accidentally dispatching to them is observable.
stub_binary "$TEST_ROOT/shadow/herdr" shadow-herdr
stub_binary "$TEST_ROOT/shadow/claude" shadow-claude
PATH="$TEST_ROOT/shadow:$PATH"
export PATH
(
  safe_curl_run() {
    printf 'installer:%s:%s\n' "$2" "$HERDR_INSTALL_DIR" >> "$TEST_ROOT/calls"
    [[ ":$PATH:" == *":$HERDR_INSTALL_DIR:"* ]] || fail "installer directory missing from PATH"
  }
  : > "$TEST_ROOT/calls"
  sync_herdr update
  assert_calls "installer:herdr:$HOME/.local/bin"
  pass 'herdr installs at managed path despite PATH shadow'

  HERDR_INSTALL_DIR="$TEST_ROOT/custom tools"
  : > "$TEST_ROOT/calls"
  sync_herdr update
  assert_calls "installer:herdr:$HERDR_INSTALL_DIR"
  stub_binary "$HERDR_INSTALL_DIR/herdr" managed-herdr
  : > "$TEST_ROOT/calls"
  sync_herdr update
  assert_calls 'managed-herdr:update'
  pass 'herdr honors custom install directory for install and update'

  rm "$HERDR_INSTALL_DIR/herdr"
  ln -s "$TEST_ROOT/shadow/herdr" "$HERDR_INSTALL_DIR/herdr"
  : > "$TEST_ROOT/calls"
  sync_herdr update
  assert_calls "installer:herdr:$HERDR_INSTALL_DIR"
  pass 'herdr never self-updates a package-manager symlink'

  : > "$TEST_ROOT/calls"
  SKIP_TOOL_INSTALL=1 sync_herdr update
  assert_calls ''
  # Restore the real wrapper to verify DRY_RUN suppresses downloads as well.
  # shellcheck source=/dev/null
  source "$BOOTSTRAP_LIB"
  curl() { fail 'dry run downloaded an installer'; }
  DRY_RUN=1 sync_herdr update > "$TEST_ROOT/dry-install"
  [[ ! -s "$TEST_ROOT/calls" ]] || fail 'dry run executed herdr'
  rm "$HERDR_INSTALL_DIR/herdr"
  stub_binary "$HERDR_INSTALL_DIR/herdr" managed-herdr
  DRY_RUN=1 sync_herdr update > "$TEST_ROOT/dry-update"
  [[ ! -s "$TEST_ROOT/calls" ]] || fail 'dry run updated herdr'
  pass 'herdr skip and dry-run suppress execution'

  stub_binary "$HERDR_INSTALL_DIR/herdr" failed-herdr 23
  safe_curl_run() { fail 'failed update fell back to installer'; }
  status=0
  sync_herdr update || status=$?
  [[ "$status" == 23 ]] || fail "herdr update failure was masked: $status"
  assert_calls 'failed-herdr:update'
  pass 'herdr update failure propagates without reinstalling'
)

# T3 Code: installer for a missing or symlinked launcher, `t3 update` (never
# --yes, which would restart the service mid-turn) for the managed launcher.
(
  unset T3CODE_INSTALL_BIN_DIR
  stub_binary "$TEST_ROOT/shadow/t3" shadow-t3
  safe_curl_run() {
    printf 'installer:%s:%s\n' "$2" "$T3CODE_INSTALL_BIN_DIR" >> "$TEST_ROOT/calls"
    [[ ":$PATH:" == *":$T3CODE_INSTALL_BIN_DIR:"* ]] || fail "launcher directory missing from PATH"
  }
  : > "$TEST_ROOT/calls"
  sync_t3code setup
  assert_calls ''
  sync_t3code update
  assert_calls "installer:t3code:$HOME/.local/bin"
  pass 't3 setup keeps a PATH copy; update installs at the managed path'

  T3CODE_INSTALL_BIN_DIR="$TEST_ROOT/t3 tools"
  mkdir -p "$T3CODE_INSTALL_BIN_DIR"
  ln -s "$TEST_ROOT/shadow/t3" "$T3CODE_INSTALL_BIN_DIR/t3"
  : > "$TEST_ROOT/calls"
  sync_t3code update
  assert_calls "installer:t3code:$T3CODE_INSTALL_BIN_DIR"
  rm "$T3CODE_INSTALL_BIN_DIR/t3"
  stub_binary "$T3CODE_INSTALL_BIN_DIR/t3" managed-t3
  : > "$TEST_ROOT/calls"
  sync_t3code update
  assert_calls 'managed-t3:update'
  pass 't3 updates only the managed launcher, without --yes'

  : > "$TEST_ROOT/calls"
  SKIP_TOOL_INSTALL=1 sync_t3code update
  DRY_RUN=1 sync_t3code update > "$TEST_ROOT/dry-t3"
  assert_calls ''
  pass 't3 skip and dry-run suppress execution'

  stub_binary "$T3CODE_INSTALL_BIN_DIR/t3" failed-t3 23
  status=0
  sync_t3code update || status=$?
  [[ "$status" == 23 ]] || fail "t3 update failure was masked: $status"
  assert_calls 'failed-t3:update'
  pass 't3 update failure propagates without reinstalling'

  rm "$T3CODE_INSTALL_BIN_DIR/t3"
  current_os() { printf 'Darwin\n'; }
  uname() { printf 'x86_64\n'; }
  safe_curl_run() { fail 'installer ran on Intel macOS'; }
  sync_t3code update
  pass 't3 is skipped on Intel macOS instead of failing the bootstrap'
)

# uv and pixi come from their official installers on both backends; a copy in a
# package manager's store is kept by setup but never asked to self-update.
(
  safe_curl_run() {
    printf 'installer:%s:%s:%s\n' "$2" "${UV_INSTALL_DIR:-}${PIXI_BIN_DIR:-}" \
      "${UV_NO_MODIFY_PATH:-}${PIXI_NO_PATH_UPDATE:-}" >> "$TEST_ROOT/calls"
  }
  stub_binary "$TEST_ROOT/store/uv" store-uv
  stub_binary "$TEST_ROOT/store/pixi" store-pixi
  for spec in "uv:$HOME/.local/bin:self update" "pixi:$HOME/.pixi/bin:self-update"; do
    IFS=: read -r tool dir update_args <<< "$spec"
    rm -f "$dir/$tool"
    : > "$TEST_ROOT/calls"
    "sync_$tool" setup
    assert_calls "installer:$tool:$dir:1"
    [[ ":$PATH:" == *":$dir:"* ]] || fail "$tool directory missing from PATH"

    stub_binary "$dir/$tool" "managed-$tool"
    : > "$TEST_ROOT/calls"
    "sync_$tool" setup
    assert_calls ''
    "sync_$tool" update
    assert_calls "managed-$tool:$update_args"

    rm "$dir/$tool"
    ln -s "$TEST_ROOT/store/$tool" "$dir/$tool"
    : > "$TEST_ROOT/calls"
    "sync_$tool" update
    assert_calls "installer:$tool:$dir:1"

    : > "$TEST_ROOT/calls"
    SKIP_TOOL_INSTALL=1 "sync_$tool" update
    assert_calls ''
    rm "$dir/$tool"
    pass "$tool installs via curl, keeps it on setup, and self-updates on update"
  done
)

(
  safe_curl_run() { printf 'installer:%s\n' "$2" >> "$TEST_ROOT/calls"; }
  : > "$TEST_ROOT/calls"
  sync_claude_code update
  assert_calls 'installer:claude-code'
  stub_binary "$HOME/.local/bin/claude" managed-claude
  : > "$TEST_ROOT/calls"
  sync_claude_code update
  assert_calls 'managed-claude:update'
  stub_binary "$HOME/.local/bin/claude" failed-claude 19
  : > "$TEST_ROOT/calls"
  status=0
  sync_claude_code update || status=$?
  [[ "$status" == 19 ]] || fail "Claude update failure was masked: $status"
  assert_calls 'failed-claude:update'
  pass 'Claude uses managed path and propagates update failures'
)

(
  current_os() { printf 'Linux\n'; }
  TIMESTAMP=regression
  mkdir -p "$HOME/.claude/hooks" "$HOME/.agents/skills/keep-me" "$HOME/.config/herdr"
  printf 'old instructions\n' > "$HOME/.codex-old"
  mkdir -p "$HOME/.codex"
  cp "$HOME/.codex-old" "$HOME/.codex/AGENTS.md"
  printf 'runtime state\n' > "$HOME/.config/herdr/runtime"
  setup_links > /dev/null 2>&1
  for mapping in \
    '.codex/AGENTS.md:config/codex/AGENTS.md' \
    '.claude/CLAUDE.md:config/claude/CLAUDE.md' \
    '.claude/skills:config/ai-agents/skills' \
    '.agents/skills/sanitize-artifacts:config/ai-agents/skills/sanitize-artifacts' \
    '.claude/hooks/herdr-agent-state.sh:config/claude/hooks/herdr-agent-state.sh' \
    '.claude/hooks/pre-commit-stop.sh:config/claude/hooks/pre-commit-stop.sh'; do
    [[ "$(readlink "$HOME/${mapping%%:*}")" == "$REPO_ROOT/${mapping#*:}" ]] || fail "wrong link: $mapping"
  done
  cmp "$HOME/.codex-old" "$HOME/.codex/AGENTS.md.bak.regression"
  [[ ! -L "$HOME/.claude/settings.json" ]] || fail 'Claude settings linked back to shared source'
  [[ -d "$HOME/.agents/skills/keep-me" ]] || fail 'unmanaged skill lost'
  [[ ! -L "$HOME/.config/herdr" && -f "$HOME/.config/herdr/runtime" ]] || fail 'herdr state replaced'
  setup_links > /dev/null 2>&1
  cmp "$HOME/.codex-old" "$HOME/.codex/AGENTS.md.bak.regression"
  pass 'Linux links preserve backups, runtime state, and unmanaged skills on rerun'
)

(
  seed_codex_config > /dev/null 2>&1
  cmp "$REPO_ROOT/config/codex/config.toml" "$HOME/.codex/config.toml"
  [[ ! -L "$HOME/.codex/config.toml" ]] || fail 'codex config linked instead of copied'
  printf 'model = "local"\n' > "$HOME/.codex/config.toml"
  seed_codex_config > /dev/null 2>&1
  [[ "$(cat "$HOME/.codex/config.toml")" == 'model = "local"' ]] || fail 'existing codex config replaced'
  pass 'codex config is seeded once and never overwritten'
)

# A fresh setup installs missing CLIs once; applying it again neither updates
# them nor migrates a working legacy npm installation.
(
  PATH=/usr/bin:/bin:/usr/sbin:/sbin
  unset HERDR_INSTALL_DIR
  rm "$HOME/.local/bin/claude"
  safe_curl_run() {
    local tool="$2"
    [[ "$tool" != claude-code ]] || tool=claude
    printf 'installer:%s\n' "$tool" >> "$TEST_ROOT/calls"
    stub_binary "$HOME/.local/bin/$tool" "$tool"
  }
  : > "$TEST_ROOT/calls"
  sync_claude_code setup
  sync_codex setup
  sync_herdr setup
  assert_calls 'installer:claude
installer:codex
installer:herdr'

  : > "$TEST_ROOT/calls"
  sync_claude_code setup
  sync_codex setup
  sync_herdr setup
  assert_calls ''
  pass 'setup installs missing CLIs and keeps installed versions on rerun'

  for spec in 'claude:@anthropic-ai/claude-code' 'codex:@openai/codex'; do
    tool="${spec%%:*}"
    package="${spec#*:}"
    legacy_dir="$HOME/.local/lib/node_modules/$package"
    mkdir -p "$legacy_dir"
    stub_binary "$legacy_dir/cli" "legacy-$tool"
    rm "$HOME/.local/bin/$tool"
    ln -s "$legacy_dir/cli" "$HOME/.local/bin/$tool"
  done
  npm() { fail 'setup migrated a legacy npm CLI'; }
  : > "$TEST_ROOT/calls"
  sync_claude_code setup
  sync_codex setup
  assert_calls ''
  [[ -L "$HOME/.local/bin/claude" && -L "$HOME/.local/bin/codex" ]] || fail 'setup replaced legacy CLI links'
  pass 'setup preserves usable legacy npm CLIs without migration'

  # A PATH installation also counts, even when the managed destination is empty.
  rm "$HOME/.local/bin/claude" "$HOME/.local/bin/codex" "$HOME/.local/bin/herdr"
  PATH="$TEST_ROOT/shadow:$PATH"
  stub_binary "$TEST_ROOT/shadow/codex" shadow-codex
  : > "$TEST_ROOT/calls"
  sync_claude_code setup
  sync_codex setup
  sync_herdr setup
  assert_calls ''
  pass 'setup preserves CLIs supplied by another package manager'

  # Codex still uses its installer on update, even with another CLI on PATH.
  npm() { printf 'npm:%s\n' "$*" >> "$TEST_ROOT/calls"; }
  : > "$TEST_ROOT/calls"
  sync_codex update
  [[ "$(tail -n 1 "$TEST_ROOT/calls")" == installer:codex ]] || fail 'Codex update missed installer'
  pass 'Codex update still runs the official installer'
)

(
  NPM_GLOBAL_PREFIX="$TEST_ROOT/npm prefix"
  NPM_GLOBAL_MANIFEST="$TEST_ROOT/npm-packages.txt"
  mkdir -p "$NPM_GLOBAL_PREFIX/lib/node_modules/czg" "$NPM_GLOBAL_PREFIX/lib/node_modules/@scope/installed"
  printf '{}\n' > "$NPM_GLOBAL_PREFIX/lib/node_modules/czg/package.json"
  printf '{}\n' > "$NPM_GLOBAL_PREFIX/lib/node_modules/@scope/installed/package.json"
  printf 'czg\n@scope/installed\nmissing\n@scope/missing\n' > "$NPM_GLOBAL_MANIFEST"
  npm() { printf 'npm:%s\n' "$*" >> "$TEST_ROOT/calls"; }
  : > "$TEST_ROOT/calls"
  sync_npm_global_packages setup
  assert_calls "npm:install -g --prefix $NPM_GLOBAL_PREFIX missing @scope/missing"
  : > "$TEST_ROOT/calls"
  sync_npm_global_packages update
  assert_calls "npm:install -g --prefix $NPM_GLOBAL_PREFIX czg @scope/installed missing @scope/missing"
  pass 'npm setup installs only missing bare packages; update refreshes all'

  printf 'czg@2.0.0\n@scope/installed@^2\n' > "$NPM_GLOBAL_MANIFEST"
  : > "$TEST_ROOT/calls"
  sync_npm_global_packages setup
  assert_calls "npm:install -g --prefix $NPM_GLOBAL_PREFIX czg@2.0.0 @scope/installed@^2"
  pass 'npm setup applies explicitly configured versions and ranges'

  printf 'czg\n@scope/installed\n' > "$NPM_GLOBAL_MANIFEST"
  : > "$TEST_ROOT/calls"
  sync_npm_global_packages setup
  assert_calls ''
  pass 'npm setup does nothing when all configured packages are present'
)

(
  nvim() { printf 'nvim:%s\n' "$*" >> "$TEST_ROOT/calls"; }
  : > "$TEST_ROOT/calls"
  sync_neovim_plugins setup
  assert_calls 'nvim:--headless +Lazy! install +qa'
  : > "$TEST_ROOT/calls"
  sync_neovim_plugins update
  assert_calls 'nvim:--headless +Lazy! sync +qa'
  pass 'Neovim setup installs missing plugins; update syncs newer revisions'
)

# Run both public entrypoints with a mocked Linux platform and inert tool stubs.
# DRY_RUN must prevent all commands below from actually running.
uname() { printf 'Linux\n'; }
# Avoid sourcing the host's /nix profile while running the real entrypoints.
nix() { fail 'nix executed during pixi dry run'; }
pixi() { fail 'pixi executed during dry run'; }
uv() { fail 'uv executed during dry run'; }
npm() { fail 'npm executed during dry run'; }
nvim() { fail 'nvim executed during dry run'; }
curl() { fail 'network accessed during dry run'; }
export -f uname nix pixi uv npm nvim curl fail
mkdir -p "$TEST_ROOT/dry-home"
for entrypoint in setup update; do
  env HOME="$TEST_ROOT/dry-home" BOOTSTRAP_BACKEND=pixi DRY_RUN=1 \
    /bin/bash "$REPO_ROOT/script/$entrypoint.sh" > "$TEST_ROOT/$entrypoint.log" 2>&1
  [[ -z "$(ls -A "$TEST_ROOT/dry-home")" ]] || fail "$entrypoint dry run changed HOME"
  grep -q 'pixi global sync' "$TEST_ROOT/$entrypoint.log" || fail "$entrypoint missed pixi sync"
  grep -q 'sync-claude-settings.sh' "$TEST_ROOT/$entrypoint.log" || fail "$entrypoint missed Claude settings sync"
  if [[ "$entrypoint" == setup ]]; then
    grep -q 'Keeping installed herdr' "$TEST_ROOT/$entrypoint.log" || fail 'setup replaced the PATH herdr'
    grep -q 'Keeping installed t3' "$TEST_ROOT/$entrypoint.log" || fail 'setup replaced the PATH t3'
    grep -q 'Keeping installed uv' "$TEST_ROOT/$entrypoint.log" || fail 'setup replaced the PATH uv'
  else
    grep -q 'herdr.dev/install.sh' "$TEST_ROOT/$entrypoint.log" || fail 'update missed herdr'
    grep -q 't3.codes/install.sh' "$TEST_ROOT/$entrypoint.log" || fail 'update missed t3'
    grep -q 'astral.sh/uv/install.sh' "$TEST_ROOT/$entrypoint.log" || fail 'update missed uv'
    grep -q 'pixi.sh/install.sh' "$TEST_ROOT/$entrypoint.log" || fail 'update missed pixi'
  fi
  pass "$entrypoint pixi dry run on mocked Linux"
done

# Nix setup must pass the locked-input guard and never invoke flake update.
# These are actual entrypoints with all execution suppressed by DRY_RUN.
home-manager() { fail 'Home Manager executed during dry run'; }
export -f home-manager
for entrypoint in setup update; do
  env HOME="$TEST_ROOT/dry-home" BOOTSTRAP_BACKEND=nix DRY_RUN=1 \
    /bin/bash "$REPO_ROOT/script/$entrypoint.sh" > "$TEST_ROOT/nix-$entrypoint.log" 2>&1
  [[ -z "$(ls -A "$TEST_ROOT/dry-home")" ]] || fail "$entrypoint nix dry run changed HOME"
  grep -q -- '--no-update-lock-file' "$TEST_ROOT/nix-$entrypoint.log" || fail "$entrypoint allowed implicit relocking"
  if [[ "$entrypoint" == setup ]]; then
    if grep -q 'flake update' "$TEST_ROOT/nix-$entrypoint.log"; then
      fail 'setup updates flake inputs'
    fi
  else
    grep -q 'flake update nixpkgs' "$TEST_ROOT/nix-$entrypoint.log" || fail 'update missed flake update'
    grep -q 'claude.ai/install.sh' "$TEST_ROOT/nix-$entrypoint.log" || fail 'nix update did not propagate update mode to CLI sync'
    grep -q 'astral.sh/uv/install.sh' "$TEST_ROOT/nix-$entrypoint.log" || fail 'nix update missed uv'
    grep -q 'pixi.sh/install.sh' "$TEST_ROOT/nix-$entrypoint.log" || fail 'nix update missed pixi'
  fi
  pass "$entrypoint nix dry run uses the intended lock and CLI behavior"
done

# Auto update must never ask to install nix, even when install is opted in.
(
  source_nix_profile() { :; }
  ensure_nix_command() { return 1; }
  confirm_install_nix() { fail 'update prompted to install nix'; }
  current_os() { printf 'Linux\n'; }
  BOOTSTRAP_BACKEND=auto INSTALL_NIX=1
  [[ "$(resolve_backend update)" == pixi ]] || fail 'update did not choose pixi'
  pass 'update never prompts to install nix'
)
