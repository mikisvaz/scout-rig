# Running R from Ruby

Scout-rig provides an optional R subprocess bridge for scientific analyses,
statistics, and graphics. It is independent of ScoutPython and can be called
from ordinary Ruby and Scout workflow tasks. There is no embedded R runtime.

## Requirements

Install R with `Rscript` on `PATH`. To select an installation explicitly, set
`SCOUT_RSCRIPT=/absolute/path/to/Rscript` or pass `executable:` to a call.
Base R is sufficient for the bridge and linear models; install additional
packages yourself using your normal R environment management. Scout-rig never
installs packages as a side effect of executing an analysis. The gem's existing
Python dependencies are unchanged, but loading `scout/r` does not load PyCall.
Install `scout-gear` when using the optional TSV/model adapter.

## Run a script or evaluate a value

```ruby
require 'scout/r'

out = ScoutR.run('cat(mean(x), "\\n")', variables: {x: [1, 2, 3]})
# => "2\n"

ScoutR.eval('mean(x)', variables: {x: [1, 2, 3]})
# => 2.0

ScoutR.eval_a('c(TRUE, FALSE, NA)')
# => [true, false, nil]

ScoutR.run_file('analysis.R', args: ['input.tsv', 'output.tsv'])
```

`run` accepts source text or a readable IO and returns captured stdout;
`run_file` sources a file explicitly (no guessing whether a string is code
or a filename). The source is evaluated in the calling working directory,
not the directory containing the script. `commandArgs(TRUE)` contains `args:`.
`run_file` uses a generated bootstrap script, so the `--file` argument is
not the original file path. `run` and `run_file` do not infer a result.
`eval_a` returns the last expression as a Ruby array; `eval` returns its
first element (`nil` for an empty result). They accept unclassed R vectors
(logical, integer, double, character) or NULL; vector names are not retained.
For data frames and matrices use files/TSV instead. `NA` becomes `nil`;
NaN and positive/negative infinity remain floating-point special values.

Every invocation starts a new `Rscript --vanilla` process. Variables and
loaded libraries do not carry across calls. Put related calculations into
one script. R warnings and messages on successful execution go to Ruby's
stderr by default; `diagnostics:` accepts a writable IO (or `nil` to suppress).
Failures raise `ScoutR::ExecutionError`, with `stdout`, `stderr` and `status`
(the status is nil when the executable cannot be launched). `monitor:` accepts
a callable for stdout lines **after** successful completion; it is not live
streaming. Output is buffered, so write large tables to explicit output files.

`variables:` binds Ruby primitives as R values: nil → NULL, arrays → R `c(...)`
(nil elements become NA), hashes → named R lists, strings/symbols → strings.
R applies its usual vector coercion and flattening rules; use `ScoutR.expr`
for an explicit R expression (only for trusted code):

```ruby
ScoutR.eval('is.na(value)', variables: {value: ScoutR.expr('NA_real_')})
```

Code and sourced scripts are trusted executable code, not sandboxed. The
bridge does not impose resource limits or a timeout. Use the existing job or
execution environment's resource controls when appropriate.

## Work with Scout TSV data

```ruby
require 'scout/r/tsv'

table = TSV.setup({'001' => [1, 3], '002' => [2, 5]},
                  type: :list, key_field: 'Sample', fields: %w[x y])
result = table.R(<<~RSCRIPT)
  data$ratio <- data$y / data$x
RSCRIPT
result['001']['ratio'].to_f # => 3.0
```

`TSV#R` is shorthand for `ScoutR.transform(table, code, **options)`. It loads
`data` as an R data.frame, using the key as row names. Reassign or modify
`data` to return a new TSV (`:list`, string-valued cells); `data <- NULL`
requests no returned table, for file-writing scripts. `raw: true` returns the
serialized Scout TSV rather than parsing it. The original object is not
modified. The key field, row names, field order and namespace are retained
where applicable; arbitrary Scout annotations/cast and R column types are not
round-tripped. To change the output key field deliberately set
`attr(data, 'key.field')` in R.

This is rectangular data exchange, not arbitrary Scout serialization:
`:list` and `:single` are supported; convert `:double` or `:flat` explicitly.
Keys must be nonempty and unique after string conversion. Headers must be
unique and nonempty. Tabs, NUL and line breaks in cells are rejected. Numeric
values are serialized as R's ordinary TSV text, not a binary exact format.
By default data columns are inferred using R's `type.convert`, and `NA` is
missing (Ruby nil is also written as `NA`). The key is always character, so
`001`, `#two` and even `NA` remain IDs. For character codes or explicit types:

```ruby
result = table.R('data$z <- data$y + 1',
                 col_classes: %w[character numeric numeric])
```

`col_classes:` includes the key field; nil elements select inference.
`na_strings: []` keeps the literal string `NA` in character input fields;
if that option is used, do not mix missing Ruby nil and literal `NA` in the
same field because the TSV format cannot distinguish them. Empty character
cells and missing values are not interchangeable. Use explicit character
classes to preserve text such as leading-zero values and empty strings.

The R helpers can be used in a normal R script:

```r
# Automatically sourced by ScoutR; for standalone R, source ScoutR::UTIL.
d <- scout.tsv("input.tsv")
d$adjusted <- p.adjust(d$p, method="BH")
scout.tsv.write("adjusted.tsv", d)
```

Other R source files may be loaded with `sources: ['plot', '/path/custom.R']`.
A bundled name such as `plot` resolves to `share/Rlib/plot.R`. `scout.require`
loads installed packages and fails if a package is unavailable.

## Plot and save models

```ruby
ScoutR.plot('plot.pdf', 'plot(x, x^2)', variables: {x: [1, 2, 3]})
ScoutR.plot_table('scatter.svg', table, 'plot(data$x, data$y)')
```

PNG uses pixel dimensions; SVG/PDF use inches. `width:` and `height:` are
optional. With ggplot2 use `print(ggplot_object)` inside the plot device or
source `plot` and call `scout.ggplot.save`. Graphics support depends on the
installed R build. Plot and model destinations must have an existing parent
directory; successful files replace their destination atomically on POSIX
filesystems. Failed calculations do not publish partial plots/models.

```ruby
require 'scout/r/model'

model = ScoutR::Model.new('fit.rds').fit(table, 'y ~ x')
new_data = TSV.setup({'new' => [4]}, type: :list,
                     key_field: 'Sample', fields: ['x'])
predictions = model.predict(new_data)
# New field: Prediction
intervals = model.predict(new_data, predict_args: {interval: 'confidence'})
# New fields: Prediction.fit, Prediction.lwr, Prediction.upr
```

Use `fit_args:` and `predict_args:` for named R arguments. For another R
model function, supply `method: ScoutR.expr('stats::glm')` and, if needed,
`sources:` for libraries or custom functions. Fit and predict are separate
processes; RDS files must be trusted and compatible with the R/package
versions used to read them. Predictions must return one atomic value per row
or a matrix with one row per input; existing output field names are rejected.

## Call R from a Scout workflow

No special workflow class is needed. A conventional Ruby task can return
an R-derived TSV:

```ruby
require 'scout/workflow'
require 'scout/r/tsv'

module RAnalysis
  extend Workflow
  input :table, :tsv, 'Input table with a p column'
  task :adjust => :tsv do |table|
    table.R('data$adjusted <- p.adjust(data$p, method="BH")')
  end
end
```

Keep large or complex analyses as named `.R` files in your workflow's source
or resources. Pass paths and parameters explicitly, record package versions
(e.g. `sessionInfo()`), and use the workflow's ordinary job files for
persistent outputs. Use the exact same R environment in tests and production.

See [ScoutR internals](../developer/ScoutRInternals.md) for the architecture,
legacy migration and deliberately unsupported features.
