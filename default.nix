{ nix-ast }:

let
  inherit (nix-ast.lib) eval match syntax toAST;
  inherit (syntax) mkNamedVar mkStaticKey isStaticKey isLet;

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

  # Value of the first `_meta` binding in a container node (null if none)
  firstMeta =
    node:
    let
      metas = builtins.filter isMetaBinding node.bindings;
    in
    if metas == [] then null else (builtins.head metas).value;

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
      # Extract _meta nodes from all ASTs (null if absent)
      metas = map (ast:
        let ctx = findTopContainerCtx ast; in
        if ctx == null then null else firstMeta ctx.node
      ) asts;

      # Filter out non-null nodes for batch eval
      nonNullASTs = builtins.filter (m: m != null) metas;
      evaluated = if nonNullASTs == [] then [] else eval pkgs nonNullASTs;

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
    zipMetas metas evaluated;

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
