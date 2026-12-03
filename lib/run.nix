# Core of hk-nix, exposed as `flake.lib.mkHkCheck`: it returns a single value that is BOTH the `nix
# flake check` derivation and the carrier of the `.shellHook` used to install hooks in a dev shell.
#
# ```nix
# mkHkCheck { pkgs, package, src, settings, hkSrc, checkHook ? "pre-commit" }
# ```
{ config, ... }:

{
  flake.lib.mkHkCheck =
    {
      pkgs,
      package,
      src,
      settings,
      hkSrc,
      checkHook ? "pre-commit",
    }:
    let
      lib = pkgs.lib;
      inherit (config.flake.lib)
        renderHkPkl
        mkPklBundle
        desugarBuiltins
        withHkConfig
        ;

      # Amends Config.pkl and imports Builtins.pkl from a store-path bundle.
      #
      # The bundle pulls no linter packages into the closure.
      pklBundle = mkPklBundle { inherit pkgs hkSrc; };

      # Pinned `sh`+coreutils appended to each builtin step's PATH (see below). hk is
      # in there because builtins like check_conventional_commit shell out to `hk util`.
      #
      # The unwrapped `package` is used, not runtimeHk: it would be an infinite cycle.
      #
      # A child hk process inherits HK_FILE from the parent's environment anyway.
      basePath = lib.makeBinPath [
        package
        pkgs.bash
        pkgs.coreutils
      ];

      configFile = pkgs.writeText "hk.pkl" (renderHkPkl {
        # Rewrite `{ builtin = ...; }` steps into `(Builtins.x) { ... }` amends.
        settings = desugarBuiltins { inherit basePath; } settings;
        schemaPath = "${pklBundle}/Config.pkl";
        imports = [ "${pklBundle}/Builtins.pkl" ];
      });

      # Bake the store-path hk.pkl in as HK_FILE so hk reads its config from the store
      # and nothing is written into the working tree. Called through `flake.lib` rather
      # than `package.withConfig`, so the module works whether or not the consumer
      # applied hk-nix's overlay. `runtimeHk` is the binary that runs the hooks.
      runtimeHk = withHkConfig { inherit pkgs package configFile; };

      # CI half: copy the source into a sandbox, make a throwaway git repo with
      # all files staged, and run the hook in check-only mode so it fails (not
      # fixes) on findings. Linters are referenced by absolute store path from
      # `settings`, so they need not be on PATH here.
      check =
        pkgs.runCommand "hk-check"
          {
            nativeBuildInputs = [
              runtimeHk
              pkgs.git
              pkgs.cacert
            ];
            # hk builds an HTTPS client eagerly while loading config (even though our
            # local `amends` never fetches). The sandbox's default SSL_CERT_FILE is a
            # nonexistent sentinel, which makes that client fail to build — so point
            # it at a real CA bundle. No network request is actually made.
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          }
          ''
            set +e
            export HOME="$PWD"
            export NO_COLOR=1

            cp -R ${src} ./src
            chmod -R +w ./src
            rm -rf ./src/.git

            cd ./src
            git init -q
            git add -A
            hk run ${lib.escapeShellArg checkHook} --all --check
            code=$?
            if [ "$code" -ne 0 ]; then
              exit "$code"
            fi
            touch "$out"
          '';

      # The git events this config installs hooks for, one per line, as hk itself picks
      # them: `hk install` in a throwaway repository, so implicit hooks (top-level
      # `steps` creates `pre-commit`) and disabled ones follow hk's own rules.
      hookEventsFile =
        pkgs.runCommand "hk-nix-hook-events"
          {
            nativeBuildInputs = [
              runtimeHk
              pkgs.git
            ];
            # Same reason as in `check`: hk builds an HTTPS client while loading config.
            SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          }
          ''
            export HOME="$PWD"
            export NO_COLOR=1
            git init -q repo
            cd repo
            hk install --force-local >/dev/null
            { git config --local --get-regexp '^hook\.hk-[^.]*\.event$' || true; } \
              | while read -r _key event; do echo "$event"; done | sort -u >"$out"
          '';

      # Linked worktrees share one .git/config but each checks out its own branch, with
      # its own config and so its own runtimeHk. The hook command therefore names no
      # store path: it runs the runtimeHk recorded in the marker of the worktree the
      # hook fires in (`--git-path` resolves per worktree). It needs only git, which git
      # puts on a hook's PATH, and shell builtins, because a hook fired by an IDE or a
      # GUI client sees a minimal PATH.
      #
      # Without a marker it stops the commit rather than pass unchecked, except for
      # `post-*` events: they guard nothing, and `git worktree add` runs post-checkout
      # in the new worktree before its dev shell can install anything.
      dispatcher = lib.concatStringsSep " " [
        "hk_nix() {"
        ''test "''${HK:-1}" = "0" && return 0;''
        "h=;"
        ''m=$(git rev-parse --git-path hk-nix.installed) && { IFS= read -r h <"$m" || [ -n "$h" ]; } 2>/dev/null && [ -x "$h/bin/hk" ] ||''
        ''{ case $2 in post-*) return 0;; esac; echo "hk-nix: no hooks are installed in this worktree. Enter its dev shell to install them, or set HK=0 to skip them." >&2; return 1; };''
        ''exec "$h/bin/hk" "$@";''
        "};"
        "hk_nix"
      ];

      # Dev half: (re)install git hooks as git 2.54+ config-based hooks, under the names
      # `hk install` uses (`hook.hk-<event>.*`), so a global `hk install --global` is
      # overridden rather than run twice. The entries are written here instead of by
      # `hk install`, which removes every entry it did not write for this config: that
      # would drop the events other worktrees' configs declare. An event a config does
      # not declare is harmless to keep, since `hk run --from-hook` exits 0 for it.
      #
      # The marker records this worktree's runtimeHk, whose path embeds the config, so a
      # config change re-triggers. The shared entries are checked too, because another
      # worktree, `hk uninstall` or an older hk-nix can change them while the marker
      # still matches. Reinstalling only on change avoids filesystem churn with watch
      # tools (lorri, direnv).
      installationScript = ''
        export PATH=${runtimeHk}/bin:${pkgs.git}/bin:$PATH
        function _log() { echo 1>&2 "$*"; }
        _hk_nix_dispatcher=${lib.escapeShellArg dispatcher}

        # Every hk hook entry as "<key> <command>", one per line. Read with a here-doc
        # rather than a pipe, so this also works under `set -eo pipefail`, where git
        # exits 1 when there is no entry.
        _hk_nix_entries() {
          git config --local --get-regexp '^hook\.hk-[^.]*\.command$' || true
        }

        _hk_nix_installed() {
          while read -r _event; do
            [ "$(git config --local --get "hook.hk-$_event.command")" = "$_hk_nix_dispatcher run $_event --from-hook" ] \
              && [ "$(git config --local --get-all "hook.hk-$_event.event")" = "$_event" ] \
              || return 1
          done <${hookEventsFile}
          while read -r _key _cmd; do
            case $_cmd in
              *"$_hk_nix_dispatcher"*) ;;
              *) [ -z "$_key" ] || return 1 ;;
            esac
          done <<EOF
        $(_hk_nix_entries)
        EOF
        }

        _hk_nix_write() {
          # Entries an older hk-nix wrote name one worktree's runtimeHk; point them at
          # the dispatcher too, keeping their events.
          while read -r _key _cmd; do
            case $_cmd in
              *"$_hk_nix_dispatcher"*) ;;
              *)
                [ -n "$_key" ] || continue
                _event=''${_key#hook.hk-}
                git config --local "$_key" "$_hk_nix_dispatcher run ''${_event%.command} --from-hook" || true
                ;;
            esac
          done <<EOF
        $(_hk_nix_entries)
        EOF
          # The event goes in only after its command: git refuses to run any hook, even
          # with HK=0, while a configured hook has an event but no command.
          while read -r _event; do
            git config --local "hook.hk-$_event.command" "$_hk_nix_dispatcher run $_event --from-hook" \
              && git config --local --replace-all "hook.hk-$_event.event" "$_event" \
              || true
          done <${hookEventsFile}
        }

        if ! command -v git >/dev/null; then
          _log "WARNING: hk-nix: git command not found, skipping installation."
        elif [ ! -e .git ]; then
          # .git can be an ASCII text file for worktrees, so use -e instead of -d.
          _log "WARNING: hk-nix: .git does not exist, skipping installation."
        else
          # rev-parse resolves the marker path even for worktrees, where .git is a file.
          marker=$(git rev-parse --git-path hk-nix.installed 2>/dev/null)
          if [ -n "$marker" ] && [ "$(cat "$marker" 2>/dev/null)" = "${runtimeHk}" ] && _hk_nix_installed; then
            _log "hk-nix: hk configuration up to date"
          elif [ -n "$marker" ]; then
            _log "hk-nix: updating $PWD hk configuration"
            # git config fails at once, without waiting, while another process holds
            # .git/config's lock, as when two worktrees' dev shells install at the same
            # moment. Every worktree writes the same values, so writing again once the
            # lock is free is enough.
            _attempt=0
            until _hk_nix_installed || [ "$_attempt" -ge 5 ]; do
              [ "$_attempt" -eq 0 ] || sleep 1
              _attempt=$((_attempt + 1))
              _hk_nix_write
            done
            if _hk_nix_installed; then
              printf '%s\n' "${runtimeHk}" >"$marker"
            else
              # A marker left from this worktree's previous config would keep running
              # that config. Without one, the installed hooks stop commits here instead.
              rm -f "$marker"
              _log "ERROR: hk-nix: could not install the git hooks into .git/config. Enter the dev shell again to retry."
            fi
          fi
        fi
        unset -f _log _hk_nix_entries _hk_nix_installed _hk_nix_write
        unset _hk_nix_dispatcher _key _cmd _event _attempt
      '';
    in
    check
    // {
      inherit configFile runtimeHk;
      shellHook = installationScript;
    };
}
