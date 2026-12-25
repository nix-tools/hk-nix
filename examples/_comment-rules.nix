# ast-grep rules for strip-comments.nix, built into the store rather than left in the repository
# root, so they are pinned to the hook that reads them.
#
# ast-grep looks for an sgconfig.yml naming the directories its rules live in. `fix: ""` replaces a
# matched node with nothing, which is how a scan becomes a removal.
{ runCommand, writeText }:
let
  sgconfig = writeText "sgconfig.yml" ''
    ruleDirs:
      - rules
  '';

  # Rust distinguishes doc comments from ordinary ones in the grammar, so the rule can keep `///`
  # and `//!` and take everything else.
  rust = writeText "rust.yml" ''
    id: rust-comment
    language: rust
    severity: error
    message: only rustdoc comments are allowed
    rule:
      any:
        - kind: line_comment
        - kind: block_comment
      not:
        has:
          kind: doc_comment
    fix: ""
  '';

  nix = writeText "nix.yml" ''
    id: nix-comment
    language: nix
    severity: error
    message: no comments are allowed in Nix
    rule:
      kind: comment
    fix: ""
  '';

  # hashpinner annotates a SHA-pinned `uses:` line with the release tag and date, as in
  # `uses: actions/checkout@<sha> # v7.0.1, 2026-07-17`. The annotation is what makes a bare
  # digest reviewable, and hashpinner writes it back on the next bump, so the YAML rule keeps a
  # comment when it follows a `uses:` mapping and has that shape. Everything else still goes.
  yaml = writeText "yaml.yml" ''
    id: yaml-comment
    language: yaml
    severity: error
    message: only hashpinner pin comments are allowed in YAML
    rule:
      kind: comment
      not:
        all:
          - follows:
              pattern: 'uses: $X'
              stopBy: neighbor
          - regex: '^# (no tag|v?[0-9][^, ]*), [0-9]{4}-[0-9]{2}-[0-9]{2}$'
    fix: ""
  '';

  # A shebang is a comment to the grammar and the kernel disagrees, so shell gets this one exception.
  bash = writeText "bash.yml" ''
    id: bash-comment
    language: bash
    severity: error
    message: no comments are allowed in shell
    rule:
      kind: comment
      not:
        regex: '^#!'
    fix: ""
  '';
in
runCommand "comment-rules" { } ''
  mkdir -p $out/rules
  cp ${sgconfig} $out/sgconfig.yml
  cp ${rust} $out/rules/rust.yml
  cp ${nix} $out/rules/nix.yml
  cp ${yaml} $out/rules/yaml.yml
  cp ${bash} $out/rules/bash.yml
''
