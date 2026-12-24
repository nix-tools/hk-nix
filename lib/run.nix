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

      # Dev half: (re)install git hooks. On git 2.54+ `hk install` writes config-based
      # hooks into .git/config and leaves .git/hooks/ untouched; we prepend a recent git
      # to PATH to guarantee that path is taken, and never pass --legacy.
      #
      # A store-path marker under the git dir records the install. It holds runtimeHk,
      # whose path embeds the config, so a config change re-triggers. Reinstalling only
      # on change avoids filesystem churn with watch tools (lorri, direnv).
      installationScript = ''
        export PATH=${runtimeHk}/bin:${pkgs.git}/bin:$PATH
        function _log() { echo 1>&2 "$*"; }

        if ! command -v git >/dev/null; then
          _log "WARNING: hk-nix: git command not found, skipping installation."
        elif [ ! -e .git ]; then
          # .git can be an ASCII text file for worktrees, so use -e instead of -d.
          _log "WARNING: hk-nix: .git does not exist, skipping installation."
        else
          # Use the common git dir, not the worktree's .git file: linked worktrees
          # share hooks, so they should share one launcher and one GC root too.
          git_dir=$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)
          if [ -z "$git_dir" ]; then
            _log "WARNING: hk-nix: git could not resolve the common git directory, skipping installation."
          else
            launcher="$git_dir/hk-nix/runtime"
            root_marker="$git_dir/hk-nix/rooted"
            # rev-parse resolves the marker path even for worktrees, where .git is a file.
            marker=$(git rev-parse --git-path hk-nix.installed 2>/dev/null)

            # Hooks run outside the dev shell, so they cannot use a bare `hk` from
            # PATH. Pinning the raw store path works until Nix collects the dev shell
            # that provided it; the hook then fails with a missing file. Point them
            # at a stable launcher instead and register that launcher as a GC root,
            # so its target survives collection. The next shell entry (direnv or
            # `nix develop`) moves the root to the current hk.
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
              mkdir -p "$git_dir/hk-nix"
              if _try_root_hk; then
                return 0
              fi
              rm -f "$root_marker"
              _log "WARNING: hk-nix: could not make $launcher a GC root; hooks may break after Nix garbage collection."
              ln -sfn "${runtimeHk}" "$launcher"
            }

            if [ -n "$marker" ] && [ "$(cat "$marker" 2>/dev/null)" = "${runtimeHk}" ] \
              && [ -x "$launcher/bin/hk" ] \
              && [ "$(readlink "$launcher" 2>/dev/null)" = "${runtimeHk}" ]; then
              _log "hk-nix: hk configuration up to date"
              if [ "$(cat "$root_marker" 2>/dev/null)" != "${runtimeHk}" ]; then
                _try_root_hk || true
              fi
            else
              _log "hk-nix: updating $PWD hk configuration"
              _root_hk
              hk uninstall >/dev/null 2>&1 || true
              # --force-local: a global `hk install` otherwise makes this a silent skip,
              # leaving the repo on hooks that call a bare `hk` with no config.
              if hk install --force-local; then
                # hk writes each command as a bare `hk`, resolved from PATH when the hook
                # fires. Outside the dev shell that is a different hk with no HK_FILE (hk 2.6
                # appends its own unwrapped bin to PATH as a fallback), and `--from-hook`
                # exits 0 without output when it finds no config, so hooks would silently
                # pass. Rewrite just the binary to the GC-rooted launcher and let hk keep
                # deciding which hooks and events to install.
                launcher_q=$(printf '%q' "$launcher")
                git config --local --get-regexp '^hook\.hk-[^.]*\.command$' |
                  while read -r _key _cmd; do
                    _cmd=''${_cmd/ hk run / $launcher_q/bin/hk run }
                    git config --local "$_key" "$_cmd"
                  done
                # Record the marker only on a clean install, so a failure retries next time.
                if [ -n "$marker" ]; then printf '%s' "${runtimeHk}" >"$marker"; fi
              fi
            fi
            unset -f _root_hk
            unset -f _try_root_hk
          fi
        fi
        unset -f _log
      '';
    in
    check
    // {
      inherit configFile runtimeHk;
      shellHook = installationScript;
    };
}
