# hk-nix's own test suite, exposed as `checks.test-*` so `nix flake check` runs it.
#
# It covers the ways hk-nix can be invoked, because hk-nix supports more of them than
# any one project uses: overlay or not, flake module or not, flake or not, dev shell or
# not. The behavioral tests matter more than the eval ones — the failure this design is
# most exposed to is a hook that runs no steps and exits 0, which looks like success.
{ config, ... }:

{
  perSystem =
    { pkgs, ... }:
    let
      lib = pkgs.lib;
      inherit (config.flake.lib)
        mkHkCheck
        withHkConfig
        mkHkBuiltins
        mkHkBin
        hkRelease
        ;

      # hk-nix does not apply its own overlay, so `pkgs` here is the un-overlaid one
      # and both sides of the overlay are testable in one evaluation.
      plainPkgs = pkgs;
      overlaidPkgs = pkgs.extend (import ./_wrapper.nix).overlay;
      nonFlake = import ../default.nix;

      # Steps reference `false`/`true` by store path, the same discipline consumers are
      # told to follow, so a step's success never depends on the ambient PATH.
      failStep = {
        glob = "*.bad";
        check = "${pkgs.coreutils}/bin/false";
      };
      # The hk the behavioral tests run. Back to `plainPkgs.hk` once nixpkgs ships hk 2.5
      # or later, the oldest whose Pkl evaluator reads the bundle's import expressions.
      testHk = hkBin;

      mkResult =
        settings:
        mkHkCheck {
          pkgs = plainPkgs;
          package = testHk;
          hkSrc = testHk.src;
          src = fixture;
          inherit settings;
        };

      # A clean tree: the check derivation over this must pass.
      fixture = pkgs.runCommand "hk-test-fixture" { } ''
        mkdir -p $out
        echo ok > $out/ok.txt
      '';

      # All three git-event hooks, because hk installs exactly the ones the config
      # declares — so a test declaring only pre-commit would not notice the other two
      # losing their absolute path. Only the pre-commit step ever matches a file.
      mkSettings = glob: {
        hooks =
          lib.genAttrs
            [
              "pre-commit"
              "commit-msg"
              "pre-push"
            ]
            (_: {
              steps.reject_bad = failStep // {
                inherit glob;
              };
            });
      };

      good = mkResult (mkSettings "*.bad");
      # A different config, so runtimeHk differs and the marker must re-trigger.
      other = mkResult (mkSettings "*.alsobad");
      # Disjoint event sets, so installing one worktree must not drop the other's event.
      preCommitOnly = mkResult { hooks."pre-commit".steps.reject_bad = failStep; };
      commitMsgOnly = mkResult { hooks."commit-msg".steps.reject_bad = failStep; };
      # Steps only at the top level, from which hk derives a `pre-commit` hook.
      topLevelSteps = mkResult { steps.reject_bad = failStep; };
      # A non-builtin step invoking `hk` by name: hook PATH must still contain the
      # unwrapped hk bin that hk install used to append to its generated command.
      hkOnPath = mkResult {
        hooks."pre-commit".steps.hk_on_path = {
          glob = "*.txt";
          check = ''test "$(command -v hk)" = "${testHk}/bin/hk"'';
        };
      };
      postCheckout = mkResult (
        lib.recursiveUpdate (mkSettings "*.bad") {
          hooks."post-checkout".steps.noop.check = "${pkgs.coreutils}/bin/true";
        }
      );

      # An hk-native builtin, whose command shells out to `hk util`. Steps like this are
      # the only ones that need hk on the step PATH, so nothing else here would notice
      # it going missing.
      hkNative = mkResult {
        hooks."commit-msg".steps.check_conventional_commit.builtin =
          (mkHkBuiltins {
            pkgs = plainPkgs;
            hkSrc = testHk.src;
          }).check_conventional_commit;
      };

      # The upstream release binary, paired with the Pkl schema from its own source
      # tarball. It runs a different hk version than nixpkgs', so this is where a schema
      # change upstream shows up. Only on the systems jdx/hk publishes assets for.
      #
      # The builtin is there for its import of the bundle's Builtins.pkl, which an hk
      # that evaluates Pkl differently from nixpkgs' may fail to load.
      hkBin = mkHkBin { pkgs = plainPkgs; };
      hkBinResult = mkHkCheck {
        pkgs = plainPkgs;
        package = hkBin;
        hkSrc = hkBin.src;
        src = fixture;
        settings.hooks = {
          "pre-commit".steps.reject_bad = failStep;
          "commit-msg".steps.check_conventional_commit.builtin =
            (mkHkBuiltins {
              pkgs = plainPkgs;
              hkSrc = hkBin.src;
            }).check_conventional_commit;
        };
      };

      cfg = pkgs.writeText "hk.pkl" "// test\n";

      # Evaluate assertions in Nix, report them at build time, so one failing check
      # does not stop the others from being evaluated.
      mkEvalTest =
        name: assertions:
        pkgs.runCommand name { } (
          lib.concatMapStrings (
            a: if a.ok then "echo 'ok   ${a.label}'\n" else "echo 'FAIL ${a.label}' >&2\nfailed=1\n"
          ) assertions
          + ''
            if [ -n "''${failed:-}" ]; then
              echo "--- ${name}: assertions failed ---" >&2
              exit 1
            fi
            touch $out
          ''
        );

      # hk builds an HTTPS client eagerly while loading config, even though our local
      # `amends` never fetches, and the sandbox's default SSL_CERT_FILE is a nonexistent
      # sentinel that makes that client fail to build. Same reason as in run.nix; no
      # request is made.
      sandboxEnv = {
        nativeBuildInputs = [
          pkgs.git
          pkgs.cacert
        ];
        SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
      };

      # Common preamble for the behavioral tests: a throwaway repo, and a HOME so
      # `hk install` cannot see a real user's global hooks.
      repoSetup = ''
        export HOME=$PWD
        export NO_COLOR=1
        git config --global user.email test@example.com
        git config --global user.name Test
        git config --global init.defaultBranch main
      '';
    in
    {
      checks = {
        # The API a consumer writes against, in all four combinations of
        # overlay/no-overlay and module/no-module.
        test-api-matrix = mkEvalTest "test-api-matrix" [
          {
            label = "overlay attaches pkgs.hk.withConfig";
            ok = overlaidPkgs.hk ? withConfig;
          }
          {
            label = "plain pkgs.hk carries no withConfig";
            ok = !(plainPkgs.hk ? withConfig);
          }
          {
            label = "overlay does not rebuild hk (same outPath)";
            ok = overlaidPkgs.hk.outPath == plainPkgs.hk.outPath;
          }
          {
            label = "plain pkgs.hk bakes no HK_FILE";
            ok = plainPkgs.hk.name != "hk-hk-nix";
          }
          {
            label = "getExe on a wrapped hk resolves to bin/hk";
            ok = lib.hasSuffix "/bin/hk" (lib.getExe (overlaidPkgs.hk.withConfig cfg));
          }
          {
            label = "pkgs.hk.withConfig agrees with flake.lib.withHkConfig";
            ok =
              (overlaidPkgs.hk.withConfig cfg).outPath == (withHkConfig {
                pkgs = overlaidPkgs;
                package = plainPkgs.hk;
                configFile = cfg;
              }).outPath;
          }
          {
            label = "module wraps without the overlay applied";
            ok = good.runtimeHk.name == "hk-hk-nix";
          }
          {
            label = "module exposes the rendered configFile";
            ok = lib.hasSuffix "hk.pkl" good.configFile.name;
          }
          {
            label = "a config change changes runtimeHk";
            ok = good.runtimeHk.outPath != other.runtimeHk.outPath;
          }
        ];

        # Non-flake consumers reach the same overlay through the root default.nix.
        test-nonflake = mkEvalTest "test-nonflake" [
          {
            label = "default.nix exposes overlays.default";
            ok = nonFlake ? overlays && nonFlake.overlays ? default;
          }
          {
            label = "default.nix exposes lib.withHkConfig";
            ok = lib.isFunction nonFlake.lib.withHkConfig;
          }
          {
            label = "its overlay attaches withConfig";
            ok = (plainPkgs.extend nonFlake.overlays.default).hk ? withConfig;
          }
          {
            label = "it is the same overlay the flake exports";
            ok =
              (plainPkgs.extend nonFlake.overlays.default).hk.withConfig cfg == overlaidPkgs.hk.withConfig cfg;
          }
        ];

        # The shell hook installs config-based hooks through a store-path-free dispatcher
        # and points each worktree's hooks at its own GC-rooted launcher, not at a raw
        # store path that Nix may collect.
        test-shellhook-install = pkgs.runCommand "test-shellhook-install" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q

          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"

          ${good.shellHook}

          git config --local --get-regexp '^hook\.hk-.*$' >installed
          cat installed

          for ev in pre-commit commit-msg pre-push; do
            grep -q "^hook.hk-$ev.command .*hk_nix run $ev --from-hook$" installed \
              || { echo "FAIL: $ev not pinned to the dispatcher" >&2; exit 1; }
            grep -qx "hook.hk-$ev.event $ev" installed \
              || { echo "FAIL: $ev has no event entry" >&2; exit 1; }
          done

          grep -q '|| hk run' installed \
            && { echo "FAIL: a bare hk survived the rewrite" >&2; exit 1; }

          grep -qF -- "${good.runtimeHk}/bin/hk" installed \
            && { echo "FAIL: a raw store path reached the shared config" >&2; exit 1; }

          grep -qF -- "$root" installed \
            && { echo "FAIL: a worktree launcher path reached the shared config" >&2; exit 1; }

          [ -L "$root" ] || { echo "FAIL: launcher was not created" >&2; exit 1; }
          [ "$(readlink "$root")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: launcher does not point at runtimeHk" >&2; exit 1; }

          [ "$(cat .git/hk-nix.installed)" = "${good.runtimeHk}" ] \
            || { echo "FAIL: marker not written" >&2; exit 1; }

          touch $out
        '';

        # The launcher must be registered as a GC root, not merely symlinked. The
        # build sandbox has no Nix daemon, so stand in for nix-store and assert the
        # shell hook asks it to root the right path.
        test-shellhook-gc-root = pkgs.runCommand "test-shellhook-gc-root" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q

          nix-store() {
            root=
            target=
            printf '%s\n' "$*" >> "$PWD/nix-store.log"
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --add-root) root=$2; shift 2 ;;
                --realise) target=$2; shift 2 ;;
                *) shift ;;
              esac
            done
            ln -sfn "$target" "$root"
          }
          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"

          ${good.shellHook}

          [ -f nix-store.log ] || { echo "FAIL: nix-store was not called" >&2; exit 1; }
          grep -qxF -- "--add-root $root --indirect --realise ${good.runtimeHk}" nix-store.log \
            || { cat nix-store.log >&2; echo "FAIL: nix-store did not indirectly root the launcher at runtimeHk" >&2; exit 1; }
          [ "$(readlink "$root")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: launcher does not point at runtimeHk" >&2; exit 1; }

          touch $out
        '';

        # If nix-store was unavailable during install, the next shell entry must
        # upgrade the plain symlink to a GC root instead of trusting the matching
        # install marker forever.
        test-shellhook-gc-root-retry = pkgs.runCommand "test-shellhook-gc-root-retry" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"

          # No nix-store in the sandbox: install falls back to a plain symlink.
          ( ${good.shellHook} ) 2>fallback
          grep -q 'WARNING: hk-nix: could not make .* a GC root' fallback \
            || { cat fallback >&2; echo "FAIL: no fallback warning" >&2; exit 1; }
          [ -L "$root" ] && [ "$(readlink "$root")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: fallback launcher not created" >&2; exit 1; }

          nix-store() {
            printf '%s\n' "$*" >> "$PWD/nix-store.log"
            ln -sfn "${good.runtimeHk}" "$root"
          }
          ( ${good.shellHook} ) 2>retry
          grep -q 'up to date' retry \
            || { cat retry >&2; echo "FAIL: retry did not stay up to date" >&2; exit 1; }
          grep -q 'updating' retry \
            && { cat retry >&2; echo "FAIL: retry reinstalled hooks" >&2; exit 1; }
          grep -qxF -- "--add-root $root --indirect --realise ${good.runtimeHk}" nix-store.log \
            || { cat nix-store.log >&2; echo "FAIL: retry did not register the GC root" >&2; exit 1; }

          # Once rooted, later shell entries must not call nix-store again.
          rm -f nix-store.log
          ( ${good.shellHook} ) 2>rooted
          grep -q 'up to date' rooted \
            || { cat rooted >&2; echo "FAIL: rooted repo not up to date" >&2; exit 1; }
          [ ! -e nix-store.log ] \
            || { cat nix-store.log >&2; echo "FAIL: re-rooted an already rooted launcher" >&2; exit 1; }

          touch $out
        '';

        # Re-entering the shell is a no-op; changing the config reinstalls. Watch tools
        # re-run the hook constantly, so the no-op case has to stay quiet.
        test-shellhook-idempotence = pkgs.runCommand "test-shellhook-idempotence" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"

          ( ${good.shellHook} ) 2>first
          grep -q 'updating' first || { cat first >&2; echo "FAIL: no install" >&2; exit 1; }

          ( ${good.shellHook} ) 2>second
          grep -q 'up to date' second || { cat second >&2; echo "FAIL: not idempotent" >&2; exit 1; }
          grep -q 'updating' second && { cat second >&2; echo "FAIL: reinstalled" >&2; exit 1; }

          # A different config must re-trigger, or a consumer edits hooks and the
          # old ones keep running.
          ( ${other.shellHook} ) 2>third
          grep -q 'updating' third || { cat third >&2; echo "FAIL: no re-trigger" >&2; exit 1; }
          [ "$(cat .git/hk-nix.installed)" = "${other.runtimeHk}" ] \
            || { echo "FAIL: marker not updated" >&2; exit 1; }
          [ "$(readlink "$root")" = "${other.runtimeHk}" ] \
            || { echo "FAIL: launcher not updated" >&2; exit 1; }

          # A launcher that vanished (copied .git, manual cleanup) must be rebuilt
          # even when the marker still agrees with the current config.
          rm -f "$root"
          ( ${other.shellHook} ) 2>fourth
          grep -q 'updating' fourth || { cat fourth >&2; echo "FAIL: missing launcher not repaired" >&2; exit 1; }
          [ -x "$root/bin/hk" ] || { echo "FAIL: launcher not recreated" >&2; exit 1; }
          [ "$(readlink "$root")" = "${other.runtimeHk}" ] \
            || { echo "FAIL: repaired launcher has the wrong target" >&2; exit 1; }

          # A dangling launcher (its target collected) is repaired the same way.
          rm -f "$root"
          ln -s /nix/store/00000000000000000000000000000000-missing "$root"
          ( ${other.shellHook} ) 2>fifth
          grep -q 'updating' fifth || { cat fifth >&2; echo "FAIL: dangling launcher not repaired" >&2; exit 1; }
          [ "$(readlink "$root")" = "${other.runtimeHk}" ] \
            || { echo "FAIL: dangling launcher not repointed" >&2; exit 1; }

          touch $out
        '';

        # The failure this design is most exposed to: hk absent from PATH, where
        # `--from-hook` exits 0 silently and the commit sails through unchecked.
        test-hook-without-devshell = pkgs.runCommand "test-hook-without-devshell" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          ${good.shellHook}

          # A subshell with an empty PATH, the way a hook fired by an IDE or a GUI
          # client sees it: no hk, no git, nothing. Scoped so the assertions below it
          # still have a shell to run in.
          (
            GIT=${pkgs.git}/bin/git
            export PATH=/nonexistent-on-purpose

            echo fine >ok.txt
            $GIT add ok.txt
            $GIT commit -q -m "test: clean tree" \
              || { echo "FAIL: a clean commit was blocked" >&2; exit 1; }

            echo bad >violation.bad
            $GIT add violation.bad
            if $GIT commit -q -m "test: seeded violation" 2>err; then
              echo "FAIL: the hook did not block a violation (silent pass)" >&2
              exit 1
            fi
          ) || exit 1

          touch $out
        '';

        # An hk-native builtin outside the dev shell: its command runs `hk util`, so hk
        # has to be on the step's own PATH. Nothing else here covers that, because every
        # other test step names its tool by store path.
        test-builtin-without-devshell = pkgs.runCommand "test-builtin-without-devshell" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          ${hkNative.shellHook}

          (
            GIT=${pkgs.git}/bin/git
            export PATH=/nonexistent-on-purpose

            echo seed >seed.txt
            $GIT add seed.txt
            if $GIT commit -q -m "not a conventional commit at all" 2>err; then
              echo "FAIL: the builtin did not reject a bad commit message" >&2
              exit 1
            fi
            grep -qi 'command not found' err \
              && { echo "FAIL: the builtin could not find hk on PATH" >&2; cat err >&2; exit 1; }

            $GIT commit -q -m "test: a conventional commit message" \
              || { echo "FAIL: a valid commit message was rejected" >&2; exit 1; }
          ) || exit 1

          touch $out
        '';

        # Outside the dev shell a step invoking `hk` by name must still find the
        # unwrapped hk bin on PATH, as hk install's generated hook command provided.
        test-hook-hk-on-path = pkgs.runCommand "test-hook-hk-on-path" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          ${hkOnPath.shellHook}

          (
            GIT=${pkgs.git}/bin/git
            # hk needs a shell from PATH; provide one, but deliberately omit hk so
            # only the hook's PATH addition can satisfy the step's bare `hk`.
            export PATH=${pkgs.bash}/bin:/nonexistent-on-purpose

            echo ok >ok.txt
            $GIT add ok.txt
            $GIT commit -q -m "test: bare hk on PATH" 2>err \
              || { ${pkgs.coreutils}/bin/cat err >&2; echo "FAIL: hook PATH lacks hk's unwrapped bin" >&2; exit 1; }
          ) || exit 1

          touch $out
        '';

        # HK=0 is hk's own escape hatch; it has to survive the rewrite.
        test-hook-escape-hatch = pkgs.runCommand "test-hook-escape-hatch" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          ${good.shellHook}

          echo bad >violation.bad
          git add violation.bad
          HK=0 git commit -q -m "test: bypass" \
            || { echo "FAIL: HK=0 did not bypass the hook" >&2; exit 1; }

          touch $out
        '';

        # The check derivation must actually fail on a violation, or CI is decoration.
        test-check-rejects-violation =
          pkgs.runCommand "test-check-rejects-violation"
            (sandboxEnv // { nativeBuildInputs = sandboxEnv.nativeBuildInputs ++ [ good.runtimeHk ]; })
            ''
              ${repoSetup}
              mkdir repo && cd repo && git init -q
              echo bad >violation.bad
              git add -A

              if hk run pre-commit --all --check; then
                echo "FAIL: hk accepted a seeded violation" >&2
                exit 1
              fi

              touch $out
            '';

        # In a worktree .git is a file, so anything that treats it as a directory or
        # writes a path next to it breaks.
        test-worktree = pkgs.runCommand "test-worktree" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          echo seed >seed.txt && git add -A && git commit -q -m "test: seed"
          git worktree add -q ../wt 2>/dev/null

          cd ../wt
          [ -f .git ] || { echo "FAIL: .git is not a file, test is void" >&2; exit 1; }

          nix-store() {
            root=
            target=
            printf '%s\n' "$*" >> "$PWD/nix-store.log"
            while [ "$#" -gt 0 ]; do
              case "$1" in
                --add-root) root=$2; shift 2 ;;
                --realise) target=$2; shift 2 ;;
                *) shift ;;
              esac
            done
            ln -sfn "$target" "$root"
          }

          ${good.shellHook}

          marker=$(git rev-parse --git-path hk-nix.installed)
          [ "$(cat "$marker")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: marker not written in the worktree" >&2; exit 1; }

          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"
          root_common=$(git rev-parse --path-format=absolute --git-common-dir)/hk-nix/runtime
          [ "$root" != "$root_common" ] \
            || { echo "FAIL: worktree launcher is shared with the main worktree" >&2; exit 1; }
          [ ! -e "$root_common" ] \
            || { echo "FAIL: launcher created in the shared git dir" >&2; exit 1; }
          git config --local --get-regexp '^hook\.hk-.*\.command$' \
            | grep -q "hk_nix run pre-commit --from-hook" \
            || { echo "FAIL: hooks not installed from the worktree" >&2; exit 1; }
          [ "$(readlink "$root")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: launcher not rooted from the worktree" >&2; exit 1; }
          grep -qxF -- "--add-root $root --indirect --realise ${good.runtimeHk}" nix-store.log \
            || { cat nix-store.log >&2; echo "FAIL: linked worktree launcher was not GC-rooted" >&2; exit 1; }

          touch $out
        '';

        # Linked worktrees share one .git/config but each checks out its own branch, with
        # its own config, marker, and GC-rooted launcher. A commit has to run the config
        # of the worktree it is made in, whichever worktree installed last, and however
        # the shared hook entries were changed behind the shell hook's back.
        test-worktree-isolation = pkgs.runCommand "test-worktree-isolation" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          echo seed >seed.txt && git add -A && git commit -q -m "test: seed"
          git worktree add -q ../wt 2>/dev/null
          git worktree add -q ../plain 2>/dev/null

          allows() {
            echo x >"$1" && git add "$1"
            git commit -q -m "test: add $1" 2>err \
              || { cat err >&2; echo "FAIL: $PWD rejected $1" >&2; exit 1; }
          }
          rejects() {
            echo x >"$1" && git add "$1"
            if git commit -q -m "test: add $1" 2>err; then
              echo "FAIL: $PWD accepted $1" >&2
              exit 1
            fi
            git reset -q
            rm "$1"
          }

          # repo runs `good` (rejects *.bad); wt runs `other` (rejects *.alsobad).
          ( ${good.shellHook} )
          ( cd ../wt && ${other.shellHook} )

          root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"
          [ "$(readlink "$root")" = "${good.runtimeHk}" ] \
            || { echo "FAIL: main worktree launcher changed" >&2; exit 1; }
          (
            cd ../wt
            root="$(dirname "$(git rev-parse --path-format=absolute --git-path hk-nix.installed)")/hk-nix/runtime"
            [ "$(readlink "$root")" = "${other.runtimeHk}" ]
          ) || { echo "FAIL: linked worktree launcher changed" >&2; exit 1; }

          # Re-entering a shell, as direnv does, must not hand repo over to wt's config.
          ( ${good.shellHook} )

          rejects a.bad
          allows a.alsobad
          ( cd ../wt && rejects b.alsobad && allows b.bad ) || exit 1

          # An uninstall from any worktree removes the shared entries; the next shell
          # entry has to put them back even though this worktree's marker still matches.
          ( cd ../wt && ${other.runtimeHk}/bin/hk uninstall >/dev/null 2>&1 )
          ( ${good.shellHook} )
          rejects c.bad

          # A worktree that never entered a dev shell must not borrow another worktree's
          # config. It stops the commit and says how to skip the hooks instead.
          (
            cd ../plain
            echo x >d.alsobad && git add d.alsobad
            if git commit -q -m "test: add d.alsobad" 2>err; then
              echo "FAIL: a worktree without hooks installed committed" >&2
              exit 1
            fi
            grep -q 'HK=0' err || { cat err >&2; echo "FAIL: no hint about HK=0" >&2; exit 1; }
            HK=0 git commit -q -m "test: add d.alsobad" \
              || { echo "FAIL: HK=0 did not bypass the hook" >&2; exit 1; }
          ) || exit 1

          touch $out
        '';

        # Installing one worktree's config must add its hooks without dropping events
        # another worktree declares, and re-entering must still see both.
        test-worktree-event-union = pkgs.runCommand "test-worktree-event-union" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          echo seed >seed.txt && git add -A && git commit -q -m "test: seed"
          git worktree add -q ../a 2>/dev/null
          git worktree add -q ../b 2>/dev/null

          ( cd ../a && ${preCommitOnly.shellHook} )
          ( cd ../b && ${commitMsgOnly.shellHook} )

          git config --local --get-all hook.hk-pre-commit.command >/dev/null \
            || { echo "FAIL: pre-commit hook was dropped" >&2; exit 1; }
          git config --local --get-all hook.hk-commit-msg.command >/dev/null \
            || { echo "FAIL: commit-msg hook was dropped" >&2; exit 1; }

          ( cd ../a && ${preCommitOnly.shellHook} ) 2>reenter
          grep -q 'up to date' reenter || { cat reenter >&2; echo "FAIL: not idempotent across worktrees" >&2; exit 1; }
          git config --local --get-all hook.hk-pre-commit.command >/dev/null \
            || { echo "FAIL: pre-commit hook was dropped on re-entry" >&2; exit 1; }
          git config --local --get-all hook.hk-commit-msg.command >/dev/null \
            || { echo "FAIL: commit-msg hook was dropped on re-entry" >&2; exit 1; }

          # A full uninstall wipes every worktree's shared entries. Re-entering one
          # worktree must restore the union, not only its own events, or a commit in
          # the other worktree can skip its event hook silently.
          ( cd ../a && ${preCommitOnly.runtimeHk}/bin/hk uninstall >/dev/null 2>&1 )
          git config --local --get-all hook.hk-pre-commit.command >/dev/null 2>&1 \
            && { echo "FAIL: test setup: uninstall left hooks behind" >&2; exit 1; }

          ( cd ../a && ${preCommitOnly.shellHook} ) 2>reinstall
          grep -q 'updating' reinstall \
            || { cat reinstall >&2; echo "FAIL: uninstall did not trigger reinstall" >&2; exit 1; }
          git config --local --get-all hook.hk-pre-commit.command >/dev/null \
            || { echo "FAIL: pre-commit hook not restored" >&2; exit 1; }
          git config --local --get-all hook.hk-commit-msg.command >/dev/null \
            || { echo "FAIL: other worktree's commit-msg hook not restored" >&2; exit 1; }

          (
            cd ../b
            echo x >bad.bad && git add bad.bad
            if git commit -q -m "test: add bad.bad" 2>err; then
              echo "FAIL: commit in the other worktree skipped its commit-msg hook" >&2
              exit 1
            fi
          ) || exit 1

          touch $out
        '';

        # Top-level `steps` makes hk create a `pre-commit` hook that `settings.hooks` does
        # not mention, so the installed events have to come from hk, not from Nix.
        test-top-level-steps = pkgs.runCommand "test-top-level-steps" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          ${topLevelSteps.shellHook}

          git config --local --get-all hook.hk-pre-commit.event | grep -qx pre-commit \
            || { echo "FAIL: the implicit pre-commit hook was not installed" >&2; exit 1; }

          echo x >a.bad && git add a.bad
          if git commit -q -m "test: add a.bad" 2>err; then
            echo "FAIL: the implicit pre-commit hook did not run" >&2
            exit 1
          fi
          grep -q 'reject_bad' err \
            || { cat err >&2; echo "FAIL: the commit was not stopped by the step" >&2; exit 1; }

          touch $out
        '';

        # `git worktree add` runs post-checkout in the new worktree before its dev shell
        # can install anything. That must not fail the command, while a commit there
        # still must not pass unchecked.
        test-worktree-add-post-checkout = pkgs.runCommand "test-worktree-add-post-checkout" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q
          echo seed >seed.txt && git add -A && git commit -q -m "test: seed"
          ${postCheckout.shellHook}

          git config --local --get-all hook.hk-post-checkout.event | grep -qx post-checkout \
            || { echo "FAIL: post-checkout not installed, test is void" >&2; exit 1; }
          git worktree add -q ../new \
            || { echo "FAIL: git worktree add failed" >&2; exit 1; }

          cd ../new
          echo x >a.txt && git add a.txt
          if git commit -q -m "test: add a.txt" 2>err; then
            echo "FAIL: a worktree without hooks installed committed" >&2
            exit 1
          fi

          touch $out
        '';

        # Two dev shells entered at once race for .git/config's lock, which git does not
        # wait for. A lock released while the shell hook runs is waited out; one that is
        # never released must not leave a marker behind, or a commit runs this worktree's
        # previous config.
        test-shellhook-config-locked = pkgs.runCommand "test-shellhook-config-locked" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q

          touch .git/config.lock
          ( sleep 2 && rm .git/config.lock ) &
          ( ${good.shellHook} ) 2>first
          wait
          [ "$(cat .git/hk-nix.installed)" = "${good.runtimeHk}" ] \
            || { cat first >&2; echo "FAIL: did not wait out a released lock" >&2; exit 1; }

          # `good` is installed. Switching this worktree to a config with an event that
          # still has to be registered, while the lock is held throughout, has to fail
          # closed rather than keep running `good`.
          touch .git/config.lock
          ( ${postCheckout.shellHook} ) 2>second
          grep -q 'ERROR' second || { cat second >&2; echo "FAIL: no error" >&2; exit 1; }
          [ ! -e .git/hk-nix.installed ] || { echo "FAIL: stale marker kept" >&2; exit 1; }
          rm .git/config.lock

          echo x >a.txt && git add a.txt
          if git commit -q -m "test: add a.txt" 2>err; then
            echo "FAIL: a commit passed after a failed install" >&2
            exit 1
          fi

          ( ${postCheckout.shellHook} ) 2>third
          [ "$(cat .git/hk-nix.installed)" = "${postCheckout.runtimeHk}" ] \
            || { cat third >&2; echo "FAIL: no retry on the next shell entry" >&2; exit 1; }

          touch $out
        '';

        # Entries an older hk-nix wrote pin one worktree's runtimeHk. They are moved onto
        # the dispatcher, events this config does not declare included, because another
        # worktree's config may declare them.
        test-shellhook-migration = pkgs.runCommand "test-shellhook-migration" sandboxEnv ''
          ${repoSetup}
          mkdir repo && cd repo && git init -q

          pinned='test "''${HK:-1}" = "0" || ${other.runtimeHk}/bin/hk run'
          git config --local hook.hk-pre-commit.command "$pinned pre-commit --from-hook"
          git config --local hook.hk-pre-commit.event pre-commit
          git config --local hook.hk-post-checkout.command "$pinned post-checkout --from-hook"
          git config --local hook.hk-post-checkout.event post-checkout

          ${good.shellHook}

          git config --local --get-regexp '^hook\.hk-.*$' >installed
          cat installed
          grep -q '${builtins.storeDir}' installed \
            && { echo "FAIL: a pinned store path survived" >&2; exit 1; }
          grep -q '^hook.hk-post-checkout.command .*hk_nix run post-checkout --from-hook$' installed \
            || { echo "FAIL: an undeclared event was dropped" >&2; exit 1; }

          echo x >a.bad && git add a.bad
          if git commit -q -m "test: add a.bad" 2>err; then
            echo "FAIL: the migrated pre-commit hook did not run this worktree's config" >&2
            exit 1
          fi

          touch $out
        '';
      }
      // lib.optionalAttrs (hkRelease.assets ? ${pkgs.stdenv.hostPlatform.system}) {
        # The release binary end to end: the schema from the matching source tarball
        # has to parse under that binary, and the step it declares has to fire.
        test-hk-bin =
          pkgs.runCommand "test-hk-bin"
            (sandboxEnv // { nativeBuildInputs = sandboxEnv.nativeBuildInputs ++ [ hkBinResult.runtimeHk ]; })
            ''
              ${repoSetup}
              hk --version | grep -q '${hkBin.version}' \
                || { echo "FAIL: not the pinned release binary" >&2; exit 1; }

              mkdir repo && cd repo && git init -q
              echo bad >violation.bad
              git add -A

              if hk run pre-commit --all --check; then
                echo "FAIL: the release binary accepted a seeded violation" >&2
                exit 1
              fi

              touch $out
            '';
      };
    };
}
