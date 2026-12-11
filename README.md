# nix-meta

**Metadata for Nix: embed, query, and strip it on any expression.**

`nix-meta` embeds metadata as an attribute set under a `_meta` marker in a Nix expression and traverses the expression to find, update, or remove it.

Anything can live in \_meta: description, license, maintainers, platforms, changelog, whatever a package and its consumers need to know. The type and shape are up to you.

Built on [nix-ast](https://github.com/z1-0/nix-ast).

## Usage

**Flake input:**

```nix
{
  inputs.nix-meta.url = "github:z1-0/nix-meta";

  outputs = { nix-meta, ... }: {
    lib = nix-meta.lib;
  };
}
```

## API

The examples below use `meta` for `nix-meta.lib`.

### Where `_meta` lives

Only nodes with bindings can carry `_meta`: attribute sets and `let` expressions. `nix-meta` peels off wrapper expressions (`with`, `assert`, lambdas) until it finds a container:

| Expression                       | Metadata container                                                 |
| -------------------------------- | ------------------------------------------------------------------ |
| `{ a = 1; }`                     | the set itself                                                     |
| `let x = 1; in { a = 1; }`       | the inner set                                                      |
| `let _meta = ...; in { a = 1; }` | the `let` itself                                                   |
| `let x = 1; in 42`               | the `let` itself (fallback)                                        |
| `with p; { a = 1; }`             | the inner set                                                      |
| `with p; 42`                     | none: `get` returns `null`, `set`/`remove` leave the AST untouched |
| `x: 42`                          | none                                                               |

A `let` is a fallback container because an unused binding is harmless. `with p; 42` has nowhere to attach a binding without changing its meaning.

### get

```
get :: pkgs -> [AST] -> [a | null]
```

For each AST, find and evaluate every `_meta` binding. Multiple bindings combine
into one set, so `_meta.enable = false;` and `_meta = { enable = false; };` mean
the same thing.

The value is evaluated in the lexical scope around it, so it can reference `let`, `with`, and `assert` bindings. Lambda parameters are the exception: a module behind `{ ... }:` has no argument values, so `_meta` cannot depend on them.

`get` returns one element per input AST, in the same order: `null` where an AST has no `_meta`.

```nix
meta.lib.get pkgs [ ast1 ast2 ]
# -> [ metadata-or-null, metadata-or-null ]
```

### set

```
set :: a -> AST -> AST
```

Attach metadata to an AST. If the AST already has `_meta`, `set` replaces it,
including keys added by dotted bindings.

`set` returns the AST with the metadata embedded.

```nix
meta.lib.set { version = "1.0"; author = "me"; } ast
# -> ast with metadata attached
```

### remove

```
remove :: AST -> AST
```

Remove every `_meta` binding from an AST.

If a `let` expression loses its last binding this way, `remove` drops the `let` and returns its body (an empty `let ... in` is not valid Nix).

```nix
meta.lib.remove ast
# -> ast with every _meta binding removed
```

### Re-exports

`nix-meta` re-exports the full [`nix-ast`](https://github.com/z1-0/nix-ast) API. See [its documentation](https://github.com/z1-0/nix-ast#api).

## Example

**Inspect metadata across multiple files:**

```nix
let
  inherit (nix-meta) parse get;
  # pkgs is any nixpkgs package set (parse/eval use IFD)
  pkgs = nixpkgs.legacyPackages.${builtins.currentSystem};

  asts = parse pkgs [
    ./maintainers/alice.nix   # { _meta = { email = "alice@email.com"; }; outputs = { ... }; }
    ./maintainers/bob.nix     # { outputs = { ... }; }
    ./maintainers/charlie.nix # { _meta = { email = "charlie@email.com"; }; outputs = { ... }; }
  ];

  metas = get pkgs asts; # [ { email = "alice@example.com"; } null { email = "charlie@example.com"; } ]
in
```
