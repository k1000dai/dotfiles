{
  pkgs,
  config,
  lib,
  ...
}:

{
  home.username = "kohei";
  home.stateVersion = "25.11";
  home.enableNixpkgsReleaseCheck = false;
  home.packages = [
    # shell
    pkgs.zsh
    pkgs.fzf
    pkgs.ripgrep
    pkgs.bat
    pkgs.zoxide
    pkgs.direnv
    pkgs.pueue
    #pkgs.fd
    #pkgs.eza
    # hf CLI is installed via `uv tool install huggingface_hub` (see README)
    pkgs.tree
    pkgs.delta
    pkgs.oath-toolkit

    # file manager
    pkgs.yazi

    pkgs.tmux
    # herdr uses its official installer (script/lib/bootstrap-common.sh: sync_herdr)
    #pkgs.herdr
    pkgs.ffmpeg_7
    pkgs.wget
    pkgs.unar
    pkgs.tree-sitter
    pkgs.bash-language-server
    pkgs.clang-tools
    pkgs.dockerfile-language-server
    pkgs.go
    pkgs.gopls
    pkgs.lua-language-server
    # marksman is omitted: nixpkgs builds it with a dotnet SDK that is often
    # missing from the binary cache, which makes update.sh compile dotnet.
    pkgs.nixfmt
    pkgs.ruff
    pkgs.shellcheck
    pkgs.taplo
    pkgs.ty
    pkgs.typescript
    pkgs.typescript-language-server
    pkgs.vscode-langservers-extracted
    pkgs.yaml-language-server
    pkgs.rust-analyzer
    pkgs.nodejs

    # git
    pkgs.git
    pkgs.git-lfs
    pkgs.ghq
    pkgs.gh
    pkgs.lazygit
    # Hide dotnet from pre-commit so it skips only its dotnet hook tests: that
    # SDK is often missing from the binary cache, and update.sh would compile it.
    (pkgs.pre-commit.override {
      dotnetCorePackages.sdk_8_0-source.meta.platforms = [ ];
    })

    # python
    # uv / pixi use their official standalone installers instead
    # (script/lib/bootstrap-common.sh: sync_uv / sync_pixi)
    pkgs.python311

    # c/c++
    pkgs.cmake
    pkgs.ninja
    pkgs.automake
    pkgs.autoconf

    # other
    # codex / claude-code / agy / herdr / t3 use their official standalone installers instead
    # (script/lib/bootstrap-common.sh: sync_codex / sync_claude_code / sync_antigravity / sync_herdr / sync_t3code)
    #pkgs.codex
    #pkgs.claude-code
    pkgs.jq

    #net
    pkgs.nmap

    #fonts.
    pkgs.hackgen-nf-font
    pkgs.fira-code
    pkgs.nerd-fonts.hack
    pkgs.rictydiminished-with-firacode

  ];
  fonts.fontconfig.enable = true;
  home.file = {
    ".tmux.conf".source = ./.tmux.conf;
    ".codex/AGENTS.md".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/codex/AGENTS.md";
    ".agents/skills/sanitize-artifacts".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/ai-agents/skills/sanitize-artifacts";
    # out-of-store: Codex writes new/regenerated pets straight into the repo
    ".codex/pets".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/codex/pets";
    # Codex profile layered via `codex exec -p subagent` (delegate-codex skill)
    ".codex/subagent.config.toml".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/codex/subagent.config.toml";
    # out-of-store: edits in the repo apply without a home-manager rebuild
    ".claude/CLAUDE.md".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/claude/CLAUDE.md";
    ".claude/skills".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/ai-agents/skills";
    # File-level links leave room for integration-managed and local hooks.
    ".claude/hooks/herdr-agent-state.sh".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/claude/hooks/herdr-agent-state.sh";
    ".claude/hooks/pre-commit-stop.sh".source =
      config.lib.file.mkOutOfStoreSymlink "${config.home.homeDirectory}/.dotfiles/config/claude/hooks/pre-commit-stop.sh";
    ".zshrc_extra".source = ./.zshrc;
    ".zshrc.d".source = ./.zshrc.d;
    ".zsh/git-prompt.sh".source = ./.zsh/git-prompt.sh;
    ".sbuildrc".source = ./sbuildrc;
  };

  # Migrate the old settings symlink before linkGeneration removes it, keeping
  # a snapshot backup. Claude can then persist local state without editing Git.
  home.activation.syncClaudeSettings =
    lib.hm.dag.entryBetween [ "linkGeneration" ] [ "writeBoundary" ]
      ''
        run env PATH="${
          lib.makeBinPath [
            pkgs.jq
            pkgs.coreutils
          ]
        }:$PATH" \
          ${pkgs.bash}/bin/bash ${./script/lib/sync-claude-settings.sh} \
          ${./config/claude/settings.json} "$HOME/.claude/settings.json"
      '';

  xdg.configFile = {
    "nvim".source = ./config/nvim;
    "lazygit".source = ./config/lazygit;
    "ghostty".source = ./config/ghostty;
    "wezterm".source = ./config/wezterm;
    # link the file only: ~/.config/herdr also holds runtime state (sockets, logs)
    "herdr/config.toml".source = ./config/herdr/config.toml;
  };

  home.sessionVariables = {
    EDITOR = "nvim";
    VISUAL = "nvim";
  };

  programs.home-manager.enable = true;
  programs.git = {
    enable = true;
    lfs.enable = true;
    # user/alias/ghq live in config/git/shared.gitconfig, shared with the
    # pixi backend (root .gitconfig includes the same file). Per-OS settings
    # like credential.helper stay in home-darwin.nix / home-linux.nix.
    includes = [
      { path = "${config.home.homeDirectory}/.dotfiles/config/git/shared.gitconfig"; }
    ];
  };

  programs.neovim = {
    enable = true;
    withRuby = true;
    withPython3 = true;
    plugins = with pkgs.vimPlugins; [
      nvim-lspconfig
      (nvim-treesitter.withPlugins (
        p: with p; [
          python
          c
          lua
          vim
          vimdoc
          query
          markdown
          markdown_inline
        ]
      ))
    ];
  };

  programs.zsh = {
    enable = true;
    enableCompletion = true;
    autosuggestion.enable = true;
    historySubstringSearch.enable = true;
    syntaxHighlighting.enable = true;
    initContent = ''
      source $HOME/.zshrc_extra
    '';
  };
}
