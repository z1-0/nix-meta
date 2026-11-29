{ nix-ast }:

let
  inherit (nix-ast.lib) eval match syntax toAST;
  inherit (syntax) isLet isStaticKey mkLet mkNamedVar mkSelect mkSet mkStaticKey mkWith;

  KEY = "_meta";

  isMetaBinding =
    binding:
    match binding {
      NamedVar = { attrPath, ... }:
        attrPath != []
        && (let
          h = builtins.head attrPath;
        in
        isStaticKey h && h.contents == KEY);
      _ = _: false;
    };

  # Expression that evaluates the first `_meta` of `ast` in its surrounding
  # lexical scope. Returns null when there is no `_meta`. Lambda layers are
  # dropped: parameters have no value until the module is called.
  metaExpr =
    ast:
    let
      descend = wrap: body:
        let expr = metaExpr body; in
        if expr == null then null else wrap expr;
    in
    match ast {
      # Select from the set itself: `rec` bindings stay in scope, other
      # attributes stay unevaluated.
      Set = { recursive, bindings, ... }:
        let metas = builtins.filter isMetaBinding bindings; in
        if metas == [] then null
        else mkSelect null (mkSet recursive bindings) (builtins.head metas).attrPath;

      # A Let holding `_meta` is the container: evaluate that binding with the
      # let's own (recursive) bindings in scope.
      Let = { bindings, body, ... }:
        if builtins.any isMetaBinding bindings then
          mkLet bindings (builtins.head (builtins.filter isMetaBinding bindings)).value
        else descend (x: mkLet bindings x) body;

      With = { namespace, body, ... }: descend (x: mkWith namespace x) body;
      # `assert` binds no names, and re-wrapping it would force its condition,
      # which may reference a dropped lambda param, so only the body is walked.
      Assert = { body, ... }: descend (x: x) body;
      Abs = { body, ... }: descend (x: x) body;

      _ = _: null;
    };

  # Replace existing `_meta` bindings, or append a new one
  setMeta =
    metaAST: node:
    let
      bindings = map (b: if isMetaBinding b then b // { value = metaAST; } else b) node.bindings;
    in
    node // {
      bindings =
        if builtins.any isMetaBinding bindings then bindings
        else bindings ++ [ (mkNamedVar [ (mkStaticKey KEY) ] metaAST) ];
    };

  # Peels wrapper layers (let/with/assert/abs) down to the metadata container.
  # Returns { node, restructure }, where restructure re-wraps the result.
  findTopContainerCtx =
    ast:
    let
      identity = { node = ast; restructure = x: x; };

      # Peel one layer: look through the body, then re-wrap in `ast`
      processWrapper = body:
        let res = findTopContainerCtx body; in
        if res == null then null
        else { node = res.node; restructure = x: ast // { body = res.restructure x; }; };
    in
    match ast {
      Set = _: identity;

      # A Let is a container only when it already holds `_meta`;
      # otherwise peel down, falling back to the Let itself
      Let = { body, ... }:
        if builtins.any isMetaBinding ast.bindings then identity
        else let res = processWrapper body; in if res == null then identity else res;

      With = { body, ... }: processWrapper body;
      Assert = { body, ... }: processWrapper body;
      Abs = { body, ... }: processWrapper body;

      _ = _: null;
    };

  # Apply f to the top-level metadata container and rebuild the wrappers
  withContainer = ast: f:
    let ctx = findTopContainerCtx ast; in
    if ctx == null then ast else ctx.restructure (f ctx.node);
in

nix-ast.lib // {
  /**
    Extract the first `_meta` from each AST and evaluate it.

    Results keep input order. Returns null for ASTs without `_meta`.

    # Type
    get :: pkgs -> [AST] -> [a | null]
  */
  get =
    pkgs: asts:
    let
      # One scope-preserving expression per input AST (null when it has no `_meta`)
      exprs = map metaExpr asts;

      # Batch-evaluate only the non-null expressions
      nonNullExprs = builtins.filter (m: m != null) exprs;
      evaluated = if nonNullExprs == [] then [] else eval pkgs nonNullExprs;

      # Rebuild input order, putting results back into non-null slots
      zipMetas = ms: evs:
        if ms == [] then [] else
        let
          m = builtins.head ms;
          tailMs = builtins.tail ms;
        in
        if m == null then
          [ null ] ++ zipMetas tailMs evs
        else
          [ (builtins.head evs) ] ++ zipMetas tailMs (builtins.tail evs);
    in
    zipMetas exprs evaluated;

  /**
    Update every `_meta` binding in the AST.

    When there is none, add `_meta` to the first binding container.

    # Type
    set :: a -> AST -> AST
  */
  set = meta: ast: withContainer ast (node: setMeta (toAST meta) node);

  /**
    Remove every `_meta` binding from the AST.

    # Type
    remove :: AST -> AST
  */
  remove =
    ast:
    withContainer ast (node:
      let newBindings = builtins.filter (b: !isMetaBinding b) node.bindings; in
      # A Let without bindings is invalid Nix; return its body instead
      if isLet node && newBindings == [] then node.body
      else node // { bindings = newBindings; }
    );
}
