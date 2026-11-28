# Pure Nix unit tests for nix-meta (no IFD).
#
# `get` runs against a second lib instance with a mocked `eval` that resolves
# the scope-preserving expressions `get` builds back to the metadata ASTs, so
# tests exercise the find/zip/order logic without building the nix-ast CLI.
# integration.nix covers the real parse/eval/render pipeline.
#
# Returns the failures (runTests) for the test flake to report.
{ lib, pkgs }:

let
  inherit (lib) match syntax toAST;
  inherit (syntax) isStaticKey mkNamedVar mkStaticKey mkLet mkWith mkAssert mkAbs mkParam mkSym mkBool mkInt mkSet;

  isMetaBinding =
    binding:
    match binding {
      NamedVar = { attrPath, ... }:
        attrPath != [ ]
        && (let h = builtins.head attrPath; in isStaticKey h && h.contents == "_meta");
      _ = _: false;
    };

  # Mock eval: unwrap let/with/assert and read `_meta` from the selected set.
  # Unit fixtures use plain `_meta` (no dotted path), so the select path is
  # always just `_meta`.
  resolve =
    ast:
    match ast {
      Select = { expr, ... }:
        match expr {
          Set = { bindings, ... }:
            let metas = builtins.filter isMetaBinding bindings; in
            if metas == [] then null else (builtins.head metas).value;
          _ = _: ast;
        };
      Let = { body, ... }: resolve body;
      With = { body, ... }: resolve body;
      Assert = { body, ... }: resolve body;
      _ = _: ast;
    };

  # lib instance with a mock eval: `get` results equal the metadata ASTs
  mockAst = { lib = lib // { eval = pkgs: asts: map resolve asts; }; };
  mock = import ../default.nix { nix-ast = mockAst; };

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

  get = asts: mock.get pkgs asts;
in
runTests {

    # --- set ---
    test_set_embeds_in_plain_set = test (get [ (mock.set m setA) ]) [ (toAST m) ];
    test_set_replaces_existing = test (get [ (mock.set m setB) ]) [ (toAST m) ];
    test_set_replaces_all_duplicate_meta = test (get [ (mock.set m letTwoMeta) ]) [ (toAST m) ];
    test_set_noop_without_container = test (mock.set m intA) intA;
    test_set_embeds_in_empty_set = test (get [ (mock.set m emptySet) ]) [ (toAST m) ];
    test_set_embeds_in_recursive_set = test (get [ (mock.set m recSet) ]) [ (toAST m) ];
    test_set_through_with = test (get [ (mock.set m withA) ]) [ (toAST m) ];
    test_set_through_assert = test (get [ (mock.set m assertA) ]) [ (toAST m) ];
    test_set_through_abs = test (get [ (mock.set m absA) ]) [ (toAST m) ];
    test_set_deep_nested = test (get [ (mock.set m deep) ]) [ (toAST m) ];
    test_set_let_fallback_container = test (get [ (mock.set m letFallback) ]) [ (toAST m) ];
    # toAST rejects functions and derivations (set stays lazy, so test toAST directly)
    test_set_throws_on_function_meta = assertThrows (toAST (x: x));
    test_set_throws_on_derivation_meta = assertThrows (toAST (builtins.derivation { name = "x"; builder = "/bin/false"; system = "x86_64-linux"; }));

    # --- remove ---
    test_remove_strips_existing = test (mock.remove setB) setA;
    test_remove_noop_without_meta = test (mock.remove setA) setA;
    test_remove_let_only_meta_returns_body = test (mock.remove letOnlyMeta) setA;
    test_remove_let_mixed_keeps_others = test (mock.remove letMixedMeta) letA;
    test_remove_two_meta_drops_both = test (mock.remove letTwoMeta) letA;
    test_remove_through_with = test (mock.remove withB) (mkWith (mkSym "pkgs") setA);
    test_remove_through_assert = test (mock.remove assertB) (mkAssert (mkBool true) setA);
    test_remove_deep_nested = test (mock.remove nestedMeta) deep;
    test_remove_noop_without_container = test (mock.remove intA) intA;
    test_remove_noop_on_empty_set = test (mock.remove emptySet) emptySet;

    # --- get (structure, mock eval) ---
    test_get_order_preserved = test (get [ setB intA setA ]) [ (toAST { v = 1; }) null null ];
    test_get_empty_input = test (get [ ]) [ ];
    test_get_all_null = test (get [ intA intA ]) [ null null ];
    test_get_from_let_container = test (get [ letB ]) [ (toAST { v = 1; }) ];
    test_get_from_let_only_meta = test (get [ letOnlyMeta ]) [ (toAST { v = 1; }) ];
    test_get_from_deep_nested = test (get [ nestedMeta ]) [ (toAST { v = 1; }) ];

    # --- round-trip properties ---
    test_roundtrip_plain_set = test (mock.remove (mock.set m setA)) setA;
    test_roundtrip_empty_set = test (mock.remove (mock.set m emptySet)) emptySet;
    test_roundtrip_recursive_set = test (mock.remove (mock.set m recSet)) recSet;
    test_roundtrip_let = test (mock.remove (mock.set m letA)) letA;
    test_roundtrip_with = test (mock.remove (mock.set m withA)) withA;
    test_roundtrip_assert = test (mock.remove (mock.set m assertA)) assertA;
    test_roundtrip_abs = test (mock.remove (mock.set m absA)) absA;
    test_roundtrip_deep = test (mock.remove (mock.set m deep)) deep;
    test_set_twice_latest_wins = test (get [ (mock.set m2 (mock.set m setA)) ]) [ (toAST m2) ];

}
