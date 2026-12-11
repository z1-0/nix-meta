# Differential tests: the oracle is Nix itself.
#
# Every case below is one source string. `get` reads it through nix-ast, and
# `import` evaluates the same file directly. The two must agree: same value when
# both succeed, and both reject when Nix rejects.
#
# Why this file exists: hand-written expectations encode whatever the library
# currently does, so they cannot catch the library inventing semantics Nix does
# not have. Reading only the first `_meta` binding was that kind of bug -- every
# unit test agreed with the implementation while the result differed from Nix.
#
# Scope: only expressions whose own value is an attribute set. For a `let`,
# `with`, `assert` or lambda container the imported value has no `_meta`
# attribute at all, so Nix has nothing to compare against; integration.nix
# covers those. Cases whose failure only surfaces inside the nix-ast eval build
# (an undefined variable, for instance) cannot be caught by `tryEval` and are
# left to the external checks.
{ lib, pkgs }:

let
  inherit (lib) parse get;
  inherit (pkgs.lib.debug) runTests;

  # `tryEval (deepSeq v v)' keeps the value on success and yields
  # `{ success = false; value = false; }' on failure, so the whole record
  # compares equal only when both sides agree.
  #
  # Only expressions Nix can evaluate belong here. `tryEval' catches `throw'
  # and `assert' but not a parse-time error such as a repeated attribute or an
  # undefined variable, so a case Nix rejects would abort the build instead of
  # being compared. The library's rejection of those definitions is asserted in
  # integration.nix.
  nixSide =
    src:
    let
      file = pkgs.writeText "differential-case.nix" src;
      value = (import file)._meta or null;
    in
    builtins.tryEval (builtins.deepSeq value value);

  libSide =
    src:
    let
      file = pkgs.writeText "differential-case.nix" src;
      value = builtins.head (get pkgs (parse pkgs [ file ]));
    in
    builtins.tryEval (builtins.deepSeq value value);

  # `expr' is the library's answer, `expected' Nix's, so a failure shows both.
  agrees = src: {
    expr = libSide src;
    expected = nixSide src;
  };

  cases = {
    # One binding, plain and dotted.
    test_plain = "{ _meta = { a = 1; }; }";
    test_none = "{ a = 1; }";
    test_dotted = "{ _meta.enable = false; }";
    test_dotted_nested = "{ _meta.scope.owner = \"alice\"; }";
    test_quoted_key = "{ _meta.\"app.kubernetes.io/name\" = \"x\"; }";

    # Several bindings merge, in both orders. Nix merges two attribute sets
    # recursively and rejects any other pair.
    test_set_then_dotted = "{ _meta = { hosts = [ \"laptop\" ]; }; _meta.enable = false; }";
    test_dotted_then_set = "{ _meta.enable = false; _meta = { hosts = [ \"laptop\" ]; }; }";
    test_two_plain_sets = "{ _meta = { a = 1; }; _meta = { b = 2; }; }";
    test_two_dotted = "{ _meta.a = 1; _meta.b = 2; }";
    test_deep_merge = "{ _meta = { a = { x = 1; }; }; _meta.a.y = 2; }";
    test_empty_then_dotted = "{ _meta = { }; _meta.a = 1; }";
    test_merge_three = "{ _meta.a = 1; _meta = { b = 2; }; _meta.c = 3; }";

    # `rec' takes the scope of the first definition, so only the left-hand side
    # may reference its own keys.
    test_two_rec_sets = "{ _meta = rec { a = 1; }; _meta = rec { b = 2; }; }";
    test_rec_then_plain_sees_keys = "{ _meta = rec { a = 1; }; _meta = { b = a; }; }";
    test_rec_self_reference = "rec { _meta = { a = 1; b = _meta.a; }; }";
    test_nested_rec = "{ _meta = { outer = rec { a = 1; b = a; }; }; }";
    test_rec_shadow = "let a = \"outer\"; in { _meta = rec { a = 1; b = a; }; }";

    # A set holding `inherit' has no key to flatten, so it merges whole.
    test_inherit_sets = "let x = 1; y = 2; in { _meta = { inherit x; }; _meta = { inherit y; }; }";

    # Keys that only exist at run time resolve the way Nix resolves them.
    test_dynamic_key = "let k = \"enable\"; in { _meta.\${k} = false; }";
    test_dynamic_key_nested = "let k = \"owner\"; in { _meta.scope.\${k} = \"alice\"; }";
    test_dynamic_key_two = "let a = \"p\"; b = \"q\"; in { _meta.\${a} = 1; _meta.\${b} = 2; }";
    test_dynamic_key_literal = "{ _meta.\${\"owner\"} = \"alice\"; }";
  };
in
runTests (builtins.mapAttrs (name: src: agrees src) cases)
