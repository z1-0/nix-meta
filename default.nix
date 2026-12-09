{ nix-ast }:

let
  inherit (nix-ast.lib) eval match syntax toAST;
  inherit (syntax)
    isLet
    isStaticKey
    mkDoubleQuoted
    mkLet
    mkList
    mkNamedVar
    mkPlain
    mkSelect
    mkSet
    mkStaticKey
    mkStr
    mkSym
    mkWith
    ;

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

  metaBindings = bindings: builtins.filter isMetaBinding bindings;

  scopeBindings = bindings: builtins.filter (b: !isMetaBinding b) bindings;

  # --- key text -------------------------------------------------------------

  # Text of one part of a string node; null when it interpolates.
  partText =
    p:
    match p {
      Plain = { contents, ... }:
        if builtins.isString contents then contents else stringText contents;
      EscapedNewline = _: "";
      Antiquoted = _: null;
    };

  stringText =
    s:
    match s {
      DoubleQuoted = { contents, ... }: concatText contents;
      Indented = { parts, ... }: concatText parts;
      _ = _: null;
    };

  concatText =
    parts:
    let texts = map partText parts; in
    if builtins.any (t: t == null) texts then null else builtins.concatStringsSep "" texts;

  # The literal string a key names, or null when it only exists at run time.
  # `_meta."a"', `_meta.${"a"}' and `_meta.a' all yield "a".
  literalKey =
    key:
    if key.tag == "StaticKey" then
      key.contents
    else
      match key.contents {
        Plain = { contents, ... }: if builtins.isString contents then contents else stringText contents;
        EscapedNewline = _: "";
        Antiquoted = { contents, ... }:
          if contents.tag == "Str" then stringText contents.contents else null;
      };

  # Identity of a key as Nix compares it: a literal is its text, anything else
  # is the written expression.
  keyId =
    key:
    let lit = literalKey key; in
    if lit != null then "s:${lit}" else "d:${builtins.toJSON key}";

  isDynamicId = id: builtins.substring 0 2 id == "d:";

  # Expression evaluating to the string a key names.
  keyExpr =
    key:
    let lit = literalKey key; in
    if lit != null then
      mkStr (mkDoubleQuoted [ (mkPlain lit) ])
    else
      match key.contents {
        Antiquoted = { contents, ... }: contents;
        _ = _: throw "nix-meta: cannot evaluate the key `${builtins.toJSON key}'.";
      };

  # --- flattening -----------------------------------------------------------

  # One `{ path; value; }' per key path a `_meta' binding defines.
  #
  # A nested set is flattened so `_meta.a.b = 1' and `_meta = { a.b = 1; }' land
  # in the same place. Two sets stay whole: a `rec' set, whose bindings may
  # reference each other, and one holding `inherit', which has no key to place.
  flatten =
    bindings:
    let
      go =
        path: value:
        if
          value.tag == "Set"
          && !value.recursive
          && builtins.all (b: b.tag == "NamedVar") value.bindings
        then
          builtins.concatMap (inner: go (path ++ inner.attrPath) inner.value) value.bindings
        else
          [ { inherit path value; } ];

      step =
        binding:
        match binding {
          NamedVar = { attrPath, value, ... }: go (builtins.tail attrPath) value;
          _ = _: [ ];
        };
    in
    builtins.concatMap step (metaBindings bindings);

  # --- merging --------------------------------------------------------------

  showPath = path: builtins.concatStringsSep "." ([ KEY ] ++ path);

  # Duplicate definitions merge when both values are sets, and are an error
  # otherwise, exactly as Nix treats them.
  mergeLeaf =
    path: left: right:
    if left.tag == "Set" && right.tag == "Set" then
      mkSet (left.recursive || right.recursive) (left.bindings ++ right.bindings)
    else
      throw ''
        nix-meta: `${showPath path}' is defined more than once and the values are not both attribute sets.
        Nix rejects the same definition, so fix the file rather than relying on one value winning.
      '';

  # Place one binding into the set being built. `names' are the resolved key
  # strings, `ids' their identities, `acc' the set built so far.
  insert =
    ids: names: value: acc:
    let
      bindings = if acc == null then [ ] else acc.bindings;
      recursive = if acc == null then false else acc.recursive;
      k = builtins.head names;
      rest = builtins.tail names;
      restIds = builtins.tail ids;
      sameKey =
        b:
        b.tag == "NamedVar"
        && (builtins.head b.attrPath).tag == "StaticKey"
        && (builtins.head b.attrPath).contents == k;
      mergeInto =
        b:
        if !(sameKey b) then
          b
        else if rest == [ ] then
          b // { value = mergeLeaf names b.value value; }
        # A scalar cannot grow a nested key. Nix rejects that definition, and
        # silently replacing the scalar would drop data and turn `enable = false'
        # into a truthy set, which is the failure this whole change is about.
        else if b.value.tag != "Set" then
          throw ''
            nix-meta: `${showPath names}' is added under a value that is not an attribute set.
            Nix rejects the same definition, so fix the file rather than relying on the scalar being replaced.
          ''
        else
          b
          // {
            value = insert restIds rest value b.value
              // { recursive = b.value.recursive; };
          };
      has = builtins.any sameKey bindings;
    in
    if has then
      mkSet recursive (map mergeInto bindings)
    else if rest == [ ] then
      mkSet recursive (bindings ++ [ (mkNamedVar [ (mkStaticKey k) ] value) ])
    else
      mkSet recursive (bindings ++ [ (mkNamedVar [ (mkStaticKey k) ] (insert restIds rest value null)) ]);

  # Nix rejects a repeated dynamic key: `_meta.${k}.y' and `_meta.${k}.z' is an
  # error, while `_meta.${k}' next to `_meta.${j}' is fine. Comparing every pair
  # by the key it resolves to follows that, and covers a dynamic key colliding
  # with a static one in either order.
  checkDynamic =
    names: ids:
    let
      n = builtins.length names;
      idx = builtins.genList (i: i) n;
      pairs = builtins.concatMap (i: map (j: { inherit i j; }) (builtins.filter (j: j > i) idx)) idx;

      collides =
        p:
        let
          go =
            as: bs: xs: ys:
            if as == [ ] || bs == [ ] then
              null
            else if builtins.head as != builtins.head bs then
              null
            else if isDynamicId (builtins.head xs) || isDynamicId (builtins.head ys) then
              builtins.head as
            else
              go (builtins.tail as) (builtins.tail bs) (builtins.tail xs) (builtins.tail ys);
        in
        go
          (builtins.elemAt names p.i)
          (builtins.elemAt names p.j)
          (builtins.elemAt ids p.i)
          (builtins.elemAt ids p.j);

      hits = builtins.filter (p: collides p != null) pairs;
    in
    if hits == [ ] then
      null
    else
      throw ''
        nix-meta: the key `${collides (builtins.head hits)}' is written as a dynamic key more than once under `_meta'.
        Nix rejects a repeated dynamic key, so fix the file rather than relying on one value winning.
      '';

  # --- assembling -----------------------------------------------------------

  zipWith3 =
    f: xs: ys: zs:
    if xs == [ ] then
      [ ]
    else
      [ (f (builtins.head xs) (builtins.head ys) (builtins.head zs)) ]
      ++ zipWith3 f (builtins.tail xs) (builtins.tail ys) (builtins.tail zs);

  # The `_meta' value a container describes. `names' are the resolved key
  # strings per binding, `ids' their identities, `items' the flattened bindings;
  # a path of `[ ]' is a plain `_meta = value;'.
  buildMeta =
    names: ids: items:
    let
      triples = zipWith3 (n: i: item: { keyName = n; keyId = i; inherit (item) path value; }) names ids items;
      plain = builtins.filter (p: p.path == [ ]) triples;
      keyed = builtins.filter (p: p.path != [ ]) triples;

      # A plain value is the starting point, so a `rec' set keeps its scope and
      # its bindings still merge with the dotted keys that follow.
      start =
        if plain == [ ] then
          null
        else if builtins.length plain > 1 then
          throw ''
            nix-meta: `_meta' is defined as a plain value more than once.
            Nix rejects the same definition, so fix the file.
          ''
        else
          (builtins.head plain).value;

      built =
        if start != null && start.tag != "Set" && keyed != [ ] then
          throw ''
            nix-meta: `_meta' is set to a value that is not an attribute set, and keys are added to it.
            Nix rejects the same definition, so fix the file.
          ''
        else
          builtins.foldl' (acc: p: insert p.keyId p.keyName p.value acc) start keyed;
    in
    # `seq' forces the duplicate check even when `built' is lazy.
    builtins.seq (checkDynamic names ids) (
      if built != null then
        built
      else
        mkSet false [ ]
    );

  # --- per-AST context ------------------------------------------------------

  # Context for one AST: how to evaluate its keys, and how to build the `_meta'
  # selection once the merged value is known.
  metaCtx =
    ast:
    let
      descend = wrap: body:
        let ctx = metaCtx body; in
        if ctx == null then
          null
        else
          {
            keys = wrap ctx.keys;
            build = merged: wrap (ctx.build merged);
            inherit (ctx) items;
          };

      # Keys see sibling bindings only where Nix lets them: a `let' is recursive,
      # and so is a `rec' set. A plain set does not bind its own attributes, so
      # `_meta.${a}' next to `a = "enable"' is an undefined variable, as in Nix.
      scoped = bindings: inner:
        let kept = scopeBindings bindings; in
        if kept == [ ] then inner else mkLet kept inner;

      foldMeta =
        bindings: merged:
        let
          walked = builtins.foldl' (
            acc: b:
            if !(isMetaBinding b) then
              acc // { out = acc.out ++ [ b ]; }
            else if acc.seen then
              acc
            else
              acc
              // {
                seen = true;
                out = acc.out ++ [ (mkNamedVar [ (mkStaticKey KEY) ] merged) ];
              }
          ) { seen = false; out = [ ]; } bindings;
        in
        walked.out;

      container =
        recursive: bindings:
        let
          items = flatten bindings;
          keysOf = mkList (map (item: mkList (map keyExpr item.path)) items);
        in
        {
          keys = if recursive then scoped bindings keysOf else keysOf;
          inherit items;
          build = merged: mkSelect null (mkSet recursive (foldMeta bindings merged)) [ (mkStaticKey KEY) ];
        };
    in
    match ast {
      Set = { recursive, bindings, ... }:
        if metaBindings bindings == [ ] then
          null
        else
          container recursive bindings;

      Let = { bindings, body, ... }:
        if metaBindings bindings != [ ] then
          (container true bindings) // { build = merged: mkLet (foldMeta bindings merged) (mkSym KEY); }
        else
          descend (x: mkLet bindings x) body;

      With = { namespace, body, ... }: descend (x: mkWith namespace x) body;
      Assert = { body, ... }: descend (x: x) body;
      Abs = { body, ... }: descend (x: x) body;

      _ = _: null;
    };

  # Whether a container's keys need Nix to evaluate them. A key written as a
  # literal is known here; only a variable key has to be resolved, and that is
  # the case that costs an extra IFD.
  needsEval = ctx: builtins.any (item: builtins.any (k: literalKey k == null) item.path) ctx.items;
in

nix-ast.lib // {
  /**
    Extract `_meta` from each AST and evaluate it.

    Every `_meta` binding counts, and they merge the way duplicate definitions
    do in Nix: `_meta = { a = 1; }; _meta.b = 2;` yields `{ a = 1; b = 2; }`.
    The dotted form alone works too, because `_meta.enable = false;` is `_meta`
    with one key rather than a plain `false`. A duplicate that Nix rejects is
    rejected here too, including one whose key is computed at run time.

    Results keep input order. Returns null for ASTs without `_meta`.

    # Type
    get :: pkgs -> [AST] -> [a | null]
  */
  get =
    pkgs: asts:
    let
      ctxs = map metaCtx asts;
      live = builtins.filter (c: c != null) ctxs;

      # Only a variable key needs evaluation. Everything else is known from the
      # AST, so the common tree costs no extra IFD at all.
      toEval = builtins.filter needsEval live;
      evaluated = if toEval == [ ] then [ ] else eval pkgs (map (c: c.keys) toEval);

      # Attach the resolved key names to each context, in order.
      withNames = builtins.foldl' (
        acc: c:
        if c == null then
          acc // { out = acc.out ++ [ null ]; }
        else if needsEval c then
          acc
          // {
            live = acc.live + 1;
            out = acc.out ++ [ (c // { names = builtins.elemAt evaluated acc.live; }) ];
          }
        else
          acc
          // {
            out =
              acc.out
              ++ [
                (c
                  // {
                    names = map (item: map (k: let l = literalKey k; in if l == null then keyId k else l) item.path) c.items;
                  })
              ];
          }
      ) { live = 0; out = [ ]; } ctxs;

      built = map (
        c: if c == null then null else c.build (buildMeta c.names (map (item: map keyId item.path) c.items) c.items)
      ) withNames.out;

      selections = builtins.filter (x: x != null) built;
      values = if selections == [ ] then [ ] else eval pkgs selections;

      restore =
        xs: vs:
        if xs == [ ] then
          [ ]
        else if builtins.head xs == null then
          [ null ] ++ restore (builtins.tail xs) vs
        else
          [ (builtins.head vs) ] ++ restore (builtins.tail xs) (builtins.tail vs);
    in
    restore built values;

  /**
    Update `_meta` in the AST.

    Every `_meta` binding is replaced by one carrying `meta`, so `set` also
    clears keys a dotted binding added.

    When there is none, add `_meta` to the first binding container.

    # Type
    set :: a -> AST -> AST
  */
  set =
    meta: ast:
    let
      setMeta =
        metaAST: node:
        let
          walked = builtins.foldl' (
            acc: b:
            if !(isMetaBinding b) then
              acc // { out = acc.out ++ [ b ]; }
            else if acc.seen then
              acc
            else
              acc
              // {
                seen = true;
                out = acc.out ++ [ (mkNamedVar [ (mkStaticKey KEY) ] metaAST) ];
              }
          ) { seen = false; out = [ ]; } node.bindings;
        in
        node
        // {
          bindings =
            if builtins.any isMetaBinding node.bindings then
              walked.out
            else
              node.bindings ++ [ (mkNamedVar [ (mkStaticKey KEY) ] metaAST) ];
        };

      # Peels wrapper layers (let/with/assert/abs) down to the metadata container.
      findTopContainerCtx =
        ctxAst:
        let
          identity = { node = ctxAst; restructure = x: x; };

          processWrapper = body:
            let res = findTopContainerCtx body; in
            if res == null then null
            else { node = res.node; restructure = x: ctxAst // { body = res.restructure x; }; };
        in
        match ctxAst {
          Set = _: identity;
          Let = { body, ... }:
            if builtins.any isMetaBinding ctxAst.bindings then identity
            else let res = processWrapper body; in if res == null then identity else res;
          With = { body, ... }: processWrapper body;
          Assert = { body, ... }: processWrapper body;
          Abs = { body, ... }: processWrapper body;
          _ = _: null;
        };

      withContainer = f:
        let ctx = findTopContainerCtx ast; in
        if ctx == null then ast else ctx.restructure (f ctx.node);
    in
    withContainer (node: setMeta (toAST meta) node);

  /**
    Remove every `_meta` binding from the AST.

    # Type
    remove :: AST -> AST
  */
  remove =
    ast:
    let
      findTopContainerCtx =
        ctxAst:
        let
          identity = { node = ctxAst; restructure = x: x; };

          processWrapper = body:
            let res = findTopContainerCtx body; in
            if res == null then null
            else { node = res.node; restructure = x: ctxAst // { body = res.restructure x; }; };
        in
        match ctxAst {
          Set = _: identity;
          Let = { body, ... }:
            if builtins.any isMetaBinding ctxAst.bindings then identity
            else let res = processWrapper body; in if res == null then identity else res;
          With = { body, ... }: processWrapper body;
          Assert = { body, ... }: processWrapper body;
          Abs = { body, ... }: processWrapper body;
          _ = _: null;
        };

      withContainer = f:
        let ctx = findTopContainerCtx ast; in
        if ctx == null then ast else ctx.restructure (f ctx.node);
    in
    withContainer (
      node:
      let newBindings = scopeBindings node.bindings; in
      # A Let without bindings is invalid Nix; return its body instead
      if isLet node && newBindings == [ ] then node.body else node // { bindings = newBindings; }
    );
}
