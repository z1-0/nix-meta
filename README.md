# nix-meta

**Metadata for Nix: embed, query, and strip it on any expression.**

[![License](https://img.shields.io/badge/license-BSD--3--Clause-blue.svg)](LICENSE)
[![Built on nix-ast](https://img.shields.io/badge/built_on-nix--ast-lightgrey.svg)](https://github.com/z1-0/nix-ast)

[Quickstart](#quickstart) • [Usage](#usage) • [How it works](#how-it-works) • [API](#api) • [Limits](#limits)

`nix-meta` puts metadata in a Nix expression as an attribute set under a `_meta` binding. You can read it back, replace it, or strip it without evaluating the expression. What goes in `_meta` is up to you: a description, maintainers, supported platforms, whatever the consumers of that file need.

## Quickstart

Add it as a flake input:

```nix
{
  inputs.nix-meta.url = "github:z1-0/nix-meta";

  outputs = { nix-meta, ... }: {
    lib = nix-meta.lib;
  };
}
```

> [!NOTE]
> `parse`/`render`/`eval` need a `pkgs` set (they use IFD via the `nix-ast` CLI). Any nixpkgs set works, e.g. `nixpkgs.legacyPackages.${builtins.currentSystem}`. Not using flakes? Import `default.nix` directly: `meta = import ./default.nix { nix-ast = builtins.getFlake "github:z1-0/nix-ast"; };`

## Usage

```nix
let
  inherit (nix-meta.lib) parse render get set remove;
  pkgs = nixpkgs.legacyPackages.${builtins.currentSystem};

  # ./alice.nix   -> { _meta = { email = "alice@email.com"; }; outputs = { ... }; }
  # ./bob.nix     -> { outputs = { ... }; }
  # ./charlie.nix -> { _meta = { email = "charlie@email.com"; }; outputs = { ... }; }
  asts = parse pkgs [
    ./maintainers/alice.nix
    ./maintainers/bob.nix
    ./maintainers/charlie.nix
  ];

  metas = get pkgs asts;
  # [ { email = "alice@example.com"; } null { email = "charlie@example.com"; } ]

  # Attach metadata to an AST, then render it back to a .nix file:
  annotated = set { version = "1.0"; author = "me"; } (builtins.head asts);
  source = render pkgs [ annotated ];

  # Or strip metadata entirely:
  clean = remove (builtins.head asts);
in
metas
```

## How it works

```mermaid
flowchart LR
    A[Expression] --> B["parse via nix-ast"]
    B --> C["find _meta container"]
    C --> D["merge all _meta bindings"]
    D --> E["evaluate in lexical scope"]
    E --> F[value or null]
```

Only nodes with bindings can carry `_meta`: attribute sets and `let` expressions. Wrapper expressions (`with`, `assert`, lambdas) are peeled off until a container is found:

<details>
<summary><b>Where <code>_meta</code> lives, per expression shape</b></summary>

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

</details>

Bindings merge the way Nix merges duplicate definitions:

```nix
{ _meta = { hosts = [ "laptop" ]; }; _meta.enable = false; }
# -> { hosts = [ "laptop" ]; enable = false; }
```

- `_meta.enable = false;` is `_meta` with one key, not the boolean `false`
- Two sets under the same key merge recursively; anything else defined twice is an error, exactly as Nix rejects it. A scalar cannot grow a nested key either
- Dynamic and quoted keys resolve the way Nix resolves them: `_meta.${k}`, `_meta.${"owner"}`, and `_meta."owner"` all name the key they evaluate to. Repeating one dynamic key is an error, even through two different variables holding the same string
- Order matters for `rec`, as in Nix: `{ _meta = rec { a = 1; }; _meta = { b = a; }; }` resolves `b`; the reverse order leaves `a` undefined
- Static keys cost no extra evaluation; only dynamic keys are resolved at evaluation time

> [!TIP]
> If `get` throws one of these errors, the file would not evaluate in Nix either. Fix the definition instead of expecting one value to win.

## API

<details>
<summary><b>Full API — <code>get</code>, <code>set</code>, <code>remove</code>, re-exports</b></summary>

Examples use `meta` for `nix-meta.lib`.

### `get`

```text
get :: pkgs -> [AST] -> [a | null]
```

For each AST, find and evaluate every `_meta` binding and merge them into one value. Returns one element per input AST, in the same order: `null` where an AST has no `_meta`.

```nix
meta.lib.get pkgs [ ast1 ast2 ]
# -> [ metadata-or-null, metadata-or-null ]
```

The value is evaluated in the lexical scope around it, so it can reference surrounding `let`, `with`, and `rec` bindings, and its own keys inside `rec`/`let`:

```nix
let label = "prod"; in { _meta = { region = label; }; region = label; }
# get -> { region = "prod"; }
```

### `set`

```text
set :: a -> AST -> AST
```

Attach metadata to an AST. Every existing `_meta` binding is replaced by a single one carrying the new value, including keys added by dotted bindings. When there is none, `_meta` is added to the first binding container; when there is no container, the AST is returned untouched.

```nix
meta.lib.set { version = "1.0"; author = "me"; } ast
# -> ast with metadata attached
```

### `remove`

```text
remove :: AST -> AST
```

Remove every `_meta` binding from an AST. If a `let` loses its last binding this way, `remove` drops the `let` and returns its body. An empty `let ... in` is not valid Nix.

```nix
meta.lib.remove ast
# -> ast with every _meta binding removed
```

### Re-exports

`nix-meta` re-exports the full [`nix-ast`](https://github.com/z1-0/nix-ast) API (`parse`, `render`, `eval`, `toAST`, `fromAST`, `match`, `syntax`, traversal helpers, and more). See [its documentation](https://github.com/z1-0/nix-ast#api).

</details>

## Limits

- **Lambda parameters are invisible.** A module behind `{ ... }:` has no argument values, so `_meta` cannot depend on them. An `assert` on a parameter is never forced, so metadata behind one is still readable.
- **No container, no metadata.** `with p; 42` and `x: 42` have nowhere to put a binding: `get` returns `null`, `set`/`remove` return the AST untouched.
- **IFD required.** `parse`/`render`/`eval` go through the `nix-ast` CLI; `set`/`remove` on hand-built ASTs are pure Nix.
- **Nix-invalid files fail.** Duplicate non-set definitions and repeated dynamic keys throw the same errors Nix raises.

## Testing

118 tests in a standalone flake under `tests/`: unit tests for the `set`/`remove` rewrites, integration tests through the real `parse`/`render`/`eval` pipeline, and differential tests against Nix itself.

```bash
nix flake check ./tests
```
