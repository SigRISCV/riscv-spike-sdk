# Complex Lua payload

## Generation and execution

```sh
python3 benchmark/app/payloads/lua/generate_complex.py \
    --output /path/to/stage/complex-workload.lua
```

In the guest directory containing the installed Lua interpreter:

```sh
./lua complex-workload.lua
```

Expected output:

```text
APP_OK lua workload=complex lines=2000 functions=40 calls=40 records=320 seeds=256 checksum=1918482
```

The generator creates parent directories and replaces the specified output file.
Generate once and use the identical source for raw and sig. No compiler, binary,
shared case definitions, or simulator configuration is changed by this generator.
Existing payloads are left intact.

## Fixed workload

| Property | Count / behavior |
| --- | --- |
| Lua source | Exactly 2000 newline-terminated lines, no blank/comment padding |
| Work functions | 40 distinct local functions, each called exactly once |
| Input | 256 deterministic integer seeds; all contribute to checksum |
| Records | 8 per function, 320 total |
| Tables explicitly constructed | 1 seed table, 40 record arrays, 40 bucket arrays, 320 record tables |
| Per-function work | Construct records, then process them in a second 8-iteration loop |
| Branches | Three-way integer classification for each record |
| Strings | 320 formatted labels, 320 pattern matches, length and first-byte accesses |
| Result checks | Decoded labels, record counts, positive integral function results, final checksum |
| Total explicit loop iterations | 256 seed iterations plus 640 record iterations = 896 |
| Repetition / GC | No outer repetition loop, no explicit GC invocation |

Functions combine nested record tables, indexed accumulation, conditional integer
arithmetic, string formatting/parsing, and return values. Every function result
contributes to the checked checksum. The functions intentionally share a template
but have different literal IDs and inputs: this is a synthetic parse-oriented
workload, not a claim to represent a production 2000-line Lua application.

The fixed 256 input values are wrapped across 232 source lines; functions occupy
1720 lines, table delimiters 2 lines, and the checksum/call/output section 46
lines. Wrapping enforces the requested source length without changing workload
size or introducing dead functions. Source line count alone is not a measure of
parsing complexity or runtime.

`reference_checksum` independently evaluates the workload in Python using tuples,
lists, string splitting, and integer arithmetic. It does not run Lua or read
benchmark timings. It embeds the resulting expected value into the generated Lua
assertion. Inputs, function counts, and loop counts are fixed independently of
overhead sign or magnitude.

## Validation and measurement boundary

Host validation used `luatex --luaonly complex-workload.lua` and produced the
expected checksum 1918482; a standalone host `lua` was not available. Source
structure checks also verify 2000 lines and one explicit call per work function.
Guest raw/sig QEMU validation remains the integration runner's responsibility.
No gem5 run or Lua rebuild is performed here.

If the integration runner times the entire `./lua complex-workload.lua` command,
the measurement includes interpreter startup, parsing, execution, validation, and
output. It must not be reported as isolated parser latency. This payload has not
been adjusted to obtain a particular positive overhead or cycle-model ordering.
