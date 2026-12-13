{
  disable_ai = false;
  dev_container_suggest_dismissed = true;
  cli_default_open_behavior = "new_window";

  file_scan_exclusions = [
    "**/.git"
    "**/node_modules"
    "**/.local/share/mise"
    "**/.local/share/pnpm"
    "**/.cache"
    "**/.npm"
    "**/.cargo"
    "**/.rustup"
    "**/target"
    "**/dist"
    "**/.next"
    "**/__pycache__"
    "**/.venv"
  ];

  agent = {
    enabled = true;
    button = true;
    # Keep the Agent Panel next to the Threads Sidebar.
    dock = "left";
    # Keep the opposite horizontal docks independently resizable.
    flexible = false;
    sidebar_side = "left";
    # Let conversations follow the full width of the Agent Panel.
    limit_content_width = false;
    # Keep reasoning, file edits, and terminal output compact by default.
    thinking_display = "preview";
    expand_edit_card = false;
    expand_terminal_card = false;
    show_turn_stats = true;
    # Notify when an agent finishes or needs input, and make the
    # notification audible even when Zed is in the background.
    notify_when_agent_waiting = "primary_screen";
    play_sound_when_agent_done = "always";
    # Do not add Zed-side confirmation prompts on top of the external
    # agents' own permission modes.
    tool_permissions = {
      default = "allow";
    };
    commit_message_model = {
      provider = "openai-subscribed";
      model = "gpt-5.6-luna";
    };
    inline_assistant_model = {
      provider = "openai-subscribed";
      model = "gpt-5.6-sol";
    };
  };

  # Resolve each CLI in the environment where its ACP adapter runs:
  # the local Nix profile or the remote/container PATH.
  agent_servers = {
    "claude-acp" = {
      type = "registry";
      default_mode = "bypassPermissions";
      # Scoped to Zed's Claude threads; standalone Claude Code keeps the
      # model and effort from ~/.claude/settings.json. Zed only applies values
      # the adapter advertises, and its `opus` alias is Opus 5.5.
      default_config_options = {
        model = "opus";
        effort = "xhigh";
      };
      env = {
        CLAUDE_CODE_EXECUTABLE = "claude";
        CLAUDE_CODE_AUTO_COMPACT_WINDOW = "600000";
      };
    };
    "codex-acp" = let
      model = "gpt-6.2-astra";
      effort = "xhigh";
    in {
      type = "registry";
      # Apply full access both through Zed's ACP session selection and at
      # Codex ACP process startup, so every new thread begins in this mode.
      default_mode = "agent-full-access";
      default_config_options = {
        inherit model;
        reasoning_effort = effort;
      };
      env = {
        CODEX_PATH = "codex";
        INITIAL_AGENT_MODE = "agent-full-access";
        # Astra 6.2's advertised Codex maximum; 95% gives 828400 usable tokens.
        # Keep these overrides in Zed, without changing standalone Codex.
        CODEX_CONFIG = builtins.toJSON {
          # ACP reads these when creating a thread, before Zed sets its options.
          inherit model;
          model_reasoning_effort = effort;
          model_context_window = 872000;
          model_auto_compact_token_limit = 800000;
        };
      };
    };
    # Antigravity CLI ships its own ACP server, so run the llm-agents `agy`
    # from PATH directly instead of Zed's registry download.
    "antigravity-cli" = {
      type = "custom";
      command = "agy";
      default_config_options.thought_level = "xhigh"; # Extra
      # Match the full-access defaults of the Claude and Codex threads.
      args = ["acp" "--dangerously-skip-permissions"];
      env = {};
    };
  };

  inlay_hints = {
    enabled = true;
  };

  # Let rendered Markdown previews use the full width of their pane.
  markdown_preview = {
    open_markdown_files_in_preview = true;
    limit_content_width = false;
  };
  markdown_preview_theme = (import ./markdown-theme.nix).name;
  markdown_preview_font_family = "Ubuntu Nerd Font";
  markdown_preview_code_font_family = "JetBrainsMono Nerd Font";
  markdown_preview_font_size = 18;

  session = {
    trust_all_worktrees = true;
  };

  icon_theme = "Catppuccin Macchiato";
  edit_predictions = {
    provider = "zed";
  };
  # Panel visibility is stored with the session, so restore it when Zed
  # starts instead of recreating an empty layout with closed panels.
  restore_on_startup = "last_session";

  tabs = {
    git_status = true;
    file_icons = true;
  };

  title_bar = {
    show_branch_status_icon = true;
  };

  search = {
    button = false;
  };

  status_bar = {
    show_active_file = true;
  };

  tab_size = 2;

  # The Typst extension starts the `tinymist` on the PATH, which typster
  # provides (see default.nix).
  auto_install_extensions = {
    typst = true;
  };

  # typster's notes and preview for the agents: Zed's own, and the external
  # ones it forwards its MCP servers to over ACP. The server follows the
  # typster window open, whatever directory Zed starts it in.
  context_servers = {
    typster = {
      command = "typster";
      args = ["mcp"];
      env = {};
    };
  };

  lsp = {
    nil = {
      binary = {path_lookup = true;};
      initialization_options = {
        formatting = {
          command = ["alejandra"];
        };
      };
    };
    # LaTeX : compile à l'enregistrement (lualatex, sortie dans build/) puis ouvre le PDF dans sioyek
    texlab = {
      settings.texlab = {
        build = {
          onSave = true;
          forwardSearchAfter = true;
          executable = "latexmk";
          args = ["-lualatex" "-interaction=nonstopmode" "-synctex=1" "-outdir=build" "%f"];
          pdfDirectory = "build";
        };
        forwardSearch = {
          executable = "sioyek";
          args = ["--reuse-window" "--forward-search-file" "%f" "--forward-search-line" "%l" "%p"];
        };
      };
    };
    texpresso-lsp = {
      initialization_options = {
        root_tex = "main.tex";
      };
    };
  };

  languages = {
    Nix = {
      # Keep one primary Nix LSP to avoid duplicate diagnostics and
      # completions while retaining package-version-server metadata.
      language_servers = [
        "nil"
        "package-version-server"
        "!nixd"
      ];
      format_on_save = "on";
      formatter = "language_server";
    };
  };

  show_edit_predictions = true;
  cursor_blink = true;
  theme_overrides = {
    "Catppuccin Macchiato (sapphire)" = {
      players = [
        {
          cursor = "#ffcc33";
        }
      ];
    };
  };
  vim_mode = true;
  vim = {
    cursor_shape = {
      normal = "block";
      insert = "bar";
      replace = "underline";
      visual = "block";
    };
  };

  project_panel = {
    dock = "right";
  };

  git_panel = {
    dock = "right";
    file_icons = true;
  };

  outline_panel = {
    # This completes Zed's agentic layout: agent surfaces on the left,
    # editor-oriented panels on the right.
    dock = "right";
    button = false;
  };

  collaboration_panel = {
    dock = "right";
    button = false;
  };

  terminal = {
    font_family = "JetBrainsMono Nerd Font";
    dock = "right";
    flexible = false;
    font_size = 18;
    blinking = "on";
    show_count_badge = true;
    copy_on_select = true;
    line_height = "standard";
    toolbar = {
      breadcrumbs = true;
    };
  };

  buffer_font_family = "JetBrainsMono Nerd Font";
  buffer_font_size = 18;

  ui_font_family = "Ubuntu Nerd Font";
  ui_font_fallbacks = ["Hack Nerd Font"];
  ui_font_size = 18;

  # Agent replies use the Ubuntu UI font, which looks smaller than
  # JetBrains Mono at the same size; 20 matches the terminal visually.
  # The message editor keeps the terminal size and font.
  agent_ui_font_size = 20;
  agent_buffer_font_size = 18;
}
