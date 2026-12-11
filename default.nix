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

  # --- bindings -------------------------------------------------------------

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

  # Replace every `_meta' binding with one carrying `meta', at the position of
  # the first. `set' and `get' both need this: it is how a set of merged
  # definitions becomes a single binding again.
  foldMetaBindings =
    meta: bindings:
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
            out = acc.out ++ [ (mkNamedVar [ (mkStaticKey KEY) ] meta) ];
          }
      ) { seen = false; out = [ ]; } bindings;
    in
    walked.out;

  # --- key text -------------------------------------------------------------

  # Text of one part of a string node. `onAntiquoted' decides what an
  # interpolation yields: null means "not a literal".
  partText =
    onAntiquoted: p:
    match p {
      Plain = { contents, ... }:
        if builtins.isString contents then contents else stringText contents;
      EscapedNewline = _: "";
      Antiquoted = { contents, ... }: onAntiquoted contents;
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
    let texts = map (partText (_: null)) parts; in
    if builtins.any (t: t == null) texts then null else builtins.concatStringsSep "" texts;

  # The literal string a key names, or null when it only exists at run time.
  # `_meta."a"', `_meta.${"a"}' and `_meta.a' all yield "a".
  literalKey =
    key:
    if key.tag == "StaticKey" then
      key.contents
    else
      partText (c: if c.tag == "Str" then stringText c.contents else null) key.contents;

  # One segment of a key path: the string it names and whether it was written as
  # a dynamic key. Nix rejects two definitions that share a dynamic segment.
  toSegment = key: {
    name = literalKey key;
    dynamic = literalKey key == null;
  };

  staticSegment = name: { inherit name; dynamic = false; };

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

  # Merge two sets the way Nix merges duplicate definitions: keys defined on both
  # sides merge recursively. The result is `rec' only when the first definition
  # was, because that is the scope its bindings were written in.
  mergeSets =
    left: right:
    builtins.foldl' (
      acc: b:
      if b.tag == "NamedVar" && builtins.all (k: k.tag == "StaticKey") b.attrPath then
        insert (map (k: staticSegment k.contents) b.attrPath) b.value acc
      else
        acc // { bindings = acc.bindings ++ [ b ]; }
    ) left right.bindings;

  # Duplicate definitions merge when both values are sets, and are an error
  # otherwise, exactly as Nix treats them.
  mergeLeaf =
    path: left: right:
    if left.tag == "Set" && right.tag == "Set" then
      mergeSets left right
    else
      throw ''
        nix-meta: `${showPath path}' is defined more than once and the values are not both attribute sets.
        Nix rejects the same definition, so fix the file rather than relying on one value winning.
      '';

  # Place one binding into the set being built. `segments' are the resolved key
  # segments, `acc' the set built so far.
  insert =
    segments: value: acc:
    let
      bindings = if acc == null then [ ] else acc.bindings;
      recursive = if acc == null then false else acc.recursive;
      k = (builtins.head segments).name;
      rest = builtins.tail segments;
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
          b // { value = mergeLeaf (map (s: s.name) segments) b.value value; }
        # A scalar cannot grow a nested key. Nix rejects that definition, and
        # silently replacing the scalar would drop data and turn `enable = false'
        # into a truthy set, which is the failure this whole change is about.
        else if b.value.tag != "Set" then
          throw ''
            nix-meta: `${showPath (map (s: s.name) segments)}' is added under a value that is not an attribute set.
            Nix rejects the same definition, so fix the file rather than relying on the scalar being replaced.
          ''
        else
          b
          // {
            value = insert rest value b.value;
          };
      has = builtins.any sameKey bindings;
    in
    if has then
      mkSet recursive (map mergeInto bindings)
    else if rest == [ ] then
      mkSet recursive (bindings ++ [ (mkNamedVar [ (mkStaticKey k) ] value) ])
    else
      mkSet recursive (bindings ++ [ (mkNamedVar [ (mkStaticKey k) ] (insert rest value null)) ]);

  # Nix rejects a repeated dynamic key: `_meta.${k}.y' and `_meta.${k}.z' is an
  # error, while `_meta.${k}' next to `_meta.${j}' is fine. Comparing every pair
  # by the key it resolves to follows that, and covers a dynamic key colliding
  # with a static one in either order.
  #
  # The reported path is the whole prefix up to and including the segment written
  # as a dynamic key on both sides, so a nested collision names where it happens
  # (`_meta.a.s') rather than the first segment.
  checkDynamic =
    paths:
    let
      n = builtins.length paths;
      idx = builtins.genList (i: i) n;
      pairs = builtins.concatMap (i: map (j: { inherit i j; }) (builtins.filter (j: j > i) idx)) idx;

      collision =
        p:
        let
          go =
            prefix: as: bs:
            if as == [ ] || bs == [ ] then
              null
            else if (builtins.head as).name != (builtins.head bs).name then
              null
            else
              let here = prefix ++ [ (builtins.head as).name ]; in
              if (builtins.head as).dynamic || (builtins.head bs).dynamic then
                here
              else
                go here (builtins.tail as) (builtins.tail bs);
        in
        go [ ] (builtins.elemAt paths p.i) (builtins.elemAt paths p.j);

      # First collision in pair order, so the message is stable.
      firstHit = builtins.foldl' (acc: p: if acc != null then acc else collision p) null pairs;
    in
    if firstHit == null then
      null
    else
      throw ''
        nix-meta: `${showPath firstHit}' is written as a dynamic key more than once under `_meta'.
        Nix rejects a repeated dynamic key, so fix the file rather than relying on one value winning.
      '';

  # --- assembling -----------------------------------------------------------

  # The `_meta' value a container describes. `paths' are the resolved key
  # segments per binding, `items' the flattened bindings; a path of `[ ]' is a
  # plain `_meta = value;'.
  #
  # Definitions merge in source order. The merged set is `rec' only when the
  # first definition was, because that is the scope its bindings were written
  # in: `{ _meta = rec { a = 1; }; _meta = { b = a; }; }' resolves `a', while
  # the same two lines swapped do not. Nix behaves the same way.
  buildMeta =
    paths: items:
    let
      triples = builtins.genList (
        i:
        let item = builtins.elemAt items i; in
        { segments = builtins.elemAt paths i; inherit (item) path value; }
      ) (builtins.length items);

      firstRecursive =
        if triples == [ ] then
          false
        else
          let first = builtins.head triples; in
          first.path == [ ] && first.value.tag == "Set" && first.value.recursive;

      emptySet = mkSet firstRecursive [ ];

      step =
        acc: p:
        if p.path == [ ] then
          if p.value.tag == "Set" then
            mergeSets (if acc == null then emptySet else acc) p.value
          else if acc != null || builtins.length triples > 1 then
            throw ''
              nix-meta: `_meta' is set to a value that is not an attribute set, and other definitions add to it.
              Nix rejects the same definition, so fix the file.
            ''
          else
            p.value
        else
          insert p.segments p.value (if acc == null then emptySet else acc);

      built = builtins.foldl' step null triples;
    in
    # `seq' forces the duplicate check even when `built' is lazy.
    builtins.seq (checkDynamic paths) (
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

      container =
        recursive: bindings:
        let
          items = flatten bindings;
          keysOf = mkList (map (item: mkList (map keyExpr item.path)) items);
        in
        {
          keys = if recursive then scoped bindings keysOf else keysOf;
          inherit items;
          build = merged: mkSelect null (mkSet recursive (foldMetaBindings merged bindings)) [ (mkStaticKey KEY) ];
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
          (container true bindings)
          // { build = merged: mkLet (foldMetaBindings merged bindings) (mkSym KEY); }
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

  # Peels wrapper layers (let/with/assert/abs) down to the metadata container.
  # Returns null when the AST has nowhere to put a binding.
  findTopContainerCtx =
    ctxAst:
    let
      identity = { node = ctxAst; restructure = x: x; };

      processWrapper =
        body:
        let res = findTopContainerCtx body; in
        if res == null then null
        else { node = res.node; restructure = x: ctxAst // { body = res.restructure x; }; };
    in
    match ctxAst {
      Set = _: identity;
      Let = { body, ... }:
        if builtins.any isMetaBinding ctxAst.bindings then
          identity
        else
          let res = processWrapper body; in if res == null then identity else res;
      With = { body, ... }: processWrapper body;
      Assert = { body, ... }: processWrapper body;
      Abs = { body, ... }: processWrapper body;
      _ = _: null;
    };

  # Apply `f' to the metadata container of `ast', rebuilding the wrapper layers.
  withContainer = f: ast:
    let ctx = findTopContainerCtx ast; in
    if ctx == null then ast else ctx.restructure (f ctx.node);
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

      # Attach the resolved key segments to each context, in order. A key that
      # needed evaluation keeps its resolved name but stays marked dynamic, so
      # the duplicate check sees it the way Nix does.
      withPaths = builtins.foldl' (
        acc: c:
        if c == null then
          acc // { out = acc.out ++ [ null ]; }
        else if needsEval c then
          let resolved = builtins.elemAt evaluated acc.live; in
          acc
          // {
            live = acc.live + 1;
            out =
              acc.out
              ++ [
                (c
                  // {
                    paths = builtins.genList (
                      i:
                      let
                        keys = (builtins.elemAt c.items i).path;
                        names = builtins.elemAt resolved i;
                      in
                      builtins.genList (
                        j: {
                          name = builtins.elemAt names j;
                          dynamic = literalKey (builtins.elemAt keys j) == null;
                        }
                      ) (builtins.length keys)
                    ) (builtins.length c.items);
                  })
              ];
          }
        else
          acc
          // {
            out = acc.out ++ [ (c // { paths = map (item: map toSegment item.path) c.items; }) ];
          }
      ) { live = 0; out = [ ]; } ctxs;

      built = map (
        c: if c == null then null else c.build (buildMeta c.paths c.items)
      ) withPaths.out;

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
        node
        // {
          bindings =
            if builtins.any isMetaBinding node.bindings then
              foldMetaBindings metaAST node.bindings
            else
              node.bindings ++ [ (mkNamedVar [ (mkStaticKey KEY) ] metaAST) ];
        };
    in
    withContainer (node: setMeta (toAST meta) node) ast;

  /**
    Remove every `_meta` binding from the AST.

    # Type
    remove :: AST -> AST
  */
  remove =
    ast:
    withContainer (
      node:
      let newBindings = scopeBindings node.bindings; in
      # A Let without bindings is invalid Nix; return its body instead
      if isLet node && newBindings == [ ] then node.body else node // { bindings = newBindings; }
    ) ast;
}
