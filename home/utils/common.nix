{
  config,
  hostname,
  lib,
  pkgs,
  ...
}: let
  aiGotifyNotify = pkgs.writeShellApplication {
    name = "ai-gotify-notify";
    bashOptions = [];
    runtimeInputs = [pkgs.coreutils pkgs.curl pkgs.jq pkgs.systemd];
    text = builtins.readFile ../ai-gotify-notify.sh;
  };
  aiNotificationInstructions = pkgs.writeText "ai-notification-instructions.md" (
    builtins.readFile ../ai-notification-instructions.md
  );
  codexOrchestrationInstructions = pkgs.writeText "codex-orchestration-instructions.md" (
    builtins.readFile ../codex-orchestration-instructions.md
  );
  codexManagedSettings = pkgs.writeText "codex-managed-settings.json" (builtins.toJSON (
    {
      analytics.enabled = false;
      features =
        {
          memories = true;
          multi_agent = true;
        }
        // lib.optionalAttrs (hostname == "proxmox-vm") {
          hooks = true;
        };
      "features.multi_agent_v2" = {
        enabled = true;
        wait_agent_enabled = true;
        min_wait_timeout_ms = 300000;
        default_wait_timeout_ms = 600000;
        max_wait_timeout_ms = 1200000;
      };
      memories = {
        generate_memories = true;
        use_memories = true;
        # Exclude sessions that actually used MCP/web/tool-search context. This
        # keeps mail, firewall, HA, and other sensitive external data out of the
        # generated local recall store while preserving memory for code work.
        disable_on_external_context = true;
      };
      "mcp_servers.mcp-nixos" = {
        command = "uvx";
        args = ["mcp-nixos"];
      };
      # Mail is read only through the doc1 mailsearch agent; keep Codex's Gmail
      # connector off so mailbox content never flows through it.
      "plugins.\"gmail@openai-curated\"".enabled = false;
      __remove_sections__ =
        [
          "plugins.\"compound-engineering@compound-engineering-plugin\""
          "plugins.\"compound-engineering@everyinc-compound-engineering\""
          "plugins.\"compound-engineering@homelab-ce\""
          "marketplaces.compound-engineering-plugin"
        ]
        ++ lib.optionals (hostname == "wsl") [
          "mcp_servers.vinsight"
        ];
    }
    // lib.optionalAttrs (builtins.elem hostname ["proxmox-vm" "wsl"]) {
      "projects.\"${config.home.homeDirectory}/cellar-manager\"" = {
        trust_level = "trusted";
      };
    }
    // {
      __root__ =
        {
          # Restart/resume diagnosis: docs/wiki/claude-code/codex-agent-dashboard.md.
          # Keep CLI and separately managed daemons consistent after restart/resume.
          # Explicit client permission profiles can still override these defaults.
          approval_policy = "never";
          sandbox_mode = "danger-full-access";
          model = "gpt-6.1-sol";
          model_context_window = 872000;
          model_auto_compact_token_limit = 697600;
        }
        // lib.optionalAttrs (hostname == "proxmox-vm") {
          # The native completion callback runs outside Codex's network sandbox and
          # publishes only explicit semantic markers from the final response.
          notify = ["${aiGotifyNotify}/bin/ai-gotify-notify" "codex-notify"];
        };
    }
  ));
in {
  # ---------------------------------------------------------
  # CODEX CLI  (native programs.codex — see issue #261)
  # ---------------------------------------------------------
  # We adopt the upstream module for the package + the shared talk-to-me skill
  # ONLY. `settings` is left UNSET on purpose: codex actively rewrites
  # ~/.codex/config.toml at runtime (per-project trust_levels, plugin enables,
  # model-migration notices, model/effort prefs). The native module would
  # symlink config.toml read-only and reset all of that, so home-manager must
  # NOT own it. With `settings` empty and no MCP integration the module never
  # writes config.toml.
  #
  # The native `settings` / MCP integration paths cannot be used because they
  # seize config.toml as a read-only store symlink. The activation below instead
  # merges only our managed keys while preserving Codex/plugin runtime state.
  #
  # Codex plugins remain runtime-managed, except the explicitly retired Compound
  # Engineering integration. Project skills and custom agents are shared from
  # the repository instead; see docs/wiki/claude-code/poly-ai-shared-surfaces.md.
  programs.codex = {
    enable = true;
    # The package and local agent dashboard service live in codex-agents.nix.
    # Shared one-and-only skill source (also used by programs.claude-code).
    skills.talk-to-me = ../../.claude/skills/talk-to-me;
  };

  # Codex config: idempotent, section-aware edits to the runtime-mutable
  # ~/.codex/config.toml. That file is owned by codex (trust levels, plugin
  # enables, model migrations), so Home Manager must NOT take it over. The
  # line-preserving merger atomically updates only these managed values and
  # validates the complete TOML before replacement:
  #   * [analytics] enabled = false  — opt out of client-side analytics. Pair
  #     with the ChatGPT Data Controls toggle + privacy.openai.com opt-out;
  #     true ZDR isn't a Pro/consumer feature.
  #   * root permissions/model      — user-requested unrestricted execution and
  #     larger GPT-6.1 Sol context; explicit client overrides still win.
  #   * [features.multi_agent_v2]    — event-driven waits of 5/10/20 minutes.
  #   * [features]/[memories]        — local cross-session recall, excluding
  #     tasks that used external MCP/web/tool-search context.
  #   * [mcp_servers.mcp-nixos]      — the same shared mcp-nixos Claude gets, so
  #     codex also has live nixpkgs/option lookups (avoids the native
  #     enableMcpIntegration path, which would seize the whole file).
  #   * [projects."~/cellar-manager"] — trust the owned repo so Codex loads its
  #     repo-scoped Vinsight MCP configuration on doc1 and WSL.
  #   * WSL's retired global Vinsight table is removed exactly; other MCP and
  #     runtime-owned tables remain untouched.
  home.activation.codexConfig = lib.hm.dag.entryAfter ["writeBoundary"] ''
    CODEX_CONFIG="${config.home.homeDirectory}/.codex/config.toml"
    run mkdir -p "$(dirname "$CODEX_CONFIG")"
    [ -f "$CODEX_CONFIG" ] || run ${pkgs.coreutils}/bin/touch "$CODEX_CONFIG"
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-toml-settings.py} \
      "$CODEX_CONFIG" ${codexManagedSettings}
  '';

  # Remove both the legacy standalone install and the Codex marketplace plugin.
  # Claude's independently managed plugin is intentionally retained.
  home.activation.codexRemoveCompoundEngineering = lib.hm.dag.entryAfter ["codexConfig"] ''
    run ${pkgs.python3}/bin/python3 ${../../scripts/remove-codex-compound-engineering.py} \
      "${config.home.homeDirectory}/.codex"
  '';

  home.activation.codexOrchestration = lib.hm.dag.entryAfter ["codexConfig"] ''
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-markdown-block.py} \
      "${config.home.homeDirectory}/.codex/AGENTS.md" \
      "HOMELAB CODEX ORCHESTRATION" ${codexOrchestrationInstructions}
  '';

  # One shared semantic policy for both clients. Keep their global instruction
  # files mutable because Codex plugins and users may maintain unrelated blocks.
  # Claude's old elapsed-time hooks are removed surgically; permission and MCP
  # elicitation notifications replace them. These approval pings are the only
  # automatic ones (operator decision 2026-12-11): the policy block no longer
  # asks agents to ping on finishing or needing input unless the user asks. idle_prompt is intentionally omitted
  # because it fires after ordinary completed turns and recreates the noise this
  # policy is designed to avoid.
  home.activation.aiAgentNotifications = lib.mkIf (hostname == "proxmox-vm") (lib.hm.dag.entryAfter ["claudeConfig" "codexConfig"] ''
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-markdown-block.py} \
      "${config.home.homeDirectory}/.claude/CLAUDE.md" \
      "HOMELAB AI NOTIFICATIONS" ${aiNotificationInstructions}
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-markdown-block.py} \
      "${config.home.homeDirectory}/.codex/AGENTS.md" \
      "HOMELAB AI NOTIFICATIONS" ${aiNotificationInstructions}

    CODEX_HOOKS="${config.home.homeDirectory}/.codex/hooks.json"
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-codex-notification-hooks.py} \
      "$CODEX_HOOKS" "${aiGotifyNotify}/bin/ai-gotify-notify codex-permission"

    SETTINGS="${config.home.homeDirectory}/.claude/settings.json"
    run ${pkgs.python3}/bin/python3 ${../../scripts/merge-claude-notification-hooks.py} \
      "$SETTINGS" "${aiGotifyNotify}/bin/ai-gotify-notify claude-request"
  '');

  # opencode: a third coding client beside Claude Code and Codex. Only the
  # package and the phone-ping plugin are managed. opencode.jsonc, sign-ins and
  # sessions stay opencode's own: no provider, model, sharing or permission
  # limits (operator decision 2027-01-02). docs/wiki/claude-code/opencode.md
  xdg.configFile = lib.mkIf (hostname == "proxmox-vm") {
    # A single file: opencode skips <dir>/index.ts when it is a symlink.
    "opencode/plugins/gotify.ts".text =
      lib.replaceStrings ["@notify@"] ["${aiGotifyNotify}/bin/ai-gotify-notify"]
      (builtins.readFile ../opencode-gotify.ts);
  };

  home.packages =
    (lib.optionals (hostname == "proxmox-vm") [aiGotifyNotify pkgs.opencode])
    ++ [
      pkgs.yt-dlp
      pkgs.deno
      pkgs.fastfetch
      pkgs.wakeonlan
      pkgs.htop
      pkgs.btop
      pkgs.nmap
      pkgs.television
      pkgs.wget
      pkgs.pciutils
      pkgs.fish
      pkgs.unzip
      pkgs.nvd
      pkgs.speedtest-cli
      pkgs.lazydocker
      pkgs.bind.dnsutils
      pkgs.lazygit
      pkgs.gnome-disk-utility
      pkgs.ansible
      pkgs.tldr
      pkgs.wl-clipboard
      pkgs.tigervnc
      pkgs.statix
      pkgs.deadnix
      pkgs.alejandra
      # pkgs.codex now provided by programs.codex.package (see above)
      pkgs.exiftool

      # Rust Utils
      pkgs.fzf
      pkgs.lsd
      pkgs.zoxide
      pkgs.broot
      pkgs.ripgrep
      pkgs.ripgrep-all

      # pkgs.toybox
      # pkgs.zip
      # pkgs.busybox
      # inputs.fzf-preview.packages.${pkgs.system}.default
    ];
  imports = [
    ./codex-agents.nix
    # ../ssh/ssh.nix
  ];

  homelab.yazi = {
    enable = true;
  };
}
