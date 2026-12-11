# Warm Python process

An alternative execution mode for Python from Ruby: one long-lived Python
interpreter in a child process, driven over a pipe. It **complements**
`ScoutPython.run` and `ScoutPython.script`; it does not change them.

Use it when work repeats (simulations, indicator batches, many quote lookups)
*and* you need a call that cannot hang: unlike the in-process PyCall bridge,
every warm call has a deadline, and an unresponsive interpreter can be killed
and replaced.

## Why it exists

`ScoutPython.run` executes Python inside the Ruby process. PyCall holds the Ruby
GVL while Python runs (it only releases it for `PyCall.without_gvl`), so a
Python or native call that blocks indefinitely freezes **every Ruby thread in
the process**: `Timeout` cannot fire, other jobs stop, and the process must be
killed from outside. `Thread#kill` cannot be used to recover either — killing a
thread inside `PyCall.without_gvl` segfaults the interpreter, and PyCall only
permits Python calls from the thread that initialised it.

A separate interpreter is therefore the only place a deadline and a kill are
both possible. Spawning a fresh interpreter per call is too slow; keeping one
alive costs a pipe round-trip.

| Path | Per call | Deadline | Failure domain |
|------|----------|----------|----------------|
| `ScoutPython.run` (in-process) | ~0.03 ms | no | whole Ruby process |
| `ScoutPython.script` (fresh child) | ~500–1000 ms | `CMD` timeout only | the child |
| `ScoutPython.warm_call` (warm child) | ~0.11 ms | yes, per call | the child |

Measured on the reference machine: 0.027 ms for a trivial in-process call,
0.363 ms for a 250×6 DataFrame through PyCall, 0.106–0.110 ms for the same
payload through the warm bridge (JSON + pickled TSV), 460–1030 ms to start a
fresh interpreter.

## API

| Ruby | Meaning |
|------|---------|
| `ScoutPython.warm_process` / `ScoutPython.warm` | the process-wide `WarmProcess`, started on first use |
| `ScoutPython.warm_call(fn, *args, **kwargs)` | call a dotted python function, return its result |
| `ScoutPython.warm_script(text, variables = {})` | run python source; the value of `result` is returned |
| `ScoutPython.warm_alive?` | is the interpreter up? |
| `ScoutPython.warm_shutdown!` | stop it; the next call starts a new one |
| `ScoutPython.warm_restart!` | replace it (also how you pick up changed python code) |

Both entry points accept `_timeout:` (seconds) and `_restart: true` (start a
fresh interpreter first, e.g. after editing the python code); any other
underscore-prefixed keyword is reserved and never forwarded as data.

```ruby
require 'scout/python'

ScoutPython.warm_call('builtins.sum', [1, 2, 3])            # => 6
ScoutPython.warm_call('json.dumps', { 'a' => 1 }, sort_keys: true)
ScoutPython.warm_call('time.sleep', 600, _timeout: 5)       # raises Timeout after 5s

ScoutPython.warm_script(<<~PY, df: quotes_tsv)
  result = df[df['Close'] > df['Close'].mean()]
PY
```

For a dedicated process (own timeout, own environment, own working directory)
construct one directly:

```ruby
python = ScoutPython::WarmProcess.new(timeout: 600, env: { 'TZ' => 'UTC' })
python.call('scout_finance.historical', ['MSFT'], '2024-01-01', '2024-01-31')
python.shutdown!
```

`env:` is merged onto the child's environment *after* the isolation described
below, so it can deliberately reintroduce a variable.

## Values crossing the bridge

The transport is JSON, not PyCall objects, and does not depend on PyCall:

| Ruby | Python |
|------|--------|
| `Integer`, `Float`, `String`, `true/false/nil` | same |
| `Array` | `list` |
| `Hash` | `dict` |
| `TSV` | `pandas.DataFrame` (index = key field, columns = fields) |
| `Symbol` | `str` |
| `Time`, `Date`, `DateTime` | ISO 8601 `str` |

Returning, a `pandas.DataFrame` (or a `dict` with equal-length list values)
becomes a `TSV`. Scalars are unwrapped with `item()`; anything else is
converted with `to_dict()`, `tolist()` or `str()` in that order. A value with
no faithful mapping arrives as a string — the bridge prefers a lossy result
over an exception, so check the type if it matters.

Python results that would exceed the frame limit (512 MB) raise
`ProtocolError` instead of being truncated.

## Failure behaviour

| Exception | Cause | Interpreter |
|-----------|-------|-------------|
| `WarmProcess::RemoteError` | the python call raised (`error_class`, `traceback`, `function` are set) | **kept** — a normal error costs nothing |
| `WarmProcess::Timeout` | no answer within `_timeout` | killed; the next call starts a fresh one |
| `WarmProcess::Died` | the child exited or closed the pipe | replaced on the next call |
| `WarmProcess::ProtocolError` | malformed frame, oversized frame, bad JSON | replaced on the next call |
| `WarmProcess::Error` | parent class of all of the above | — |

On `Timeout` the message carries the tail of the child's stderr, which is
usually the only clue about where Python was stuck.

Callers therefore get a retryable exception instead of a frozen process. The
interpreter is shared and calls are serialised (one in flight at a time), so a
timeout also discards that clone's in-memory state; `restart!` is not needed
afterwards.

## Environment isolation

The child does **not** inherit `PYTHONHOME`, `PYTHONSTARTUP` or `PYTHONPATH`
from the Ruby process. This matters: PyCall exports the *embedded*
interpreter's `PYTHONHOME` (e.g. `/usr:/usr`) as soon as a `ScoutPython.run`
has executed, and a differently built child that inherits it loads another
version's standard library (the symptom is `No module named '_struct'`). The
child gets `PYTHONPATH` built from `ScoutPython.paths`, exactly like
`ScoutPython.script`.

## Threading and forking

- Safe to call from any Ruby thread: calls are serialised by a mutex, and the
  pipe protocol is frame-based, so no thread ever reads another's answer.
- Safe across `fork`: the child of a fork starts its own interpreter instead of
  touching the parent's pipe.
- One interpreter per Ruby process. For parallel work, create additional
  `WarmProcess` instances; do not share one across threads expecting
  concurrency.

## Caveats

- **The interpreter is long-lived, so it does not reload code.** Editing a
  python module and calling again in the same process keeps the imported
  version; call `ScoutPython.warm_restart!` after changing python sources.
  (`ScoutPython.script` starts a new interpreter every time, which is why it
  never shows this behaviour.)
- Variables are serialised, not shared: a warm call never sees in-process
  PyCall objects, module state from `ScoutPython.run`, or Ruby objects.
- Python stdout/stderr go to the parent's stderr (or a log file), never into
  the protocol pipe.
- The interpreter is stopped at process exit; a `KILL`ed Ruby process leaves the
  child to be reaped by the OS.

## See also

- [Running Python from Ruby](RunningPythonFromRuby.md) — the in-process modes.
- [ScoutPython internals](../developer/ScoutPythonInternals.md) — why the
  in-process bridge cannot offer a deadline.
