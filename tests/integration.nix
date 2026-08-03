# Integration tests through the real nix-ast pipeline (parse/eval/render).
#
# These tests use IFD and build the nix-ast CLI, so they run slower than
# tests.nix; skip them when you only want the pure unit tests.
#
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

}
