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

      # Linked worktrees share .git/config but each has its own per-worktree git dir,
      # marker, and GC-rooted launcher. The shared hook command names neither a store
      # path nor a worktree: it resolves the firing worktree's launcher at run time,
      # using only git (git puts its exec-path on a hook's PATH) and shell builtins,
      # because a hook fired by an IDE or GUI client sees a minimal PATH. It also
      # restores the unwrapped hk bin on PATH, which `hk install` used to append to its
      # generated hook command so steps that invoke `hk` by name find it outside a dev
      # shell.
      #
      # Without a marker or launcher it stops the hook rather than pass unchecked,
      # except for `post-*` events: they guard nothing, and `git worktree add` runs
      # post-checkout in the new worktree before its dev shell can install anything.
      dispatcher = lib.concatStringsSep " " [
        "hk_nix() {"
        ''test "''${HK:-1}" = "0" && return 0;''
        ''m=$(git rev-parse --path-format=absolute --git-path hk-nix.installed 2>/dev/null) && [ -n "$m" ] &&''
        "h=\${m%/*}/hk-nix/runtime &&"
        "b=\${m%/*}/hk-nix/hk-bin &&"
        ''[ -s "$m" ] && [ -x "$h/bin/hk" ] && [ -s "$b" ] && read -r p < "$b" ||''
        ''{ case $2 in post-*) return 0;; esac; echo "hk-nix: no hooks are installed in this worktree. Enter its dev shell to install them, or set HK=0 to skip them." >&2; return 1; };''
        ''PATH="$PATH:$p"; export PATH;''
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
      # Each worktree has its own marker, launcher and GC root under its per-worktree
      # git dir, while the shared config declares no store path or worktree path and
      # only names the dispatcher. The marker holds runtimeHk, whose path embeds the
      # config, so a config change re-triggers. Reinstalling only on change avoids
      # filesystem churn with watch tools (lorri, direnv).
      installationScript = ''
        export PATH=${runtimeHk}/bin:${pkgs.git}/bin:$PATH
        function _log() { echo 1>&2 "$*"; }
        _hk_nix_dispatcher=${lib.escapeShellArg dispatcher}

        # Every hk hook entry as "<key> <value>", one per line. Read with a here-doc
        # rather than a pipe, so this also works under `set -eo pipefail`, where git
        # exits 1 when there is no entry.
        _hk_nix_config() {
          git config --local --get-regexp '^hook\.hk-.*$' || true
        }

        # Events declared by every worktree of this repository. Each worktree writes
        # its own list under its git dir; a full `hk uninstall` wipes the shared config
        # entries, so re-entering any worktree must restore the union, not just its own.
        _hk_nix_union_events() {
          for _events in "$common_dir/hk-nix/events" "$common_dir"/worktrees/*/hk-nix/events; do
            [ -f "$_events" ] || continue
            cat "$_events"
          done | sort -u
        }

        _hk_nix_installed() {
          [ -f "$events_file" ] && cmp -s ${hookEventsFile} "$events_file" || return 1
          [ "$(cat "$hk_bin_file" 2>/dev/null)" = "${package}/bin" ] || return 1
          _seen_cmd=" "
          _seen_event=" "
          while read -r _key _val; do
            case $_key in
              hook.hk-*.command)
                _event=''${_key#hook.hk-}
                _event=''${_event%.command}
                [ "$_val" = "$_hk_nix_dispatcher run $_event --from-hook" ] || return 1
                _seen_cmd="$_seen_cmd$_event "
                ;;
              hook.hk-*.event)
                _event=''${_key#hook.hk-}
                _event=''${_event%.event}
                [ "$_val" = "$_event" ] || return 1
                _seen_event="$_seen_event$_event "
                ;;
            esac
          done <<EOF
        $(_hk_nix_config)
        EOF
          while read -r _event; do
            case " $_seen_cmd " in *" $_event "*) ;; *) return 1 ;; esac
            case " $_seen_event " in *" $_event "*) ;; *) return 1 ;; esac
          done <<EOF
        $(_hk_nix_union_events)
        EOF
        }

        _hk_nix_write() {
          # Entries an older hk-nix wrote name one worktree's runtimeHk; point them at
          # the dispatcher too, keeping their events.
          while read -r _key _cmd; do
            case $_key in
              hook.hk-*.command) ;;
              *) continue ;;
            esac
            case $_cmd in
              *"$_hk_nix_dispatcher"*) ;;
              *)
                _event=''${_key#hook.hk-}
                git config --local "$_key" "$_hk_nix_dispatcher run ''${_event%.command} --from-hook" || true
                ;;
            esac
          done <<EOF
        $(_hk_nix_config)
        EOF
          # The event goes in only after its command: git refuses to run any hook, even
          # with HK=0, while a configured hook has an event but no command.
          while read -r _event; do
            git config --local "hook.hk-$_event.command" "$_hk_nix_dispatcher run $_event --from-hook" \
              && git config --local --replace-all "hook.hk-$_event.event" "$_event" \
              || true
          done <<EOF
        $(_hk_nix_union_events)
        EOF
        }

        if ! command -v git >/dev/null; then
          _log "WARNING: hk-nix: git command not found, skipping installation."
        elif [ ! -e .git ]; then
          # .git can be an ASCII text file for worktrees, so use -e instead of -d.
          _log "WARNING: hk-nix: .git does not exist, skipping installation."
        else
          # --git-path resolves inside the current worktree's git dir even when .git is
          # a file, so the marker, launcher and GC root below are per worktree.
          marker=$(git rev-parse --path-format=absolute --git-path hk-nix.installed 2>/dev/null)
          common_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
          if [ -z "$marker" ] || [ -z "$common_dir" ]; then
            _log "WARNING: hk-nix: git could not resolve the git directory, skipping installation."
          else
            marker_dir=''${marker%/*}
            launcher="$marker_dir/hk-nix/runtime"
            root_marker="$marker_dir/hk-nix/rooted"
            events_file="$marker_dir/hk-nix/events"
            events_tmp="$events_file.$$"
            hk_bin_file="$marker_dir/hk-nix/hk-bin"

            # Hooks run outside the dev shell, so they cannot use a bare `hk` from
            # PATH. Pinning the raw store path works until Nix collects the dev shell
            # that provided it; the hook then fails with a missing file. Point them
            # at a stable per-worktree launcher instead and register that launcher as
            # a GC root, so its target survives collection. The next shell entry
            # (direnv or `nix develop`) moves the root to the current hk.
            #
            # `root_marker` records the hk that was actually rooted, so a fallback
            # symlink made while nix-store was unavailable is retried on later shell
            # entries instead of being trusted forever from the matching install marker.
            _try_root_hk() {
              command -v nix-store >/dev/null || return 1
              nix-store --add-root "$launcher" --indirect --realise "${runtimeHk}" >/dev/null 2>&1 \
                || return 1
              printf '%s' "${runtimeHk}" >"$root_marker"
            }
            _root_hk() {
              mkdir -p "$marker_dir/hk-nix"
              if _try_root_hk; then
                return 0
              fi
              rm -f "$root_marker"
              _log "WARNING: hk-nix: could not make $launcher a GC root; hooks may break after Nix garbage collection."
              ln -sfn "${runtimeHk}" "$launcher"
            }

            if [ "$(cat "$marker" 2>/dev/null)" = "${runtimeHk}" ] \
              && [ -x "$launcher/bin/hk" ] \
              && [ "$(readlink "$launcher" 2>/dev/null)" = "${runtimeHk}" ] \
              && _hk_nix_installed; then
              _log "hk-nix: hk configuration up to date"
              if [ "$(cat "$root_marker" 2>/dev/null)" != "${runtimeHk}" ]; then
                _try_root_hk || true
              fi
            else
              _log "hk-nix: updating $PWD hk configuration"
              # Drop this worktree's marker until the shared entries and launcher both
              # agree with this config, so a failed update stops commits instead of
              # running the previous config.
              rm -f "$marker"
              mkdir -p "$marker_dir/hk-nix" || true
              # Record this worktree's event list and unwrapped hk bin for the union and
              # the dispatcher's PATH. Replace atomically so another worktree reading
              # the union never sees a partial write.
              cp ${hookEventsFile} "$events_tmp" && mv "$events_tmp" "$events_file" \
                || rm -f "$events_tmp"
              printf '%s\n' "${package}/bin" >"$hk_bin_file" || true
              # git config fails at once, without waiting, while another process holds
              # .git/config's lock, as when two worktrees' dev shells install at the
              # same moment. Every worktree writes the same dispatcher commands, so
              # writing again once the lock is free is enough.
              _attempt=0
              until _hk_nix_installed || [ "$_attempt" -ge 5 ]; do
                [ "$_attempt" -eq 0 ] || sleep 1
                _attempt=$((_attempt + 1))
                _hk_nix_write
              done
              if _hk_nix_installed; then
                _root_hk
                printf '%s' "${runtimeHk}" >"$marker"
              else
                _log "ERROR: hk-nix: could not install the git hooks into .git/config. Enter the dev shell again to retry."
              fi
            fi
            unset -f _root_hk _try_root_hk
          fi
        fi
        unset -f _log _hk_nix_config _hk_nix_union_events _hk_nix_installed _hk_nix_write
        unset _hk_nix_dispatcher _key _cmd _val _event _attempt _events _seen_cmd _seen_event
        unset common_dir marker marker_dir launcher root_marker events_file events_tmp hk_bin_file
      '';
    in
    check
    // {
      inherit configFile runtimeHk;
      shellHook = installationScript;
    };
}
