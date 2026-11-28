{ nix-ast }:

let
  inherit (nix-ast.lib) eval match syntax toAST;
  inherit (syntax) isLet isStaticKey mkAssert mkLet mkNamedVar mkSelect mkSet mkStaticKey mkWith;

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

  # Expression that evaluates the first `_meta` of `ast` in the lexical scope
  # around it, so `_meta` can reference `let`, `with`, and `assert` bindings.
  #
  # Returns null when there is no `_meta`. Lambda layers are dropped: their
  # parameters have no value until the module is called, so `_meta` cannot
  # depend on them.
  metaExpr =
    ast:
    let
      descend = wrap: body:
        let expr = metaExpr body; in
        if expr == null then null else wrap expr;
    in
    match ast {
      # Select from the set itself: `rec` bindings stay in scope, and other
      # attributes are left unevaluated.
      Set = { recursive, bindings, ... }:
        let metas = builtins.filter isMetaBinding bindings; in
        if metas == [] then null
        else mkSelect null (mkSet recursive bindings) (builtins.head metas).attrPath;

      # A Let that holds `_meta` is the container: evaluate the binding's
      # value with the let's own (recursive) bindings in scope.
      Let = { bindings, body, ... }:
        if builtins.any isMetaBinding bindings then
          mkLet bindings (builtins.head (builtins.filter isMetaBinding bindings)).value
        else descend (x: mkLet bindings x) body;

      With = { namespace, body, ... }: descend (x: mkWith namespace x) body;
      Assert = { cond, body, ... }: descend (x: mkAssert cond x) body;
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
  # Returns { node, restructure } where restructure re-wraps the result.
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
      # Expressions that evaluate each `_meta` in its own lexical scope
      exprs = map metaExpr asts;

      # Filter out non-null expressions for batch eval
      nonNullExprs = builtins.filter (m: m != null) exprs;
      evaluated = if nonNullExprs == [] then [] else eval pkgs nonNullExprs;

      # Rebuild original order by slotting eval results into non-null positions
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
    Update the first `_meta` binding in the AST.

    When there is none, add `_meta` to the first binding container.

    # Type
    set :: a -> AST -> AST
  */
  set = meta: ast: withContainer ast (node: setMeta (toAST meta) node);

  /**
    Remove the first `_meta` binding in the AST.

    # Type
    remove :: AST -> AST
  */
  remove =
    ast:
    withContainer ast (node:
      let newBindings = builtins.filter (b: !isMetaBinding b) node.bindings; in
      # Safety: if a Let expression loses all bindings, return its body directly to avoid an empty "let in"
      if isLet node && newBindings == [] then node.body
      else node // { bindings = newBindings; }
    );
}
