# Integration tests through the real nix-ast pipeline (parse/eval/render).
#
# These use IFD and build the nix-ast CLI, so they are slower than unit.nix.
# Returns the failures (runTests) for the test flake to report.
{ lib, pkgs }:

let
  inherit (lib) parse render get set remove;
  inherit (pkgs.lib.debug) runTests;
  test = expr: expected: { inherit expr expected; };
  assertThrows = expr: test (!(builtins.tryEval (builtins.deepSeq expr true)).success) true;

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

  # The dotted form is `_meta` with one key, not a plain value. Reading only the
  # first binding's `attrPath` turned `_meta.enable = false;` into `false`, and
  # consumers that expect a set then applied the module anyway.
  dottedOff = pkgs.writeText "dotted-off.nix" "{ _meta.enable = false; a = 1; }";
  dottedDeep = pkgs.writeText "dotted-deep.nix" "{ _meta.scope.owner = \"alice\"; a = 1; }";
  # Several bindings merge the way Nix merges them.
  setThenDotted = pkgs.writeText "set-then-dotted.nix" "{ _meta = { hosts = [ \"laptop\" ]; }; _meta.enable = false; a = 1; }";
  dottedThenSet = pkgs.writeText "dotted-then-set.nix" "{ _meta.enable = false; _meta = { hosts = [ \"laptop\" ]; }; a = 1; }";
  twoDotted = pkgs.writeText "two-dotted.nix" "{ _meta.a = 1; _meta.b = 2; a = 1; }";
  dottedInLet = pkgs.writeText "dotted-in-let.nix" "let _meta.enable = false; in { a = 1; }";
  # `_meta' can reference its own keys inside `rec' and `let'; folding the
  # bindings must not move them out of that scope.
  selfInRec = pkgs.writeText "self-in-rec.nix" "rec { _meta = { a = 1; b = _meta.a; }; }";
  selfDottedInRec = pkgs.writeText "self-dotted-in-rec.nix" "rec { _meta.a = 1; _meta.b = _meta.a; }";
  selfInLet = pkgs.writeText "self-in-let.nix" "let _meta = { a = 1; b = _meta.a; }; in { a = 1; }";
  # Duplicate keys merge recursively, and only sets may merge.
  deepMerge = pkgs.writeText "deep-merge.nix" "{ _meta = { a = { x = 1; }; }; _meta.a.y = 2; }";
  mergeThree = pkgs.writeText "merge-three.nix" "{ _meta.a = 1; _meta = { b = 2; }; _meta.c = 3; }";
  scalarConflict = pkgs.writeText "scalar-conflict.nix" "{ _meta.enable = true; _meta.enable = false; }";
  # Dynamic keys resolve to the string Nix would use.
  dynKey = pkgs.writeText "dyn-key.nix" ''
    let k = "enable"; in { _meta.''${k} = false; a = 1; }
  '';
  dynKeyDeep = pkgs.writeText "dyn-key-deep.nix" ''
    let k = "owner"; in { _meta.scope.''${k} = "alice"; a = 1; }
  '';
  dynKeyLiteral = pkgs.writeText "dyn-key-literal.nix" ''
    { _meta.''${"owner"} = "alice"; a = 1; }
  '';
  dynKeyTwo = pkgs.writeText "dyn-key-two.nix" ''
    let a = "p"; b = "q"; in { _meta.''${a} = 1; _meta.''${b} = 2; }
  '';
  # Repeating one dynamic key is an error in Nix, even with different suffixes.
  dynKeyRepeat = pkgs.writeText "dyn-key-repeat.nix" ''
    let k = "s"; in { _meta.''${k}.y = 1; _meta.''${k}.z = 2; }
  '';
  # Two variables holding the same string still collide, because Nix compares
  # the value the key evaluates to.
  dynKeySameValue = pkgs.writeText "dyn-key-same-value.nix" ''
    let a = "s"; b = "s"; in { _meta.''${a} = 1; _meta.''${b} = 2; }
  '';
  dynKeyCollideStatic = pkgs.writeText "dyn-key-collide-static.nix" ''
    let k = "owner"; in { _meta.''${k} = "a"; _meta.owner = "b"; }
  '';
  # A quoted key is a plain static key, and a slash or dot in it is ordinary text.
  quotedKey = pkgs.writeText "quoted-key.nix" ''
    { _meta."enable" = false; a = 1; }
  '';
  quotedKeySet = pkgs.writeText "quoted-key-set.nix" ''
    { _meta = { "a" = 1; }; a = 1; }
  '';
  quotedKeyNested = pkgs.writeText "quoted-key-nested.nix" ''
    { _meta = { labels."app.kubernetes.io/name" = "x"; }; a = 1; }
  '';
  quotedKeyLiteralDyn = pkgs.writeText "quoted-key-literal-dyn.nix" ''
    { _meta.''${"owner"} = "alice"; a = 1; }
  '';
  # A `rec' set keeps its own scope, so its bindings still see each other.
  recValue = pkgs.writeText "rec-value.nix" ''
    { _meta = rec { a = 1; b = a; }; a = 1; }
  '';
  recValueShadow = pkgs.writeText "rec-value-shadow.nix" ''
    let a = "outer"; in { _meta = rec { a = 1; b = a; }; a = 1; }
  '';
  recValueNested = pkgs.writeText "rec-value-nested.nix" ''
    { _meta = { outer = rec { a = 1; b = a; }; }; a = 1; }
  '';
  recValueThenDotted = pkgs.writeText "rec-value-then-dotted.nix" ''
    { _meta = rec { a = 1; b = a; }; _meta.c = 2; a = 1; }
  '';
  # A scalar cannot grow a nested key; Nix rejects it.
  scalarThenDeep = pkgs.writeText "scalar-then-deep.nix" ''
    { _meta.enable = false; _meta.enable.x = 1; }
  '';
  # An empty set merges with the dotted keys that follow.
  emptyThenDotted = pkgs.writeText "empty-then-dotted.nix" ''
    { _meta = { }; _meta.a = 1; }
  '';
  # A dynamic key colliding with a static one is an error in either order.
  dynThenStatic = pkgs.writeText "dyn-then-static.nix" ''
    let k = "x"; in { _meta.''${k} = { a = 1; }; _meta.x = { b = 2; }; }
  '';
  staticThenDyn = pkgs.writeText "static-then-dyn.nix" ''
    let k = "x"; in { _meta.x = { a = 1; }; _meta.''${k} = { b = 2; }; }
  '';
  # A `with` around a scalar has nowhere to attach a binding: `get` returns null
  # and `set`/`remove` leave the AST untouched.
  withScalar = pkgs.writeText "with-scalar.nix" "with { a = 1; }; 42";
  # A plain set does not bind its own attributes, so a sibling key is undefined.
  nonRecSiblingKey = pkgs.writeText "non-rec-sibling-key.nix" ''
    { a = "enable"; _meta.''${a} = false; }
  '';

  # Two plain `_meta` sets merge key by key, the same as the dotted form.
  twoPlain = pkgs.writeText "two-plain.nix" ''
    { _meta = { a = 1; }; _meta = { b = 2; }; }
  '';

  # Repeated plain `_meta' definitions merge. Which one is `rec' decides the
  # scope of the merged bindings, so the order matters, exactly as in Nix:
  # `_meta = rec { a = 1; }; _meta = { b = a; };' resolves `a', the reverse
  # leaves `a' undefined.
  twoRec = pkgs.writeText "two-rec.nix" ''
    { _meta = rec { a = 1; }; _meta = rec { b = 2; }; }
  '';
  recThenPlainUsesScope = pkgs.writeText "rec-then-plain-uses-scope.nix" ''
    { _meta = rec { a = 1; }; _meta = { b = a; }; }
  '';
  recThenPlainSiblingResolves = pkgs.writeText "rec-then-plain-sibling-resolves.nix" ''
    { _meta = rec { b = a; }; _meta = { a = 1; }; }
  '';
  # Two sets with `inherit' merge key by key; `inherit' has no key to flatten.
  twoInherit = pkgs.writeText "two-inherit.nix" ''
    let x = 1; y = 2; in { _meta = { inherit x; }; _meta = { inherit y; }; }
  '';
  # Duplicate keys across two plain sets merge recursively, and only sets merge.
  twoPlainDeepMerge = pkgs.writeText "two-plain-deep-merge.nix" ''
    { _meta = { a = { x = 1; }; }; _meta = { a = { y = 2; }; }; }
  '';
  twoPlainScalarConflict = pkgs.writeText "two-plain-scalar-conflict.nix" ''
    { _meta = { a = 1; }; _meta = { a = 2; }; }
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
    # `with p; 42` has no container: `get` is null and the AST is left alone.
    test_integration_with_scalar_get_null = test (get1 (parse1 withScalar)) null;
    test_integration_with_scalar_set_noop = test (render1 (set { w = 2; } (parse1 withScalar))) (render1 (parse1 withScalar));
    test_integration_with_scalar_remove_noop = test (render1 (remove (parse1 withScalar))) (render1 (parse1 withScalar));

    # Dotted and repeated `_meta` bindings.
    test_integration_dotted_is_a_set = test (get1 (parse1 dottedOff)) { enable = false; };
    test_integration_dotted_nests = test (get1 (parse1 dottedDeep)) { scope.owner = "alice"; };
    test_integration_dotted_in_let = test (get1 (parse1 dottedInLet)) { enable = false; };
    test_integration_set_then_dotted_merges = test (get1 (parse1 setThenDotted)) { hosts = [ "laptop" ]; enable = false; };
    test_integration_dotted_then_set_merges = test (get1 (parse1 dottedThenSet)) { hosts = [ "laptop" ]; enable = false; };
    test_integration_two_dotted_merge = test (get1 (parse1 twoDotted)) { a = 1; b = 2; };
    # `_meta' sees its own keys in `rec' and `let', which folding must preserve.
    test_integration_self_ref_in_rec = test (get1 (parse1 selfInRec)) { a = 1; b = 1; };
    test_integration_self_ref_dotted_in_rec = test (get1 (parse1 selfDottedInRec)) { a = 1; b = 1; };
    test_integration_self_ref_in_let = test (get1 (parse1 selfInLet)) { a = 1; b = 1; };
    # Duplicate keys merge recursively; only sets merge.
    test_integration_deep_merge = test (get1 (parse1 deepMerge)) { a.x = 1; a.y = 2; };
    test_integration_merge_three = test (get1 (parse1 mergeThree)) { a = 1; b = 2; c = 3; };
    test_integration_scalar_conflict_throws = assertThrows (get1 (parse1 scalarConflict));

    # Dynamic keys.
    test_integration_dyn_key = test (get1 (parse1 dynKey)) { enable = false; };
    test_integration_dyn_key_deep = test (get1 (parse1 dynKeyDeep)) { scope.owner = "alice"; };
    test_integration_dyn_key_literal = test (get1 (parse1 dynKeyLiteral)) { owner = "alice"; };
    test_integration_dyn_key_two = test (get1 (parse1 dynKeyTwo)) { p = 1; q = 2; };
    test_integration_dyn_key_repeat_throws = assertThrows (get1 (parse1 dynKeyRepeat));
    test_integration_dyn_key_same_value_throws = assertThrows (get1 (parse1 dynKeySameValue));
    test_integration_dyn_key_collide_static_throws = assertThrows (get1 (parse1 dynKeyCollideStatic));

    # Quoted keys.
    test_integration_quoted_key = test (get1 (parse1 quotedKey)) { enable = false; };
    test_integration_quoted_key_set = test (get1 (parse1 quotedKeySet)) { a = 1; };
    test_integration_quoted_key_nested = test (get1 (parse1 quotedKeyNested)) { labels."app.kubernetes.io/name" = "x"; };
    test_integration_quoted_key_literal_dyn = test (get1 (parse1 quotedKeyLiteralDyn)) { owner = "alice"; };

    # A `rec' value keeps its scope.
    test_integration_rec_value = test (get1 (parse1 recValue)) { a = 1; b = 1; };
    test_integration_rec_value_shadow = test (get1 (parse1 recValueShadow)) { a = 1; b = 1; };
    test_integration_rec_value_nested = test (get1 (parse1 recValueNested)) { outer = { a = 1; b = 1; }; };
    test_integration_rec_value_then_dotted = test (get1 (parse1 recValueThenDotted)) { a = 1; b = 1; c = 2; };

    # A scalar cannot grow a nested key.
    test_integration_scalar_then_deep_throws = assertThrows (get1 (parse1 scalarThenDeep));
    test_integration_empty_then_dotted = test (get1 (parse1 emptyThenDotted)) { a = 1; };

    # Dynamic and static keys collide in either order.
    test_integration_dyn_then_static_throws = assertThrows (get1 (parse1 dynThenStatic));
    test_integration_static_then_dyn_throws = assertThrows (get1 (parse1 staticThenDyn));

    # A plain set does not bind its own attributes, so this is an undefined
    # variable. It cannot be asserted here: the failure comes from the IFD build
    # and `tryEval` cannot catch that. Covered by the note in README.

    # Repeated plain `_meta` definitions merge. The first one decides `rec`, so
    # only these orders resolve; the reverse orders leave the binding undefined
    # and fail in the IFD build, which `tryEval` cannot catch. Those live in the
    # external differential script.
    test_integration_two_rec_merge = test (get1 (parse1 twoRec)) { a = 1; b = 2; };
    test_integration_rec_then_plain_uses_scope = test (get1 (parse1 recThenPlainUsesScope)) { a = 1; b = 1; };
    test_integration_rec_then_plain_sibling_resolves = test (get1 (parse1 recThenPlainSiblingResolves)) { a = 1; b = 1; };
    test_integration_two_inherit_merge = test (get1 (parse1 twoInherit)) { x = 1; y = 2; };
    test_integration_two_plain_deep_merge = test (get1 (parse1 twoPlainDeepMerge)) { a = { x = 1; y = 2; }; };
    test_integration_two_plain_scalar_conflict_throws = assertThrows (get1 (parse1 twoPlainScalarConflict));
    test_integration_two_plain_merge = test (get1 (parse1 twoPlain)) { a = 1; b = 2; };

    # Order and null handling across a batch.
    test_integration_get_order = test (get pkgs (parse pkgs [ sample plain sample ])) [ { v = 1; } null { v = 1; } ];
    test_integration_get_all_null = test (get pkgs (parse pkgs [ plain plain ])) [ null null ];
    test_integration_get_empty = test (get pkgs [ ]) [ ];
    test_integration_get_let_container = test (get1 (parse1 letMeta)) { region = "prod"; };
    # `set` collapses every `_meta` binding into one, so nothing re-adds a key.
    test_integration_set_clears_dotted = test (get1 (parse1 (render1 (set { only = 1; } (parse1 twoDotted))))) { only = 1; };
    test_integration_remove_drops_dotted = test (get1 (parse1 (render1 (remove (parse1 twoDotted))))) null;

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
