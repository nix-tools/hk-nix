# Regenerate crate2nix's Cargo.nix, or verify that it matches Cargo.toml and Cargo.lock.
#
# Committing the generated file is what keeps the Nix build free of import-from-derivation, but it
# drifts whenever a dependency changes, and a stale Cargo.nix is invisible to cargo: it only breaks
# in the Nix build. So pre-push regenerates it and compares, the same way cargo-readme compares its
# output against README.md.
#
# The generator writes beside the real file rather than into a temporary directory, because
# crate2nix records crate source paths relative to its output; anywhere else yields absolute
# `../..` paths that never match. It also records its own argv in a three-line header, which
# differs for every output path, so the diff starts below it.
#
# Without `--check` the same script regenerates in place, so `just cargo-nix` and the hook share
# one implementation.
{ inputs, ... }:
{
  imports = [ inputs.hk-nix.flakeModules.default ];

  perSystem =
    { pkgs, lib, ... }:
    let
      cargo-nix = pkgs.writeShellApplication {
        name = "cargo-nix";
        runtimeInputs = [
          pkgs.crate2nix
          pkgs.git
          pkgs.diffutils
          pkgs.coreutils
        ];
        text = ''
          root="$(git rev-parse --show-toplevel)"
          cd "$root"

          if [ "''${1:-}" != "--check" ]; then
            crate2nix generate
            exit 0
          fi

          tmp="$root/.Cargo.nix.check"
          hashes="$root/.crate-hashes.check.json"
          trap 'rm -f "$tmp" "$hashes"' EXIT
          crate2nix generate -o "$tmp" -h "$hashes" >/dev/null

          if diff <(tail -n +4 Cargo.nix) <(tail -n +4 "$tmp"); then
            echo "Cargo.nix is up to date."
          else
            echo "Cargo.nix is out of date. Run \`cargo-nix\` and commit the result." >&2
            exit 1
          fi
        '';
      };
    in
    {
      hk-nix.settings.hooks."pre-push".steps.cargo-nix.check =
        "${lib.getExe cargo-nix} --check";
    };
}
