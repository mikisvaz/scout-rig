# ScoutR internals and rbbt migration

## Scope and design

The first R integration is a process/file bridge, following Scout-rig's
existing scripting philosophy rather than introducing a second workflow
engine. This port is based on `rbbt-util` master at
[`490b3639`](https://github.com/mikisvaz/rbbt-util/tree/490b3639cb596d4fc96745fe9e6f6a79844e67b5)
(`lib/rbbt/util/R.rb`, `R/eval.rb`, `R/model.rb`, `R/plot.rb` and `share/Rlib`).
The API is deliberately not a drop-in replacement: it retains the useful
capabilities without importing hidden global state and dependencies.

| File | Responsibility |
| --- | --- |
| `lib/scout/r.rb` | `ScoutR` execution, explicit R literals, variable bindings, atomic vector results |
| `lib/scout/r/tsv.rb` | Opt-in Scout TSV adapter and `TSV#R` |
| `lib/scout/r/model.rb` | Explicit RDS model persistence, fit and predict |
| `lib/scout/r/plot.rb` | Isolated SVG/PDF/PNG execution and publication |
| `share/Rlib/util.R` | Base R TSV IO, result encoding and installed-package helpers |
| `share/Rlib/plot.R` | Optional R plotting/ggplot helpers |

`require 'scout/r'` loads Ruby stdlib only. `require 'scout/r/tsv'` brings
in scout-gear's TSV module; model support builds on that adapter. Neither the
ScoutPython nor the generic scout-rig entry point changes. No R package is
loaded at Ruby require time; no external executable is required for gem
loading. The existing gem packaging still includes PyCall as a dependency.

## Execution contract

Each call generates a script in a private `Dir.mktmpdir`, sources packaged R
helpers (and explicit user sources), inserts variable bindings and executes
`Rscript --vanilla <file> <args...>` using argv, not shell interpolation.
`Open3.capture3` drains stdout and stderr separately. Both are retained on
nonzero exit, and a concise stderr tail is included in the exception message.
Successful stderr is forwarded to a writable diagnostic stream by default.
Temporary files are scoped by blocks and cleaned on normal and exceptional
exit. Calls have no mutable runtime session or socket shared between Ruby
threads/forks. They inherit the caller's working directory and environment
unless overridden; `--vanilla` disables user/site startup profiles.

`eval_a` serializes the final value to a private result file (one type line
plus one line per element; character elements use UTF-8 hex). This avoids
confusing scientific console output with the result and avoids an optional
JSON dependency. The protocol is internal, not an external storage format.
`eval` picks the first value, in line with legacy R.eval. Unsupported classed
objects, lists and matrices fail explicitly; use RDS or explicit file output
for richer objects. This implementation captures output in memory and has no
execution timeout or live monitor. An independent process is not a security
sandbox; job isolation and resource policy belong to the caller.

The TSV adapter deliberately supports rectangular `:list` and `:single`
data only. It serializes a controlled Scout-format header and checks
shape, key uniqueness and separator constraints before crossing the boundary.
The R loader reads keys as strings before converting data columns. It does
not interpret `#` in data as a comment. A second file is written only on
successful script execution if `data` is not NULL; the input file is never
rewritten. The Ruby reader reconstructs a list TSV using `TSV.setup`, avoiding
parser assumptions about comments and cached metadata. This transport is not
a lossless serialization of arbitrary types/annotations. Missing-cell marker
semantics are explicit in the user guide.

## Legacy migration map

| rbbt-util interface | Scout-rig equivalent / decision |
| --- | --- |
| `R.run(code, sources, options)` | `ScoutR.run(code, sources: [...], ...)`; returns stdout |
| `R.run(filename)` | `ScoutR.run_file(filename)`; explicit code/path distinction |
| `R.eval_a`, `R.eval`, `R.eval_run` | Same names under `ScoutR`; each is a fresh process, `eval_run` returns stdout |
| `R.ruby2R`, `R.hash2Rargs` | `ScoutR` equivalents; escaped strings, explicit `ScoutR.expr` for raw R |
| `TSV#R` / `R_method: :eval` | `TSV#R(code, **options)` after `require 'scout/r/tsv'`; no method switch |
| `R::Model` | `ScoutR::Model.new(path).fit(table, formula, ...)`, explicit RDS; `predict(table, ...)` |
| `R::PNG.plot`, `R::SVG.plot` | `ScoutR.plot` / `ScoutR.plot_table`; choose device by output suffix |
| `R::PNG.ggplot`, `R::SVG.ggplot` | ggplot2 `print()` or `scout.ggplot.save` |
| `rbbt.tsv`, `.tsv.write`, `.tsv.columns` | `scout.tsv`, `scout.tsv.write`, `scout.tsv.columns` (rectangular subset) |
| `rbbt.require` | `scout.require`; installed packages only, no implicit network operations |
| `rbbt.model.fit/predict` | `scout.model.fit/predict`; no global R model cache |

Old code with positional option hashes, `R_open` snippets, raw colon-prefixed
strings, `R::Model` name/formula cache, scalar prediction shortcuts,
`R::Model#update`, or legacy model `.formula` files needs explicit migration.
We do not define a global `R` alias or a `rbbt.*` namespace: that would create
load-order conflicts in applications that still use rbbt-util.

### Not ported in this change

- **Rserve**: the old bridge replaces `Rserve::TCPSocket.new` globally,
  manages an implicit session/socket and semaphore, and retries some startup
  errors. A process-owned session with explicit lifetime and fork policy could
  be added later if measurements establish a need. Do not copy the monkey-patch.
- **Interactive/X11/eog/xterm, animated GIF and entity-annotated SVG**: these
  are desktop or visualization-specific integrations, with external tool and
  old ggplot/gridSVG dependencies. Standard PNG/SVG/PDF are supported instead.
- **R-to-Ruby and R-to-Workflow**: legacy helpers generate Ruby source and call
  `rbbt_exec.rb`. A future reverse bridge should use Scout's actual CLI and
  explicit argument/result contracts; this patch only provides Ruby-to-R.
- **Domain-level algorithms**: heatmap/PCA/venn/imputation helpers, PSD and
  model grooming/add-fit/inpute are not general interop primitives. Keep them
  in domain packages or port separately with scientific regression tests.
- **RWorkflow**: no metadata discovery/task runner equivalent to PythonWorkflow
  is introduced. Ordinary Ruby workflows already support R-backed tasks.

## Testing and packaging

Run dependency-free Ruby process/serialization tests with:

```sh
ruby -Ilib test/scout/r/test_bridge.rb
```

Run live integration tests with Scout's existing test prerequisites and R:

```sh
ruby -Ilib:test test/scout/r/test_integration.rb
rake test
```

Integration tests gate actual R calls through the existing optional runtime
availability probe (`ScoutRig::Testing::Availability.rscript?`) using the same
executable selection as the production bridge. Tests exercise vector returns,
process isolation, real R errors, TSV keys and shape, character columns,
missing values, model persistence and PDF publication. A real R error after
the availability check is a failure, not an omission. No third-party R
packages are needed for these tests.

The gem manifest must include the R files under `share/Rlib`, not just Ruby
files. Regenerate with `rake gemspec` after staging the new files, then use
`rake build` as usual. Check the packaged gem's contents and require
`scout/r` from a clean installation before releasing. The tests do not alter
existing Python behavior or test prerequisite selection.
