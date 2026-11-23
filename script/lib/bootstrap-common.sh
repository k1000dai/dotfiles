#!/usr/bin/env bash

# shellcheck shell=bash

SCRIPT_LIB_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_DIR="$(cd -- "${SCRIPT_LIB_DIR}/.." && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

TIMESTAMP="${TIMESTAMP:-$(date '+%Y%m%d-%H%M%S')}"
DRY_RUN="${DRY_RUN:-0}"
SKIP_TOOL_INSTALL="${SKIP_TOOL_INSTALL:-0}"
SKIP_PIXI_SYNC="${SKIP_PIXI_SYNC:-0}"
BOOTSTRAP_BACKEND="${BOOTSTRAP_BACKEND:-auto}"
INSTALL_NIX="${INSTALL_NIX:-ask}"
NPM_GLOBAL_MANIFEST="${REPO_ROOT}/config/npm/npm-global-packages.txt"
NPM_GLOBAL_PREFIX="${HOME}/.local"

log() {
  printf '[%s] %s\n' "${SCRIPT_NAME:-bootstrap}" "$*" >&2
}

run() {
  if [[ "${DRY_RUN}" == "1" ]]; then
    printf '[dry-run]'
    printf ' %q' "$@"
    printf '\n'
    return 0
  fi

  "$@"
}

run_shell() {
  local command="$1"

  if [[ "${DRY_RUN}" == "1" ]]; then
    printf '[dry-run] %s\n' "$command"
    return 0
  fi

  bash -c "$command"
}

safe_curl_run() (
  local url="$1"
  local label="$2"
  shift 2

  if [[ "${DRY_RUN}" == "1" ]]; then
    printf '[dry-run] curl -fsSL %s | bash %s\n' "$url" "$*"
    return 0
  fi

  # This subshell owns the variable: Bash 3.2 unwinds function locals before
  # running EXIT traps after an errexit, so a local would lose the path.
  installer_tmpfile="$(mktemp)" || return 1
  # Keep cleanup local to this invocation, including installer failures under
  # set -e. A RETURN trap would leak into the caller and miss that exit path.
  trap 'rm -f "$installer_tmpfile"' EXIT

  if ! curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 "$url" -o "$installer_tmpfile"; then
    log "Failed to download ${label} installer from ${url}"
    return 1
  fi

  log "Downloaded ${label} installer ($(wc -c < "$installer_tmpfile" | tr -d ' ') bytes)"
  bash "$installer_tmpfile" "$@"
)

ensure_path() {
  case ":${PATH}:" in
    *":$1:"*) ;;
    *)
      PATH="$1:${PATH}"
      export PATH
      ;;
  esac
}

# Applying configuration keeps any usable installation, including one supplied
# by another package manager. Only update migrates or upgrades existing tools.
keep_installed_tool() {
  local mode="$1"
  local command_name="$2"
  local managed_path="$3"

  if [[ "${mode}" == "setup" ]] \
    && { [[ -x "${managed_path}" ]] || command -v "${command_name}" >/dev/null 2>&1; }
  then
    log "Keeping installed ${command_name}; use update.sh to update it"
    return 0
  fi

  return 1
}

current_os() {
  uname -s
}

flake_target() {
  case "$(current_os)" in
    Darwin)
      printf '%s\n' "kohei"
      ;;
    Linux)
      printf '%s\n' "kohei-linux"
      ;;
    *)
      log "Unsupported OS: $(current_os)"
      return 1
      ;;
  esac
}

pixi_manifest_source() {
  case "$(current_os)" in
    Linux)
      printf '%s\n' "${REPO_ROOT}/config/pixi/manifests/pixi-global-linux.toml"
      ;;
    *)
      log "Unsupported OS for pixi manifest: $(current_os)"
      return 1
      ;;
  esac
}

pixi_backend_supported() {
  case "$(current_os)" in
    Linux)
      return 0
      ;;
    Darwin)
      log "pixi backend is not supported on macOS in this repository; use nix/home-manager instead"
      return 1
      ;;
    *)
      log "Unsupported OS for pixi backend: $(current_os)"
      return 1
      ;;
  esac
}

npm_global_prefix() {
  printf '%s\n' "${NPM_GLOBAL_PREFIX}"
}

source_nix_profile() {
  local profile_script

  if command -v nix >/dev/null 2>&1; then
    return 0
  fi

  for profile_script in \
    "${HOME}/.nix-profile/etc/profile.d/nix.sh" \
    "/nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh"
  do
    if [[ -r "${profile_script}" ]]; then
      # shellcheck disable=SC1090
      . "${profile_script}"
      break
    fi
  done
}

ensure_nix_command() {
  source_nix_profile
  command -v nix >/dev/null 2>&1
}

ensure_home_manager_command() {
  source_nix_profile
  command -v home-manager >/dev/null 2>&1
}

nix_cmd() {
  run nix --extra-experimental-features "nix-command flakes" "$@"
}

home_manager_cmd() {
  run home-manager --extra-experimental-features "nix-command flakes" "$@"
}

has_sudo() {
  command -v sudo >/dev/null 2>&1
}

can_use_sudo_non_interactively() {
  has_sudo && sudo -n true >/dev/null 2>&1
}

has_interactive_tty() {
  [[ -t 0 && -t 1 ]]
}

linux_has_systemd() {
  [[ -d /run/systemd/system ]] || command -v systemctl >/dev/null 2>&1
}

linux_selinux_disabled() {
  local selinux_state=""

  if [[ ! -e /sys/fs/selinux/enforce ]] \
    && ! command -v getenforce >/dev/null 2>&1 \
    && ! command -v sestatus >/dev/null 2>&1
  then
    return 0
  fi

  if command -v getenforce >/dev/null 2>&1; then
    selinux_state="$(getenforce 2>/dev/null || true)"
  elif command -v sestatus >/dev/null 2>&1; then
    selinux_state="$(sestatus 2>/dev/null | awk -F': *' '/SELinux status:/ { print $2; exit }')"
  elif [[ -r /sys/fs/selinux/enforce ]]; then
    case "$(cat /sys/fs/selinux/enforce 2>/dev/null || true)" in
      0)
        selinux_state="disabled"
        ;;
      1)
        selinux_state="enabled"
        ;;
    esac
  fi

  case "${selinux_state}" in
    Disabled|disabled)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

can_install_nix_multi_user() {
  case "$(current_os)" in
    Darwin)
      if ! has_sudo; then
        log "sudo is required for multi-user nix on macOS; falling back to pixi"
        return 1
      fi
      ;;
    Linux)
      if ! has_sudo; then
        log "sudo is required for multi-user nix on Linux; falling back to pixi"
        return 1
      fi

      if ! linux_has_systemd; then
        log "multi-user nix requires systemd on Linux; falling back to pixi"
        return 1
      fi

      if ! linux_selinux_disabled; then
        log "multi-user nix requires SELinux to be disabled on Linux; falling back to pixi"
        return 1
      fi
      ;;
    *)
      log "Unsupported OS for nix installation: $(current_os)"
      return 1
      ;;
  esac

  if has_interactive_tty; then
    return 0
  fi

  if can_use_sudo_non_interactively; then
    return 0
  fi

  log "multi-user nix needs interactive sudo or passwordless sudo; falling back to pixi"
  return 1
}

sync_uv() {
  local mode="${1:-setup}"
  local install_dir="${HOME}/.local/bin"
  local uv_bin="${install_dir}/uv"

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping uv standalone installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  if keep_installed_tool "${mode}" uv "${uv_bin}"; then
    return 0
  fi

  # Astral's standalone installer puts uv/uvx into ~/.local/bin on both
  # backends (not nixpkgs or pixi global). The shell rc files manage PATH, so
  # keep the installer away from the profiles.
  ensure_path "${install_dir}"

  # `uv self update` only works for installer-managed binaries; a symlink into
  # a package manager's store gets a standalone copy instead.
  if [[ -x "${uv_bin}" && ! -L "${uv_bin}" ]]; then
    log "Updating uv via uv self update"
    run "${uv_bin}" self update
  else
    log "Installing uv into ${install_dir} via official standalone installer"
    UV_INSTALL_DIR="${install_dir}" UV_NO_MODIFY_PATH=1 \
      safe_curl_run 'https://astral.sh/uv/install.sh' 'uv'
  fi
}

sync_pixi() {
  local mode="${1:-setup}"
  local pixi_home="${HOME}/.pixi"
  local pixi_bin="${pixi_home}/bin/pixi"

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping pixi standalone installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  if keep_installed_tool "${mode}" pixi "${pixi_bin}"; then
    return 0
  fi

  # pixi's standalone installer puts pixi into ~/.pixi/bin on both backends.
  ensure_path "${pixi_home}/bin"

  if [[ -x "${pixi_bin}" && ! -L "${pixi_bin}" ]]; then
    log "Updating pixi via pixi self-update"
    run "${pixi_bin}" self-update
  else
    log "Installing pixi into ${pixi_home}/bin via official standalone installer"
    PIXI_HOME="${pixi_home}" PIXI_BIN_DIR="${pixi_home}/bin" PIXI_NO_PATH_UPDATE=1 \
      safe_curl_run 'https://pixi.sh/install.sh' 'pixi'
  fi
}

backup_target() {
  local target="$1"
  local backup_path="${target}.bak.${TIMESTAMP}"

  if [[ -e "${target}" || -L "${target}" ]]; then
    log "Backing up ${target} -> ${backup_path}"
    run mv "${target}" "${backup_path}"
  fi
}

link_path() {
  local source_path="$1"
  local target_path="$2"

  if [[ ! -e "${source_path}" && ! -L "${source_path}" ]]; then
    log "Skipping missing source: ${source_path}"
    return 0
  fi

  run mkdir -p "$(dirname "${target_path}")"

  if [[ -L "${target_path}" ]]; then
    local current_source
    current_source="$(readlink "${target_path}")"
    if [[ "${current_source}" == "${source_path}" ]]; then
      log "Link already exists: ${target_path}"
      return 0
    fi
  fi

  if [[ -e "${target_path}" || -L "${target_path}" ]]; then
    backup_target "${target_path}"
  fi

  log "Linking ${target_path} -> ${source_path}"
  run ln -s "${source_path}" "${target_path}"
}

# Copy a default config into place only when the target is absent. Used for
# files the tool itself rewrites, so later local changes are never replaced.
seed_path() {
  local source_path="$1"
  local target_path="$2"

  if [[ -e "${target_path}" || -L "${target_path}" ]]; then
    log "Keeping existing ${target_path}"
    return 0
  fi

  log "Seeding ${target_path} from ${source_path}"
  run mkdir -p "$(dirname "${target_path}")"
  run install -m 600 "${source_path}" "${target_path}"
}

# Codex stores project trust, desktop state, and hook hashes in config.toml,
# so the repository only provides its initial defaults.
seed_codex_config() {
  seed_path "${REPO_ROOT}/config/codex/config.toml" "${HOME}/.codex/config.toml"
}

# The Antigravity CLI records trusted workspaces and model choices in the same
# settings.json, so seed defaults once and leave the live file alone afterwards.
seed_antigravity_config() {
  seed_path "${REPO_ROOT}/config/antigravity/settings.json" "${HOME}/.gemini/antigravity-cli/settings.json"
}

sync_claude_settings() {
  TIMESTAMP="${TIMESTAMP}" run bash "${SCRIPT_LIB_DIR}/sync-claude-settings.sh" \
    "${REPO_ROOT}/config/claude/settings.json" "${HOME}/.claude/settings.json"
}

# config/claude/agents was removed; drop the link an older setup created so
# ~/.claude/agents does not dangle. Anything else at that path is left alone.
remove_legacy_claude_agents_link() {
  local target="${HOME}/.claude/agents"

  if [[ -L "${target}" && "$(readlink "${target}")" == "${REPO_ROOT}/config/claude/agents" ]]; then
    log "Removing obsolete link ${target}"
    run rm "${target}"
  fi
}

setup_links() {
  local manifest_source
  manifest_source="$(pixi_manifest_source)"

  link_path "${REPO_ROOT}/.bashrc" "${HOME}/.bashrc"
  link_path "${REPO_ROOT}/.gitconfig" "${HOME}/.gitconfig"
  link_path "${REPO_ROOT}/.tmux.conf" "${HOME}/.tmux.conf"
  link_path "${REPO_ROOT}/.zshrc" "${HOME}/.zshrc"
  link_path "${REPO_ROOT}/.zshrc.d" "${HOME}/.zshrc.d"
  link_path "${REPO_ROOT}/.zsh/git-prompt.sh" "${HOME}/.zsh/git-prompt.sh"
  link_path "${REPO_ROOT}/config/codex/AGENTS.md" "${HOME}/.codex/AGENTS.md"
  link_path "${REPO_ROOT}/config/codex/pets" "${HOME}/.codex/pets"
  link_path "${REPO_ROOT}/config/codex/subagent.config.toml" "${HOME}/.codex/subagent.config.toml"
  link_path "${REPO_ROOT}/config/claude/CLAUDE.md" "${HOME}/.claude/CLAUDE.md"
  remove_legacy_claude_agents_link
  link_path "${REPO_ROOT}/config/ai-agents/skills" "${HOME}/.claude/skills"
  link_path "${REPO_ROOT}/config/ai-agents/skills/sanitize-artifacts" "${HOME}/.agents/skills/sanitize-artifacts"
  link_path "${REPO_ROOT}/config/claude/hooks/herdr-agent-state.sh" "${HOME}/.claude/hooks/herdr-agent-state.sh"
  link_path "${REPO_ROOT}/config/claude/hooks/pre-commit-stop.sh" "${HOME}/.claude/hooks/pre-commit-stop.sh"

  link_path "${REPO_ROOT}/config/nvim" "${HOME}/.config/nvim"
  link_path "${REPO_ROOT}/config/lazygit" "${HOME}/.config/lazygit"
  link_path "${REPO_ROOT}/config/ghostty" "${HOME}/.config/ghostty"
  # link the file only: ~/.config/herdr also holds runtime state (sockets, logs)
  link_path "${REPO_ROOT}/config/herdr/config.toml" "${HOME}/.config/herdr/config.toml"
  link_path "${manifest_source}" "${HOME}/.pixi/manifests/pixi-global.toml"

  case "$(current_os)" in
    Darwin)
      link_path "${REPO_ROOT}/config/yabai" "${HOME}/.config/yabai"
      link_path "${REPO_ROOT}/config/skhd" "${HOME}/.config/skhd"
      ;;
    Linux)
      :
      ;;
    *)
      log "Unsupported OS for platform-specific links: $(current_os)"
      ;;
  esac
}

sync_pixi_global() {
  if [[ "${SKIP_PIXI_SYNC}" == "1" ]]; then
    log "Skipping pixi global sync because SKIP_PIXI_SYNC=1"
    return 0
  fi

  log "Syncing pixi global environments from ${HOME}/.pixi/manifests/pixi-global.toml"
  run pixi global sync
  run pixi global list
}

sync_neovim_plugins() {
  local mode="${1:-setup}"
  local operation=install

  if [[ "${SKIP_PIXI_SYNC}" == "1" ]]; then
    log "Skipping Neovim plugin sync because SKIP_PIXI_SYNC=1"
    return 0
  fi

  if ! command -v nvim >/dev/null 2>&1; then
    log "Skipping Neovim plugin sync because nvim is not available on PATH"
    return 0
  fi

  if [[ "${mode}" == "update" ]]; then
    operation=sync
  fi
  log "Applying Neovim plugins with lazy.nvim (${operation})"
  if ! run nvim --headless "+Lazy! ${operation}" +qa; then
    log "Neovim plugin sync failed; continuing without blocking setup"
  fi
}

sync_npm_global_packages() {
  local mode="${1:-setup}"
  local prefix
  local package_spec
  local packages=()

  if [[ ! -r "${NPM_GLOBAL_MANIFEST}" ]]; then
    log "npm global manifest not found: ${NPM_GLOBAL_MANIFEST}; skipping"
    return 0
  fi

  prefix="$(npm_global_prefix)"
  while IFS= read -r package_spec || [[ -n "${package_spec}" ]]; do
    if [[ "${package_spec}" =~ ^[[:space:]]*($|#) ]]; then
      continue
    fi

    # Bare package names keep their installed version during setup. An explicit
    # version/tag/range is configuration to apply, so still pass it to npm.
    case "${package_spec}" in
      @*/*@*|[!@]*@*) ;;
      *)
        if [[ "${mode}" == "setup" && -f "${prefix}/lib/node_modules/${package_spec}/package.json" ]]; then
          log "Keeping installed npm package ${package_spec}"
          continue
        fi
        ;;
    esac
    packages+=("${package_spec}")
  done < "${NPM_GLOBAL_MANIFEST}"

  if [[ "${#packages[@]}" -eq 0 ]]; then
    log "No npm global packages need installation"
    return 0
  fi

  if ! command -v npm >/dev/null 2>&1; then
    log "npm is required to install npm global packages from ${NPM_GLOBAL_MANIFEST}"
    return 1
  fi

  run mkdir -p "${prefix}/bin"
  log "Syncing npm global packages into ${prefix}: ${packages[*]}"
  run npm install -g --prefix "${prefix}" "${packages[@]}"
}

sync_claude_code() {
  local mode="${1:-setup}"
  local prefix
  local legacy_pkg_dir
  local legacy_bin

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping claude-code native installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  prefix="$(npm_global_prefix)"
  legacy_pkg_dir="${prefix}/lib/node_modules/@anthropic-ai/claude-code"
  legacy_bin="${prefix}/bin/claude"

  if keep_installed_tool "${mode}" claude "${legacy_bin}"; then
    return 0
  fi

  # Anthropic ships a native installer at https://claude.ai/install.sh which
  # installs into ~/.local/bin/claude and is the officially recommended path.
  # If a previous npm-based install of @anthropic-ai/claude-code lingers, drop
  # it first so the symlink at ~/.local/bin/claude does not collide.
  if [[ -d "${legacy_pkg_dir}" ]] && command -v npm >/dev/null 2>&1; then
    log "Removing legacy npm-installed @anthropic-ai/claude-code from ${prefix}"
    run npm uninstall -g --prefix "${prefix}" @anthropic-ai/claude-code || true
  fi

  if [[ -L "${legacy_bin}" ]]; then
    local target
    target="$(readlink "${legacy_bin}" || true)"
    case "${target}" in
      *node_modules/@anthropic-ai/claude-code/*)
        log "Removing stale npm claude symlink at ${legacy_bin}"
        run rm -f "${legacy_bin}"
        hash -r
        ;;
    esac
  fi

  ensure_path "${HOME}/.local/bin"
  if [[ -x "${legacy_bin}" ]]; then
    log "Updating claude code via claude update"
    run "${legacy_bin}" update
  else
    log "Installing claude code via official native installer"
    safe_curl_run 'https://claude.ai/install.sh' 'claude-code'
  fi
}

sync_codex() {
  local mode="${1:-setup}"
  local prefix
  local legacy_pkg_dir
  local legacy_bin

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping codex standalone installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  prefix="$(npm_global_prefix)"
  legacy_pkg_dir="${prefix}/lib/node_modules/@openai/codex"
  legacy_bin="${prefix}/bin/codex"

  if keep_installed_tool "${mode}" codex "${legacy_bin}"; then
    return 0
  fi

  # OpenAI ships a standalone installer at https://chatgpt.com/codex/install.sh
  # which installs into ~/.local/bin/codex and is the officially recommended
  # path. If a previous npm-based install of @openai/codex lingers, drop it
  # first so the binary at ~/.local/bin/codex does not collide.
  if [[ -d "${legacy_pkg_dir}" ]] && command -v npm >/dev/null 2>&1; then
    log "Removing legacy npm-installed @openai/codex from ${prefix}"
    run npm uninstall -g --prefix "${prefix}" @openai/codex || true
  fi

  if [[ -L "${legacy_bin}" ]]; then
    local target
    target="$(readlink "${legacy_bin}" || true)"
    case "${target}" in
      *node_modules/@openai/codex/*)
        log "Removing stale npm codex symlink at ${legacy_bin}"
        run rm -f "${legacy_bin}"
        hash -r
        ;;
    esac
  fi

  # ~/.local/bin has to be on PATH before the installer runs: otherwise it
  # appends its own "Codex installer" PATH block to ~/.zprofile (or the other
  # shell profiles this repository manages).
  ensure_path "${HOME}/.local/bin"

  # The installer resolves the latest release and skips the download when it is
  # already installed, so it doubles as the update path. CODEX_NON_INTERACTIVE
  # keeps it from prompting ("Start Codex now?") during setup/update.
  log "Installing/updating codex via official standalone installer"
  CODEX_NON_INTERACTIVE=1 safe_curl_run 'https://chatgpt.com/codex/install.sh' 'codex'
}

sync_antigravity() {
  local mode="${1:-setup}"
  local agy_bin="${HOME}/.local/bin/agy"

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping antigravity CLI installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  if keep_installed_tool "${mode}" agy "${agy_bin}"; then
    return 0
  fi

  # Google ships a standalone installer at https://antigravity.google/cli/install.sh
  # which installs into ~/.local/bin/agy. Keep ~/.local/bin on PATH first so the
  # installer does not append its own PATH block to the shell profiles.
  ensure_path "${HOME}/.local/bin"

  # `agy update` only applies to the installer-managed binary, so check that
  # path explicitly rather than whatever `agy` resolves to on PATH. A symlink
  # into a package manager store is replaced by a standalone copy instead.
  if [[ -x "${agy_bin}" && ! -L "${agy_bin}" ]]; then
    log "Updating antigravity CLI via agy update"
    run "${agy_bin}" update
  else
    log "Installing antigravity CLI via official standalone installer"
    safe_curl_run 'https://antigravity.google/cli/install.sh' 'antigravity-cli'
  fi
}

sync_herdr() {
  local mode="${1:-setup}"
  local install_dir="${HERDR_INSTALL_DIR:-${HOME}/.local/bin}"
  local herdr_bin="${install_dir}/herdr"

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping herdr standalone installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  if keep_installed_tool "${mode}" herdr "${herdr_bin}"; then
    return 0
  fi

  # herdr ships a standalone installer at https://herdr.dev/install.sh which
  # installs into ~/.local/bin/herdr (override: HERDR_INSTALL_DIR). It is
  # non-interactive and does not touch shell profiles; it only warns when the
  # directory is missing from PATH, so make sure it is there first.
  ensure_path "${install_dir}"

  # `herdr update` is only meant for installer-managed binaries, so check the
  # installer path explicitly instead of whatever `herdr` resolves to on PATH
  # (a nix/brew copy could shadow it).
  # A symlink can point into a package manager's store; install a standalone
  # copy in that case instead of asking it to update the managed target.
  if [[ -x "${herdr_bin}" && ! -L "${herdr_bin}" ]]; then
    log "Updating herdr via herdr update"
    run "${herdr_bin}" update
  else
    log "Installing herdr via official standalone installer"
    HERDR_INSTALL_DIR="${install_dir}" safe_curl_run 'https://herdr.dev/install.sh' 'herdr'
  fi
}

sync_t3code() {
  local mode="${1:-setup}"
  local install_dir="${T3CODE_INSTALL_BIN_DIR:-${HOME}/.local/bin}"
  local t3_bin="${install_dir}/t3"

  if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
    log "Skipping T3 Code standalone installer because SKIP_TOOL_INSTALL=1"
    return 0
  fi

  if keep_installed_tool "${mode}" t3 "${t3_bin}"; then
    return 0
  fi

  # T3 Code ships a standalone installer at https://t3.codes/install.sh which
  # unpacks a release under ~/.t3/runtime/versions and writes a launcher script
  # to ~/.local/bin/t3 (override: T3CODE_INSTALL_BIN_DIR). It is non-interactive,
  # sets up no service or remote access, and does not touch shell profiles; it
  # only prints a PATH hint, so make sure the directory is there first.
  ensure_path "${install_dir}"

  # `t3 update` only manages the installer's own launcher, so check that path
  # explicitly instead of whatever `t3` resolves to on PATH. A symlink can point
  # into a package manager's store; install a standalone copy in that case.
  # No --yes on purpose: restarting the background service stops running agent
  # turns, so t3 asks on a terminal and otherwise leaves the old version running
  # until `t3 service restart`.
  if [[ -x "${t3_bin}" && ! -L "${t3_bin}" ]]; then
    log "Updating T3 Code via t3 update"
    run "${t3_bin}" update
    return
  fi

  # The official installer rejects Intel Macs (no t3 CLI release); only the
  # desktop app exists there, so do not fail the whole bootstrap over it.
  if [[ "$(current_os)" == "Darwin" && "$(uname -m)" == "x86_64" ]]; then
    log "Skipping T3 Code CLI: no release for Intel macOS (use the desktop app)"
    return 0
  fi

  log "Installing T3 Code via official standalone installer"
  T3CODE_INSTALL_BIN_DIR="${install_dir}" safe_curl_run 'https://t3.codes/install.sh' 't3code'
}

confirm_install_nix() {
  local answer

  case "${INSTALL_NIX}" in
    1|true|TRUE|yes|YES|y|Y)
      return 0
      ;;
    0|false|FALSE|no|NO|n|N)
      return 1
      ;;
    ask)
      if [[ ! -t 0 ]]; then
        log "nix is not installed and no interactive prompt is available; falling back to pixi"
        return 1
      fi

      while true; do
        printf 'nix is not installed. Install multi-user nix and use Home Manager? [Y/n]: ' >&2
        read -r answer || return 1
        case "${answer}" in
          ""|y|Y|yes|YES)
            return 0
            ;;
          n|N|no|NO)
            return 1
            ;;
          *)
            printf 'Please answer y or n.\n' >&2
            ;;
        esac
      done
      ;;
    *)
      log "Unsupported INSTALL_NIX value: ${INSTALL_NIX}"
      return 1
      ;;
  esac
}

install_nix_multi_user() {
  log "Installing nix in multi-user mode"
  if ! safe_curl_run 'https://nixos.org/nix/install' 'nix' --daemon; then
    log "multi-user nix installation failed. Falling back to pixi is available."
    return 1
  fi

  source_nix_profile
  if ! command -v nix >/dev/null 2>&1; then
    log "nix installer completed but nix is not available in the current shell"
    return 1
  fi

  log "nix is now available: $(command -v nix)"
}

resolve_backend() {
  local command_name="${1:-setup}"

  source_nix_profile

  case "${BOOTSTRAP_BACKEND}" in
    auto)
      if ensure_nix_command; then
        printf '%s\n' "nix"
        return 0
      fi

      if [[ "${command_name}" == "update" ]]; then
        if pixi_backend_supported; then
          log "nix is not installed; using pixi refresh path"
          printf '%s\n' "pixi"
          return 0
        fi

        log "nix is not installed and no supported fallback backend is available"
        return 1
      fi

      if [[ "${SKIP_TOOL_INSTALL}" != "1" ]] \
        && confirm_install_nix \
        && can_install_nix_multi_user \
        && install_nix_multi_user
      then
        printf '%s\n' "nix"
        return 0
      fi

      if pixi_backend_supported; then
        printf '%s\n' "pixi"
        return 0
      fi

      log "nix is not installed and pixi fallback is unavailable on this platform"
      return 1
      ;;
    nix)
      if ensure_nix_command; then
        printf '%s\n' "nix"
        return 0
      fi

      if [[ "${SKIP_TOOL_INSTALL}" == "1" ]]; then
        log "BOOTSTRAP_BACKEND=nix but nix is not installed and SKIP_TOOL_INSTALL=1"
        return 1
      fi

      if [[ "${command_name}" == "update" ]]; then
        log "BOOTSTRAP_BACKEND=nix but nix is not installed"
        return 1
      fi

      if confirm_install_nix && can_install_nix_multi_user && install_nix_multi_user; then
        printf '%s\n' "nix"
        return 0
      fi

      log "BOOTSTRAP_BACKEND=nix was requested but nix could not be prepared"
      return 1
      ;;
    pixi)
      if ! pixi_backend_supported; then
        log "BOOTSTRAP_BACKEND=pixi was requested on an unsupported platform"
        return 1
      fi

      printf '%s\n' "pixi"
      ;;
    *)
      log "Unsupported BOOTSTRAP_BACKEND value: ${BOOTSTRAP_BACKEND}"
      return 1
      ;;
  esac
}

setup_with_pixi() {
  local mode="${1:-setup}"

  if ! pixi_backend_supported; then
    return 1
  fi

  ensure_path "${HOME}/.local/bin"
  ensure_path "${HOME}/.pixi/bin"

  sync_pixi "${mode}"

  if ! command -v pixi >/dev/null 2>&1; then
    log "pixi command is required but was not found on PATH"
    return 1
  fi

  setup_links
  seed_codex_config
  seed_antigravity_config
  sync_pixi_global
  # After the global sync, which removes the uv that older manifests exposed.
  sync_uv "${mode}"
  sync_claude_settings
  sync_neovim_plugins "${mode}"
  sync_npm_global_packages "${mode}"
  sync_claude_code "${mode}"
  sync_codex "${mode}"
  sync_antigravity "${mode}"
  sync_herdr "${mode}"
  sync_t3code "${mode}"
  log "Pixi-based setup completed. Restart the shell or run: source ~/.zshrc"
}

setup_with_nix() {
  local mode="${1:-setup}"
  local target

  if ! ensure_nix_command; then
    log "nix is required for nix-based setup but was not found"
    return 1
  fi

  target="$(flake_target)"
  log "Applying Home Manager profile ${target}"
  if ! ensure_home_manager_command; then
    log "home-manager is required for nix-based setup but was not found"
    log "Install Home Manager standalone with flakes, then rerun ./script/setup.sh"
    log "Docs: https://github.com/nix-community/home-manager#installation"
    return 1
  fi

  # Fail if inputs need relocking; only update_with_nix may change flake.lock.
  home_manager_cmd switch --flake "${REPO_ROOT}#${target}" --no-update-lock-file
  # After the switch, which drops the uv/pixi that older profiles supplied.
  sync_uv "${mode}"
  sync_pixi "${mode}"
  seed_codex_config
  seed_antigravity_config
  sync_npm_global_packages "${mode}"
  sync_claude_code "${mode}"
  sync_codex "${mode}"
  sync_antigravity "${mode}"
  sync_herdr "${mode}"
  sync_t3code "${mode}"
  log "Nix-based setup completed."
}

update_with_pixi() {
  setup_with_pixi update
}

update_with_nix() {
  if ! ensure_home_manager_command; then
    log "home-manager is required for nix-based update but was not found"
    return 1
  fi

  log "Updating flake input nixpkgs"
  nix_cmd flake update nixpkgs --flake "${REPO_ROOT}"
  setup_with_nix update
}
