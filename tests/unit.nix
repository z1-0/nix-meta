# Pure Nix unit tests for nix-meta (no IFD).
#
# `set` and `remove` are pure AST rewrites, so they are tested here against
# hand-built ASTs. `get` evaluates through `render` + `import`, which is IFD,
# so it is covered end to end by integration.nix instead.
#
# Returns the failures (runTests) for the test flake to report.
{ lib, pkgs }:

let
  inherit (lib) match syntax toAST;
  inherit (syntax) mkNamedVar mkStaticKey mkLet mkWith mkAssert mkAbs mkParam mkSym mkBool mkInt mkSet;

  isMetaBinding =
    binding:
    match binding {
      NamedVar = { attrPath, ... }:
        attrPath != [ ]
        && (let h = builtins.head attrPath; in h.tag == "StaticKey" && h.contents == "_meta");
      _ = _: false;
    };

  # Count `_meta` bindings left in a container, to assert `set` collapses them.
  # Written with `if` rather than `match` so wrapper recursion cannot fall
  # through to the catch-all branch.
  metaCount =
    ast:
    if ast.tag == "Set" then
      builtins.length (builtins.filter isMetaBinding ast.bindings)
    else if ast.tag == "Let" then
      let n = builtins.length (builtins.filter isMetaBinding ast.bindings); in
      if n > 0 then n else metaCount ast.body
    else if ast.tag == "With" || ast.tag == "Assert" || ast.tag == "Abs" then
      metaCount ast.body
    else
      0;

  # Read the `_meta` value a container holds, without evaluating it. Wrapper
  # layers are peeled, as `set` places `_meta` in the container underneath them.
  metaValue =
    ast:
    if ast.tag == "Set" then
      let metas = builtins.filter isMetaBinding ast.bindings; in
      if metas == [ ] then null else (builtins.head metas).value
    else if ast.tag == "Let" then
      let metas = builtins.filter isMetaBinding ast.bindings; in
      if metas == [ ] then metaValue ast.body else (builtins.head metas).value
    else if ast.tag == "With" || ast.tag == "Assert" || ast.tag == "Abs" then
      metaValue ast.body
    else
      null;

  # `set`/`remove` never reach for `render`, so the real lib is enough here.
  inherit (pkgs.lib.debug) runTests;
  test = expr: expected: { inherit expr expected; };
  # tryEval only reaches WHNF; deepSeq forces the value so lazy throws surface
  assertThrows = expr: test (!(builtins.tryEval (builtins.deepSeq expr true)).success) true;

  # --- fixtures ---
  m = { t = 1; };
  m2 = { t = 2; };
  other = mkNamedVar [ (mkStaticKey "x") ] (mkInt 1);
  mkMeta = v: mkNamedVar [ (mkStaticKey "_meta") ] (toAST v);
  metaBinding = mkMeta { v = 1; };

  setA = toAST { a = 1; b = "x"; };
  setB = toAST { _meta = { v = 1; }; a = 1; b = "x"; };
  emptySet = mkSet false [ ];
  recSet = mkSet true [ other ];
  letA = mkLet [ other ] setA;
  letB = mkLet [ other ] setB;
  letOnlyMeta = mkLet [ metaBinding ] setA;
  letMixedMeta = mkLet [ metaBinding other ] setA;
  letTwoMeta = mkLet [ metaBinding (mkMeta { w = 2; }) other ] setA;
  letFallback = mkLet [ other ] (mkInt 1);
  withA = mkWith (mkSym "pkgs") setA;
  withB = mkWith (mkSym "pkgs") setB;
  assertA = mkAssert (mkBool true) setA;
  assertB = mkAssert (mkBool true) setB;
  absA = mkAbs (mkParam "x") setA;
  intA = mkInt 1;
  deep = mkLet [ other ] (mkWith (mkSym "pkgs") (mkAssert (mkBool true) (mkAbs (mkParam "x") setA)));
  nestedMeta = mkLet [ other ] (mkWith (mkSym "pkgs") (mkAssert (mkBool true) (mkAbs (mkParam "x") setB)));
in
runTests {

    # --- set ---
    test_set_embeds_in_plain_set = test (metaValue (lib.set m setA)) (toAST m);
    test_set_replaces_existing = test (metaValue (lib.set m setB)) (toAST m);
    test_set_replaces_all_duplicate_meta = test (metaValue (lib.set m letTwoMeta)) (toAST m);
    test_set_noop_without_container = test (lib.set m intA) intA;
    test_set_embeds_in_empty_set = test (metaValue (lib.set m emptySet)) (toAST m);
    test_set_embeds_in_recursive_set = test (metaValue (lib.set m recSet)) (toAST m);
    test_set_through_with = test (metaValue (lib.set m withA)) (toAST m);
    test_set_through_assert = test (metaValue (lib.set m assertA)) (toAST m);
    test_set_through_abs = test (metaValue (lib.set m absA)) (toAST m);
    test_set_deep_nested = test (metaValue (lib.set m deep)) (toAST m);
    test_set_let_fallback_container = test (metaValue (lib.set m letFallback)) (toAST m);
    # toAST rejects functions and derivations (the set stays lazy, so the test calls toAST directly)
    test_set_throws_on_function_meta = assertThrows (toAST (x: x));
    test_set_throws_on_derivation_meta = assertThrows (toAST (builtins.derivation { name = "x"; builder = "/bin/false"; system = "x86_64-linux"; }));

    # `set` collapses every `_meta` binding, so dotted keys do not survive it.
    test_set_collapses_duplicate_meta = test (metaCount (lib.set m letTwoMeta)) 1;
    test_set_collapses_dotted_meta = test (metaCount (lib.set m (toAST { _meta.a = 1; _meta.b = 2; }))) 1;
    test_set_value_is_the_given_one = test (metaValue (lib.set m letTwoMeta)) (toAST m);

    # --- remove ---
    test_remove_strips_existing = test (lib.remove setB) setA;
    test_remove_noop_without_meta = test (lib.remove setA) setA;
    test_remove_let_only_meta_returns_body = test (lib.remove letOnlyMeta) setA;
    test_remove_let_mixed_keeps_others = test (lib.remove letMixedMeta) letA;
    test_remove_two_meta_drops_both = test (lib.remove letTwoMeta) letA;
    test_remove_through_with = test (lib.remove withB) (mkWith (mkSym "pkgs") setA);
    test_remove_through_assert = test (lib.remove assertB) (mkAssert (mkBool true) setA);
    test_remove_deep_nested = test (lib.remove nestedMeta) deep;
    test_remove_noop_without_container = test (lib.remove intA) intA;
    test_remove_noop_on_empty_set = test (lib.remove emptySet) emptySet;
    test_remove_drops_dotted_meta = test (metaCount (lib.remove (toAST { _meta.a = 1; _meta.b = 2; }))) 0;

    # --- round-trip properties ---
    test_roundtrip_plain_set = test (lib.remove (lib.set m setA)) setA;
    test_roundtrip_empty_set = test (lib.remove (lib.set m emptySet)) emptySet;
    test_roundtrip_recursive_set = test (lib.remove (lib.set m recSet)) recSet;
    test_roundtrip_let = test (lib.remove (lib.set m letA)) letA;
    test_roundtrip_with = test (lib.remove (lib.set m withA)) withA;
    test_roundtrip_assert = test (lib.remove (lib.set m assertA)) assertA;
    test_roundtrip_abs = test (lib.remove (lib.set m absA)) absA;
    test_roundtrip_deep = test (lib.remove (lib.set m deep)) deep;
    test_set_twice_latest_wins = test (metaValue (lib.set m2 (lib.set m setA))) (toAST m2);

}
