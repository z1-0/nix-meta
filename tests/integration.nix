# Integration tests through the real nix-ast pipeline (parse/eval/render).
#
# These use IFD and build the nix-ast CLI, so they are slower than unit.nix.
# Returns the failures (runTests) for the test flake to report.
{ lib, pkgs }:

let
  inherit (lib) parse render get set remove;
  inherit (pkgs.lib.debug) runTests;
  test = expr: expected: { inherit expr expected; };

  sample = pkgs.writeText "sample.nix" "{ _meta = { v = 1; }; a = 1; }";
  plain = pkgs.writeText "plain.nix" "{ a = 1; }";
  letWrapper = pkgs.writeText "let-wrapper.nix" "let x = 1; in { a = 1; }";
  scalar = pkgs.writeText "scalar.nix" "42";

  # `_meta` values that reference the scope around them.
  letScope = pkgs.writeText "let-scope.nix" ''
    let
      label = "prod";
    in
    {
      _meta = { region = label; };
      region = label;
    }
  '';
  letMeta = pkgs.writeText "let-meta.nix" ''
    let
      label = "prod";
      _meta = { region = label; };
    in
    { region = label; }
  '';
  withScope = pkgs.writeText "with-scope.nix" ''
    with { label = "prod"; };
    {
      _meta = { region = label; };
      region = label;
    }
  '';
  recScope = pkgs.writeText "rec-scope.nix" ''
    rec {
      label = "prod";
      _meta = { region = label; };
      region = label;
    }
  '';
  absScope = pkgs.writeText "abs-scope.nix" ''
    { label }: {
      _meta = { region = "prod"; };
      region = label;
    }
  '';
  # `assert` condition uses a lambda param. The condition must not be forced.
  assertScope = pkgs.writeText "assert-scope.nix" ''
    { stdenv }: assert stdenv.isLinux; { _meta = { region = "prod"; }; }
  '';

  parse1 = f: builtins.head (parse pkgs [ f ]);
  render1 = ast: builtins.head (render pkgs [ ast ]);
  get1 = ast: builtins.head (get pkgs [ ast ]);
in
runTests {

    test_integration_parse_get = test (get1 (parse1 sample)) { v = 1; };
    test_integration_parse_get_null = test (get1 (parse1 plain)) null;
    test_integration_set_render_reparse = test (get1 (parse1 (render1 (set { w = 2; } (parse1 sample))))) { w = 2; };
    test_integration_remove_render_reparse = test (get1 (parse1 (render1 (remove (parse1 sample))))) null;
    test_integration_set_through_let_wrapper = test (get1 (parse1 (render1 (set { w = 2; } (parse1 letWrapper))))) { w = 2; };
    test_integration_noop_on_scalar = test (get1 (set { w = 2; } (parse1 scalar))) null;

    # `_meta` is evaluated in its surrounding scope, not in isolation.
    test_integration_meta_uses_let_scope = test (get1 (parse1 letScope)) { region = "prod"; };
    test_integration_meta_in_let = test (get1 (parse1 letMeta)) { region = "prod"; };
    test_integration_meta_uses_with_scope = test (get1 (parse1 withScope)) { region = "prod"; };
    test_integration_meta_uses_rec_scope = test (get1 (parse1 recScope)) { region = "prod"; };
    test_integration_meta_in_lambda = test (get1 (parse1 absScope)) { region = "prod"; };
    # The condition is never forced, so an assert on a lambda param still yields metadata.
    test_integration_assert_param_not_forced = test (get1 (parse1 assertScope)) { region = "prod"; };
    test_integration_assert_does_not_break_batch = test (get pkgs (parse pkgs [ assertScope sample ])) [ { region = "prod"; } { v = 1; } ];

}
