# The Blade engine — internals

This is the contract between the files that make up the view layer. Every file
exists once per CPU (`.arm64.s`, `.x86_64.s`); both must implement exactly the
interfaces below. Registers are written in arm64 terms. x86-64 uses the
mapping in `framework/PlatformLinux/include/arch/x86_64/arch.inc`: args `x0..x5` → `rdi, rsi,
rdx, rcx, r8, r9`; results `x0, x1, x2` → `rax, rdx, rcx`.

Conformance is measured against real Blade: `View/tests/blade/run.sh` renders
`View/tests/blade/views/cases/*` and compares byte for byte with
`View/tests/blade/expected/*`, which `illuminate/view` produced (`make golden`).

| File | Role |
|---|---|
| `framework/Core/include/core/value.inc` | shared constants: value types, slot/array/loop/var layouts (the value model) |
| `framework/View/include/view.inc` | View's public header: directive records and the directive API |
| `framework/Core/src/Value.<arch>.s` | PHP value semantics: conversion, comparison, arithmetic, arrays, access, JSON |
| `framework/Core/src/Dispatch.<arch>.s` | calls through the registries: `_core_call_function` (helpers, statics), `_core_call_method` / `_core_obj_prop` / `_core_obj_to_str` (methods, props, classes), `_core_val_call` (see "Dispatch and the Lang registries") |
| `framework/Lang/src/Expression.<arch>.s` | parses + evaluates PHP expressions and `@php` statements, closures, exceptions |
| `framework/Lang/src/Helpers.<arch>.s` | the whitelisted generic PHP functions (strings, arrays, math, json, `is_*`, `Str::`) |
| `framework/Lang/src/Scope.<arch>.s` | the variable scope stack (`_lang_var_find`, `_lang_var_slot`, frames) |
| `framework/Lang/src/registry.s`, `framework/Lang/src/exceptions.s` | shared data: Lang's helpers, closure/exception classes; the exception class table |
| `framework/View/src/Blade.<arch>.s` | template renderer, Blade's directives, `view()->with()` |
| `framework/View/src/Loop.<arch>.s` | `$loop`'s properties |
| `framework/View/src/Components.<arch>.s` | `<x-…>` component and slot tags, the attribute bag, `@props`, `@aware` |
| `framework/View/src/registry.s` | shared data: Blade's directives, `$loop` / `$attributes` / `$slot` classes, the error page hook |
| `framework/Session/src/Bridge/View/src/Session.<arch>.s` | the Session/View bridge: `csrf_token()` `csrf_field()` `method_field()` `old()` `session()`, `$errors`, `@csrf` `@method` `@error` `@session` |
| `framework/Auth/src/Guard.<arch>.s` | `auth()` (and the login itself); `@auth` `@guest` `@elseauth` `@elseguest` are the Auth/View bridge, `Auth/src/Bridge/View/` |
| `framework/Session/src/Store.<arch>.s`, `framework/Session/include/session.inc` | the session store the two above read (see "Sessions, CSRF, validation, auth") |
| `framework/Translation/src/Translator.<arch>.s` | `__()` `trans()` `trans_choice()` `app()`; `@lang` `@endlang` `@choice` are the Translation/View bridge, `Translation/src/Bridge/View/` (see "Translations") |
| `framework/Translation/src/plurals.s` | shared data: the locale lists of the plural rules |
| `framework/Math/src/Float.<arch>.s` (ingot/math, raw) | IEEE doubles with PHP's semantics: formatting, parsing, rounding (see "Floats") |
| `framework/Math/src/Libm.<arch>.s`, `framework/Math/src/libm_data.s` (ingot/math, raw) | musl's libm (`pow`, `exp`, `log`, trig, ...), bit for bit (see "Libm") |
| `framework/Core/src/Json.<arch>.s` | `json_decode` (the translator's file reader, and the `json_decode()` helper) |
| `framework/Sqlite/*.<arch>.s`, `framework/include/{sqlite,sql}.inc` | the native SQLite engine: storage (pager, b-trees, records, schema, journal, `db:dump`) and SQL (lexer → parser → resolver → planner → executor, functions, writes, triggers); thread-safe (see "SQLite storage", "SQL engine", "SQL engine — threads") |
| `framework/Core/{Chunks,Heap,Memory}.<arch>.s`, `framework/Core/include/core/mem.inc` | the memory manager: chunk pool, persistent heap, per-thread request arena, PHP's memory-limit fatal (see "Memory") |
| `framework/Foundation/src/Threads.<arch>.s`, `framework/Core/src/Sync.<arch>.s`, `framework/Core/include/core/thread.inc`, `framework/<Pkg>/include/<pkg>/tvars.inc` | the server's thread pool, per-thread contexts, mutexes and atomics (see "Threads") |
| `app/View/components.s` | shared data: class components (`BLADE_COMPONENT`: the `components` registry) |

## Values

A value is three words `(type, a, b)`, returned in `x0, x1, x2` and stored in
memory as a 24-byte **slot** `[type, a, b]`. Types (`core/value.inc`):

| type | a | b | PHP equivalent |
|---|---|---|---|
| `V_UNDEF` (-1) | | | undefined variable / missing key; behaves as null and is never stored |
| `V_NULL` | | | `null` |
| `V_BOOL` | 0/1 | | `bool` |
| `V_INT` | int64 | | `int` |
| `V_STR` | ptr | len | `string`; bytes are immutable once created |
| `V_HTML` | ptr | len | `Illuminate\Support\HtmlString`: `{{ }}` does not escape it |
| `V_ARRAY` | ARR* | | `array`; with `ARRF_OBJECT` it is a `stdClass` |
| `V_TABLE` | collection | | a static model table (`COLL_*` in `ingot.inc`), iterable, countable |
| `V_ROW` | collection | row | one row of a table; `->field` / `['field']` read a column as `V_STR` |
| `V_OBJECT` | class id | instance | builtin objects: `OBJ_LOOP` (`$loop`, b = LOOP*), `OBJ_ATTRS` (`$attributes`, b = ARR*), `OBJ_SLOT` (`$slot`, b = CSLOT*), `OBJ_APPEND` (`prepends()`, b = slot*), `OBJ_ERRORS` (`$errors`), `OBJ_SESSION` (`session()`), `OBJ_AUTH` (`auth()`), `OBJ_APP` (`app()`), `OBJ_TRANSLATOR` (`app('translator')`, `trans()`); the last five have no instance (b = 0) and read global state |
| `V_FLOAT` (9) | IEEE-754 binary64 bits | | `float`; the bits travel in a general register, see [Floats](#floats) |
| `V_BLOB` (16) | ptr | len | an SQLite BLOB; database layer only (`framework/Sqlite/`): it sorts after text and prints as bytes. Convert it to `V_STR` before it reaches PHP-level code (PDO returns blobs as strings) |

All memory for values comes from the per-request arena (`_core_arena_alloc`).

### Arrays

Header (`ARR_*`, 56 bytes) + contiguous entries (`ENT_*`, 48 bytes: key slot,
value slot) in insertion order. Keys are `V_INT` or `V_STR`, normalised the
PHP way: decimal-integer strings (`"7"`, not `"07"`) become ints, bools become
0/1, floats truncate like `(int)`, null becomes `""`. `ARR_NEXT` is the next key for
`$a[] = ...` (max int key + 1, at least 0).

**Key index (V1).** Below 8 entries (`ARR_IX_MIN`) lookup is a linear scan.
From 8 on, `ARR_INDEX` points at a hash index over the entries, so keyed
reads and writes are O(1) and building an n-entry array is O(n), not O(n²)
(200k keyed inserts: 39 s before, 0.22 s after). The threshold was measured:
4, 8 and 16 entries are indistinguishable for small arrays (the interpreter
dominates), 8 is where a scan starts to cost.

- *Layout* (`IX_*`, Value.<arch>.s only): table mask, the `ARR_COUNT` and
  `ARR_ENTRIES` it was built for (a snapshot), then a power-of-two table of
  u64 cells (≥ 2 × `ARR_CAP`, so load ≤ ½): low 32 bits the entry position + 1
  (0 = empty), high 32 the key hash. Open addressing, linear probing; a cell
  matches when hash, key type and key are equal. Positions, not pointers: the
  entries stay the one ordered store (iteration never touches the index).
- *Hash*: `V_INT` keys by a Fibonacci multiply (× 0x9E3779B97F4A7C15, top
  32 bits); `V_STR` keys by FNV-1a 64 folded to 32 bits. Same on both arches.
- *Maintained by the one append path* (`val_arr_append`, behind `_core_arr_slot`
  and `_core_arr_push`): a current index gets the new entry filed; a missing, stale
  or too-full one is rebuilt (so growing the entries — a new buffer — rebuilds
  once per doubling: amortised O(1)). `_core_arr_clone` (and so `_core_arr_cow`) copies a
  current index, or builds one; `c_assign` (Collection) hands it over with
  the entries it moves. The index comes from `val_alloc`, the allocator that
  makes the array's entries; out of memory just leaves the array unindexed.
- *Invariant — trusted only while its snapshot matches*: a lookup uses the
  index only when `IX_COUNT = ARR_COUNT` and `IX_ENTRIES = ARR_ENTRIES`, else
  it scans. So writers that remove entries in place (Collection `forget`,
  `pull`, `pop`, `shift`, `@endsession`'s pop, `explode`'s negative limit) need
  nothing: the count changes and the next append rebuilds. A writer that
  rewrote keys in place *without* changing `ARR_COUNT` would have to store 0 in
  `ARR_INDEX` — there is none today (sorts build new arrays).
- *Threads*: only writers (appends, clones) build or change an index — a
  lookup never does. Arrays shared read-only between threads (the lang cache,
  boot-time data) were indexed when they were built, by their builder, and
  are only read after.

**Copy-on-write.** PHP arrays are values. `ARR_OWNER` holds the address of the
one slot allowed to mutate the array in place. A write through slot `S` calls
`_core_arr_cow(S)`: if the array's owner is not `S`, the array is cloned, the clone's
owner becomes `S`, and the clone is stored into `S`. Whenever an array value is
*copied* (assigned to a variable, stored into another array, bound as a foreach
variable), the engine stores it with its owner cleared, so the next write from
either holder clones.

## Value.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_core_val_to_str` | `(t,a,b) → (ptr,len)` | PHP string conversion: null/false → "", true → "1", ints decimal, floats `_math_flt_to_str` (precision 14), arrays → "Array", ROW/TABLE → "", objects via `_core_obj_to_str` |
| `_core_val_truthy` | `(t,a,b) → bool` | "", "0", 0, 0.0, -0.0, null, false, empty array → false (NAN is true); objects and stdClass always true; TABLE by count |
| `_core_val_to_int` | `(t,a,b) → int` | `(int)` cast: floats `_math_flt_to_int` (truncate; NAN/INF → 0; out of range wraps modulo 2^64); strings by their leading number (`"42abc"` → 42, `"1e3"` → 1000, a float string saturates); arrays → 0/1 |
| `_core_val_to_float` | `(t,a,b) → bits` | `(float)` / `zval_get_double`: strings `_math_flt_strtod` of the leading number (0 if none), bools/ints converted, arrays → 0/1, objects 1 |
| `_core_val_is_numeric` | `(ptr,len) → (type, value, info)` | PHP numeric string (`_math_num_scan` without trailing data): type 0 / `V_INT` / `V_FLOAT` (value = bits) |
| `_core_val_loose_eq` | `(t1,a1,b1,t2,a2,b2) → bool` | PHP 8 `==` |
| `_core_val_strict_eq` | `(t1,a1,b1,t2,a2,b2) → bool` | `===` (arrays: same pairs, same order, strict values) |
| `_core_val_compare` | `(t1,a1,b1,t2,a2,b2) → -1/0/1` | PHP 8 `<=>`; also drives `< <= > >=` |
| `_core_val_count` | `(t,a,b) → int` | arrays, tables; strings → byte length (an extension; PHP throws) |
| `_core_val_add` `_core_val_sub` `_core_val_mul` `_core_val_div` `_core_val_mod` `_core_val_pow` | `(t1,a1,b1,t2,a2,b2) → (t,a,b)` | PHP 8: operands converted like PHP (numeric/leading-numeric strings, bools, null; other strings and arrays are an error); int op int stays an int unless it overflows (then the double operation, PHP's `(double)a op (double)b`); `/` gives an int only when exact; `%` works on ints (floats wrap like `(int)`, float strings saturate; `% -1` is 0); `**` on ints squares while it fits, like `pow_function_base`, else `_math_flt_pow`; anything with a float is a float; `/ 0`, `/ 0.0`, `% 0` set the error; `array + array` is a union |
| `_core_val_concat` | `(t1,a1,b1,t2,a2,b2) → (V_STR,ptr,len)` | `.` |
| `_core_val_index` | `(t,a,b, kt,ka,kb) → (t,a,b)` | `$x[k]`: arrays; strings with int key → 1-byte string; TABLE + int → V_ROW; ROW + string → column; else `V_UNDEF` |
| `_core_val_prop` | `(t,a,b, name_ptr,name_len) → (t,a,b)` | `$x->name`: arrays/stdClass by string key; ROW → column; V_OBJECT → `_core_obj_prop`; else `V_UNDEF` |
| `_core_val_json` | `(t,a,b) → (ptr,len)` | `json_encode` with default flags (`""` when it would fail: bad UTF-8, INF or NAN; `json_encode()` then gives false); floats `_math_flt_json`: `/` → `\/`, non-ASCII → `\uXXXX` (surrogate pairs), control chars `\b \f \n \r \t \u00XX`; list arrays `[...]`, others and stdClass `{...}` (empty stdClass `{}`); ROW → object of its columns; TABLE → list of rows |
| `_core_arr_new` | `(cap) → ARR*` | |
| `_core_arr_norm_key` | `(t,a,b) → (t,a,b)` | |
| `_core_arr_find` | `(ARR*, kt,ka,kb) → slot* \| 0` | normalises the key |
| `_core_arr_slot` | `(ARR*, kt,ka,kb) → slot*` | find or append (value `V_NULL`); keeps `ARR_NEXT` |
| `_core_arr_push` | `(ARR*) → slot*` | append at `ARR_NEXT` |
| `_core_arr_clone` | `(ARR*) → ARR*` | shallow copy, owner 0 |
| `_core_arr_cow` | `(slot*) → ARR*` | see copy-on-write |
| `_core_val_set_error` | `(msg_cstr)` | sets `_val_error` (quad, nonzero = message cstr) if not already set |

`_val_error` (a per-thread quad, `T_val_error`) is cleared by Blade before each expression and
checked after it.

## Floats

The float and libm code is the **raw** package `ingot/math` (`Math/`, P1-0d):
it uses no Ingot header or function, takes and returns doubles as bits in
general registers, and keeps its ~14 KiB scratch (big integers, digit
buffers) in a per-thread workspace that `math/host.inc` locates — inside
Ingot the thread context (`math/tvars.inc` joins the build's `tvars.inc`),
standalone a static block. Its Ingot bridge (`Math/src/Bridge/Ingot/`) is
`_math_flt_to_str` / `_math_flt_json`, which copy into the arena. The raw API:
`Math/README.md`. `.env` reading is likewise the raw `ingot/dotenv` plus its
bridge (`_dotenv_env`, `_dotenv_env_or`, `_dotenv_env_load`).

`V_FLOAT` keeps the IEEE-754 binary64 bits in `a`; code moves them to an FP
register (`fmov d0, x1` / `movq xmm0, rsi`) only to compute. arm64: d8–d15 are
callee-saved and `ENTER` does not save them, so the float code uses only
d0–d7 and d16–d31. x86-64 SysV: no xmm register survives a call.

PHP 8.5 semantics, exactly:

- **String conversion** (`echo`, `.`, `(string)`, `{{ }}`) is precision 14,
  `%.14G` (`zend_gcvt(v, 14, '.', 'E')`): 14 significant digits rounded
  half-even on the exact binary value, trailing zeros dropped; exponential
  `d.dddE+n` when the decimal exponent is < -4 or ≥ 14 (one digit gets `.0`:
  `1.0E+15`, `1.0E-5`); `-0`, `INF`, `-INF`, `NAN`.
- **JSON** (`json_encode`, serialize_precision = -1) is the shortest digit string
  that reads back as the same double (ties to the even digit, nearest to the
  value), laid out like `zend_gcvt(v, 17, '.', 'e')`: `0.30000000000000004`,
  `1.0e+17`, `1000000000000000`, `-0`, `5.0e-324`. INF/NAN fail the encoding.
- **Parsing** (literals, numeric strings, `(float)`, `json_decode`) is
  correctly rounded, half-even (`zend_strtod`): `[ws][+-]digits[.digits][(e|E)[+-]digits]`,
  no hex/inf/nan words. Numeric strings follow `_is_numeric_string_ex`
  (leading whitespace, trailing whitespace, 20+ digit or ≥ 2^63 integers
  become floats with an overflow flag used by `==` between two strings).
- **Comparison** (`zend_compare`): int vs float as doubles; NAN compares as
  "greater" (`<=>` is 1, `==` false); float vs non-numeric string compares
  the precision-14 string; numeric strings vs each other follow
  `zendi_smart_strcmp`; `===` on floats is `==` of the doubles.
- `round` (`_php_math_round`: pre-rounding fix-up, 1e16 limit, |places| ≥ 23
  through a decimal string), `number_format` (ints and floats ≥ 2^52 exactly;
  others `round` + `%.*F`), `sprintf` `%e %E %f %F %g %G` (`php_conv_fp` /
  `zend_gcvt`; precision ≤ 53; `NaN`/`INF`/`-INF` ignore the width), `fmod`
  (exact), `floor`/`ceil` (always floats), `intdiv`, `abs`, `min`/`max`
  (2 arguments: PHP's frameless numeric fast path; 3+: the int/float/generic
  loop; one array: `zend_hash_minmax`), `range` (PHP 8.3+ float ranges).

Every digit is exact: Float.<arch>.s works on big integers (32-bit limbs) —
the full decimal expansion of the double for fixed precision, the
Steele–White/Gay interval search for the shortest digits, and big-integer
division for parsing. `**` / `pow()` and the math functions are musl's C
library code, bit for bit (see [Libm](#libm)).

### Float.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_math_flt_to_str` | `(bits) → (ptr,len)` | precision 14 (arena) |
| `_math_flt_json` | `(bits) → (ptr,len)` | shortest round trip, finite only (arena) |
| `_math_flt_gcvt` | `(bits, ndigit, expchar, buf) → len` | `zend_gcvt`: ndigit ≥ 0 significant digits, < 0 shortest (laid out as 17) |
| `_math_flt_conv_fp` | `(bits, fmt, precision, buf) → (len, negative)` | `php_conv_fp` for finite values: fmt `'F'`, `'e'` or `'E'`; the sign is not written; precision ≤ 318 |
| `_math_flt_dtoa` | `(bits, mode, ndigits) → (digits, nd, decpt)` | `zend_dtoa` of \|v\| (modes 0, 2, 3); digits are static |
| `_math_flt_strtod` | `(ptr,len) → (bits, consumed)` | `zend_strtod`; consumed 0 when there is no number |
| `_math_num_scan` | `(ptr,len, allow_errors) → (type, value, info)` | `_is_numeric_string_ex`: type 0 / `V_INT` / `V_FLOAT`; info bit 0 trailing data (allowed), bit 1/2 integer overflow up/down |
| `_math_flt_to_int` | `(bits) → int` | `(int)`: truncate, NAN/INF → 0, out of range modulo 2^64 |
| `_math_flt_to_int_cap` | `(bits) → int` | float strings to int: saturating, NAN/INF → 0 |
| `_math_flt_round` | `(bits, places, mode) → bits` | `_php_math_round`, modes 1–4 (`PHP_ROUND_HALF_*`) |
| `_math_flt_fmod` | `(x, y) → bits` | C `fmod`, exact |
| `_math_flt_pow` | `(x, y) → bits` | C `pow`: `_math_pow` |
| `_math_flt_pow10` | `(n) → bits` | nearest double to 10^n |

Not reentrant (static big integers and digit buffers).

### Libm

The reference PHP is a static build for x86-64 linked against musl, so
PHP's `pow()`/`**`, `exp()`, `sin()`, ... — and the math functions of the
SQLite inside it — are musl libm compiled to SSE2 doubles without FMA.
`Libm.<arch>.s` ports musl 1.2.6's double functions (`src/math`: the ARM
optimized-routines `exp`/`exp2`/`log`/`log2`/`pow`, the fdlibm-derived rest)
so that every result equals PHP's bit for bit:

- the same tables and constants (`libm_data.s`, pure data shared by both
  arches: the `__exp_data`, `__pow_log_data`, `__log_data`, `__log2_data`
  structs dumped from compiled musl in their no-FMA layout, `ipio2`/`PIo2` of
  `__rem_pio2_large`, and one block per function, index = 8-byte slot);
- the same operations in the same order (C's left-to-right grouping), each a
  round-to-nearest double operation; no fused multiply-add (arm64 never uses
  `fmadd`/`fmsub`/`fnmadd`/`fnmsub`; x86-64 must not use FMA or x87);
- x86-64 NaN rules: an operation creating a NaN (`0/0`, `inf-inf`,
  `sqrt(-1)`, `sin(inf)`) gives the default NaN `0xfff8000000000000` (arm64
  would give `0x7ff8…`); NaN operands propagate quieted, the first operand
  winning when both are NaNs (arm64 would prefer a signaling one): `pow` and
  `atan2` return `x` / `y` respectively, as PHP does; `x` returned untouched
  where the C does `return x`.

Doubles travel as raw bits in general registers, `(x[, y]) → bits` (x0, x1
→ x0 / rdi, rsi → rax). Reentrant; arm64 uses d0–d7 and d16–d31 only.

Per arch:

- **arm64** reproduces the x86 NaNs with explicit shims (`LM_NAN`,
  `LM_SQRT`, `LM_FIXNAN`, `lm_invalid`, `lm_nan2`) where an operation could
  create a NaN, since arm64's default NaN is `0x7ff8…`.
- **x86-64** (`Libm.x86_64.s`) is the arm file op for op in scalar SSE2
  (`addsd`/`mulsd`/`divsd`/`sqrtsd`, constants as `[rip]`/table memory
  operands; no FMA, no x87, no SSE4.1). Its NaNs are the CPU's own, which
  are PHP's: `__math_invalid` is `(x-x)/(x-x)`, `sin(inf)` `x-x`,
  `asin(2)` `0/(x-x)`, pow's and atan2's two-NaN case a plain `addsd` with
  the C left operand as destination. Specifics: `floor()` in
  `__rem_pio2_large` is a truncating convert stepped down by 1 (no
  `roundsd`); C `(int)` is `cvttsd2si`, `(double)k` `cvtsi2sd`; `ki` of
  exp/exp2/pow is the bits of `z + Shift`; `SET_LOW_WORD(v, 0)` clears the
  low 32 bits; `k*pio2_1`, `k*pio2_1t` are computed at run time (= the
  folded C constants); `0x1p-120f` is the double `0x3870000000000000`.
  Only caller-saved registers are clobbered; the hyperbolic functions and
  the large `__rem_pio2` path use `ENTER` frames around their calls.

**Engine arithmetic follows the same NaN rule** (PHP's `+ - * /`, `fdiv`,
`fmod` are SSE operations too): Value.arm64.s's float `+ - * /` and
Helpers.arm64.s's `fdiv` turn a NaN made from two non-NaN operands into
`0xfff8…` (a NaN operand already propagates the same way on both CPUs,
first operand first); `_math_flt_fmod`'s invalid case is `(x*y)/(x*y)` on both
arches (x quieted if a NaN, else y quieted if a NaN, else `0xfff8…`).
`NAN` (the constant) and `log(x, 1)` stay `0x7ff8…` (`ZEND_NAN`), and unary
minus is `x * -1`, which keeps a NaN's sign, as in PHP.

| Function | C | PHP |
|---|---|---|
| `_math_pow(x, y)` | `pow` | `**`, `pow()` (via `_math_flt_pow`; int ** int squares first, like `pow_function_base`) |
| `_math_exp` `_math_exp2` `_math_expm1` | `exp` `exp2` `expm1` | `exp()`, `expm1()` |
| `_math_log` `_math_log2` `_math_log10` `_math_log1p` | `log` `log2` `log10` `log1p` | `log()`, `log10()`, `log1p()`; `log(x, b)`: b = 2 → `log2`, 10 → `log10`, 1 → `NAN`, ≤ 0 → error, else `log(x) / log(b)` |
| `_math_sin` `_math_cos` `_math_tan` | `sin` `cos` `tan` (`__rem_pio2`, `__rem_pio2_large`) | same names |
| `_math_asin` `_math_acos` `_math_atan` `_math_atan2(y, x)` | same | same names |
| `_math_sinh` `_math_cosh` `_math_tanh` `_math_asinh` `_math_acosh` `_math_atanh` | same (`__expo2`) | same names |
| `_math_cbrt` `_math_hypot(x, y)` | `cbrt` `hypot` | `hypot()` |
| `_math_sqrt` | `sqrt` (`sqrtsd`: negative → default NaN) | `sqrt()` |

`deg2rad(x)` is `(x / 180.0) * M_PI`, `rad2deg(x)` `(x / M_PI) * 180.0`,
as PHP computes them. Checked against PHP (`pack('d', f($x))`) on ≥ 500k
generated inputs per function (specials, NaN payloads, subnormals, huge
arguments for the trig reduction, results near overflow/underflow), all
equal — on arm64 (qemu) and natively on x86-64; the engine's NaN-producing
arithmetic (`+ - * / ** fmod fdiv log(x, b)` and negation on specials and
NaN payloads) gives identical bits on both arches and in PHP.

## Lang/src/Expression.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_lang_expr_eval` | `(ptr,len) → (t,a,b)` | one full expression (assignment and `and`/`or`/`xor` included). Never returns `V_UNDEF` (→ `V_NULL`). Trailing input is an error |
| `_lang_expr_exec` | `(ptr,len)` | `@php` block: statements separated by `;` (empty ones allowed) |
| `_lang_expr_assign` | `(lv_ptr,lv_len, t,a,b)` | store a value through an lvalue written in source form (`$v`, `$a['k']`, `$a[]`); used for `@foreach` targets |

Grammar (PHP 8 precedence, loosest first): `or` · `xor` · `and` ·
assignment `= += -= *= /= .= %= **= ??=` (right-assoc; lvalue = `$var` followed by
any `[expr]`, `[]`, `->name`) · `? :` and `?:` · `??` (right) · `||` · `&&` ·
`== != === !== <> <=>` · `< <= > >=` · `.` · `+ -` · `* / %` · unary `! - +`, prefix `++ --`
and casts `(int) (integer) (float) (double) (string) (bool) (boolean) (array) (object)`
(unary `-x` is `x * -1` and `+x` is `x * 1`, as PHP compiles them) · `**`
(right) · postfix `[expr]`, `->name`, `?->name`, `->name(args)`, `++ --` on an
lvalue (prefix yields the new value, postfix the old; null++ is 1, null-- stays
null, bools are unchanged, numeric strings become numbers, floats step by 1) · primary:
`$var`, number literal (decimal / `0x` / `0b` / `0o` / leading-0 octal ints,
`_` separators; floats `1.5 .5 1. 1e3 1E-3 1_000.5 1.e3`; an int literal past
int64 is a float), `'…'` (escapes `\'` `\\`), `"…"` (escapes `\n \t \r \v
\e \f \0 \\ \$ \"`, interpolation of `$var`, `$var[…]`, `$var->name`, `{$expr}`),
`true false null` (any case), `[…]` and `array(…)` literals with `key => value`
and trailing comma, `( expr )`, `name(args)` and `Class::name(args)` calls,
constants `PHP_EOL PHP_INT_MAX PHP_INT_MIN PHP_INT_SIZE STR_PAD_LEFT STR_PAD_RIGHT
STR_PAD_BOTH INF NAN M_PI M_E M_SQRT2 M_SQRT1_2 M_PI_2 M_PI_4 M_1_PI M_2_PI M_LN2
M_LN10 M_LOG2E M_LOG10E PHP_FLOAT_EPSILON PHP_FLOAT_MAX PHP_FLOAT_MIN
PHP_FLOAT_DIG PHP_ROUND_HALF_UP/DOWN/EVEN/ODD SORT_REGULAR SORT_NUMERIC SORT_STRING
ARRAY_FILTER_USE_BOTH ARRAY_FILTER_USE_KEY` (any case),
and the special forms `isset(a, …)` (true if every arg is neither undefined nor
null; never errors) and `empty(x)`.

`a > b` and `a >= b` evaluate `b < a` / `b <= a` (PHP swaps the operands), so
NAN and uncomparable arrays answer false both ways.

Short-circuiting (`&& || and or ?? ?: ? :`) parses the untaken side with the
per-thread skip flag `_expr_skip` (`T_expr_skip`) raised: nothing is called, assigned or allocated,
results are `V_NULL`. Reading an undefined variable or key is `V_UNDEF`, not an
error (Laravel would throw; fixtures avoid it). Errors (syntax, unknown function,
division by zero, ...) set `_val_error` via `_core_val_set_error`; evaluation then
returns `V_NULL` as soon as practical.

Arrow functions (D5): `fn (params) => expr` (also `FN`, case-insensitive) is a value of
`V_OBJECT OBJ_CLOSURE`, b = CLOSURE* (core/value.inc: body source span, parameters with
optional default-expression spans, captured variables). Parameter type hints, `?`,
`|`, `&` and a `: type` return type are skipped. The body and the defaults are parsed
with the skip flag up (nothing runs) and kept as source; the variables the body
mentions (`$name` anywhere in its text, except parameters and `$this`) that are bound
now are copied into `CL_CAPS` (by value, as PHP). A call (`$f(…)`, `(fn …)(…)`, any
postfix `(` after a value; `_core_val_call` from handlers) pushes an isolated frame
(`_lang_view_frame_push_isolated`: View::share()d data stays visible), binds the captures,
then the parameters (missing ones from their defaults, evaluated then; none →
ArgumentCountError), evaluates the body with `_lang_expr_eval` and pops the frame.
JSON of a closure is `{}`.

Closures with bodies (D6): `function (params) use ($a, &$b): type { … }` and
`static function` / `static fn` (`static` is ignored: there is no `$this`) are the
same CLOSURE record with `CL_KIND = CLK_BODY`: `CL_BODY` is the `{ … }` block's
source, run by `Ls_run_body` (the value of its `return`, else null). Parameters
(`Lx_params`, shared with arrow functions) also take `...$rest` (`CLP_DEF = -1`:
the remaining arguments as a list). `use ($a)` copies the value when the closure is
created; `use (&$b)` turns the creating frame's binding into a reference
(`_lang_var_make_ref`): the binding becomes `V_REF` (17, a = a 24-byte arena cell holding
the value; the cell takes over `ARR_OWNER`) and `CL_CAPS` keeps `V_REF` → the same
cell, which `_lang_closure_call` binds with `_lang_var_bind_ref`. `_lang_var_find` / `_lang_var_slot`
dereference a `V_REF` binding, so every read and write goes to the cell (recursion
via `use (&$fib)` works). `V_REF` only ever sits in a scope binding or in `CL_CAPS`.
`strlen(...)` (a first-class callable) is `CLK_NAMED`: `CL_BODY/CL_BLEN` is the
function's name, called with `_core_call_function`. Callable strings (`'strtoupper'`)
go through `_core_val_call` as before.

| Function | Signature | Notes |
|---|---|---|
| `_core_val_call` | `(t,a,b, argv, argc) → (t,a,b)` | (`Core/src/Dispatch`) an object whose class has `CLS_INVOKE` (a closure: `_lang_closure_call`), or a function named by a string (`'strtoupper'`); anything else throws Error "Value not callable". **The** way asm calls a PHP callable (Collection, array_map, array_filter) |
| `_lang_closure_call` | `(CLOSURE*, argv, argc) → (t,a,b)` | by kind: arrow → `_lang_expr_eval`, body → `Ls_run_body`, named → `_core_call_function` |
| `_lang_var_make_ref` | `(name_ptr, name_len) → cell` | Blade.<arch>.s; current frame's binding → `V_REF` (created as null when absent) |
| `_lang_var_bind_ref` | `(name_ptr, name_len, cell)` | Blade.<arch>.s |

Statements (D6, Expression.<arch>.s "Statement runner"): a closure body and an
`@php … @endphp` block (`_lang_expr_exec`, which now loops `Ls_stmt`) run statements
straight from the source: expression statements, `{ … }`, `if / elseif / else if /
else` (braces or a single statement), `foreach ($x as [$k =>] $v)` (also
`[$a, 'k' => $b]` destructuring, via `Lx_store_lv`; by-reference `&$v` is an
error), `for (a, b; c; d, e)`, `while`, `do … while`, `break [n]`, `continue [n]`,
`return [expr]`, and `try { } catch (A | B $e) { } … finally { }` (the variable is
optional). `Ls_stmt` returns a completion code: `SC_NORMAL 0, SC_BREAK 1,
SC_CONT 2, SC_RET 3` (value in `T_stmt_ret`), `SC_ERR 4` (an error / exception is
pending); levels of `break n` in `T_stmt_lvl`. A construct finds the extent of each
part lexically first (`Ls_match`, `Ls_scan_to`, `Ls_skip_stmt`: brackets, strings,
comments), so a statement that stops early never strands the cursor. foreach over
an array iterates a snapshot (the array loses its owner: a write in the body
copies); over a Collection it iterates the live object.

Exception objects (D6): `new X($message = '', $code = 0, $previous = null)` for the
classes of `Lang/src/exceptions.s` (`_lang_exc_classes`: name, parent — Throwable, Exception,
Error and the SPL / engine / Illuminate\Database / Illuminate\Support ones Laravel
throws) is `V_OBJECT OBJ_EXCEPTION` (12), b = EXC record (core/value.inc: class cstr,
message, code slot, previous slot). Methods `getMessage()`, `getCode()`,
`getPrevious()`; `get_class()`. `throw expr` is an expression (also in arrow
functions): it sets `T_val_error` / `T_val_exc` from the object and keeps the
object in `T_val_exc_obj` (so `catch` / rethrow give the same instance). `catch`
matches by `_lang_exc_is_a` (an engine error, class 0, is an `Error`); `_lang_exc_current`
turns the pending error into an object. `new stdClass` and `new
\Illuminate\Support\Collection(…)` also work; any other class: Error `Class "X"
not found`.

| Function | Signature | Notes |
|---|---|---|
| `_lang_exc_find` | `(name_ptr, name_len) → row \| 0` | case-insensitive; callers (new, catch) drop a leading `\` |
| `_lang_exc_is_a` | `(class_cstr, name_ptr, name_len) → bool` | |
| `_lang_exc_new` | `(class_cstr, argv, argc) → (t,a,b)` | |
| `_lang_exc_current` | `() → EXC*` | |

Exceptions (D5): `T_val_exc` is the PHP class (cstr) of the pending error, 0 for an
engine error. `_core_val_throw(class, msg)` sets both (first error wins, like
`_core_val_set_error`, which sets class 0 except for "Division by zero" / "Modulo by zero":
DivisionByZeroError); `_core_val_clear_error()` clears both. `tinker` prints a thrown
exception as `ERROR <class>: <message>` on stdout (exit 0), other errors as before.

Assignment copies: a stored `V_ARRAY` gets its owner cleared (copy-on-write).
`$x[] = v` and `$x['k'] = v` autovivify missing/null variables and keys into
empty arrays.

Variables are reached only through Lang's scope stack (`_lang_var_find`,
`_lang_var_slot`). Function calls go to `_core_call_function`, method calls to
`_core_call_method`, property reads to `_core_val_prop`.

**Packages** (phase R + P1-0, `MODULES.md`): Core (values, dispatch) ← Lang
(expressions, helpers, scope) ← View (Blade, components). Other packages plug
in through registries — helpers, methods, classes, array classes, directives —
never by being named in View; their template glue lives in bridges
(`<Pkg>/src/Bridge/View/`).

## Dispatch and the Lang registries

`Core/src/Dispatch.<arch>.s` resolves every call by name through the
registries (`Core/include/registry.inc`; see "Registries"). Each module registers
its own — nothing in View or Lang names Translation, Auth, Session or
Database.

| Function | Signature | Notes |
|---|---|---|
| `_core_call_function` | `(name_ptr,name_len, argv,argc) → (t,a,b)` | the `helpers` record of that name (case-insensitive); else, for `Prefix::rest`, the `statics` record of `Prefix::` gets `(rest_ptr, rest_len, argv, argc)` (`DB::select` → `_database_facade`); else error "Call to undefined function", null. `argv` → `argc` consecutive slots |
| `_core_helper_find` | `(name_ptr,name_len) → record \| 0` | the hash index (below); `is_callable('name')` |
| `_core_call_method` | `(recv_slot*, name_ptr,name_len, argv,argc) → (t,a,b)` | a flagged array (`ARRF_COLL`) → its array class's `AC_METHOD` (`_core_arr_class`; Collection: `_collections_method`); a `V_OBJECT` whose class has `CLS_METHOD` → that (`OBJ_DBCONN` → `_database_method`); else the `methods` record (class, name): `handler(recv_slot, argv, argc)`; else "Call to undefined method", null |
| `_core_obj_prop` | `(t,a,b, name_ptr,name_len) → (t,a,b)` | the `props` record (class, name): `getter(instance)`; `V_UNDEF` when unknown |
| `_core_obj_to_str` | `(t,a,b) → (ptr,len)` | the class's `CLS_TOSTR`, else `""` |
| `_core_obj_class` | `(class_id) → record \| 0` | leaf; the `classes` record |
| `_core_val_call` | `(t,a,b, argv,argc) → (t,a,b)` | see Lang/Expression |

**The helpers index.** `_core_helpers_boot` (a `HOOK_BOOT` hook, order -100,
registered by `Core/src/registry.s`) hashes every `helpers` record into a
512-slot open-addressing table (FNV-1a over the ASCII-lowercased name,
linear probing; on a duplicate name the higher order wins). It runs in
`_foundation_kernel_main` before any thread exists and is read-only afterwards, so
lookups take no lock. With more than 256 records it is not built and
`_core_helper_find` walks the section. `methods`, `props` and `classes` are small
and scanned (class id first).

**Who registers what** (`registry.s` in each folder):

| Module | Helpers | Classes (methods / props) |
|---|---|---|
| Lang | the generic functions (types, arrays, strings, math, `json_*`, `Str::*`) | `OBJ_CLOSURE` "Closure" (`CLS_INVOKE` `_lang_closure_call`), `OBJ_EXCEPTION` (`CLS_NAMEOF` `_lang_exc_class_name`; `getMessage getCode getPrevious`) |
| Collections | `collect`, `Collection::make wrap empty times range` | the array class `ARRF_COLL` (`ARRAY_CLASS`: name, `new`, `__toString`, `__get`, methods) |
| Database | statics `DB::` → `_database_facade` | `OBJ_DBCONN` "Illuminate\\Database\\SQLiteConnection", `CLS_METHOD` `_database_method` |
| Translation | `__ trans trans_choice app` | `OBJ_APP`, `OBJ_TRANSLATOR` |
| Auth | `auth` | `OBJ_AUTH` |
| Session/src/Bridge/View | `csrf_token csrf_field method_field old session` | `OBJ_ERRORS`, `OBJ_SESSION` |
| View | — | `OBJ_LOOP` (props), `OBJ_ATTRS` `OBJ_SLOT` `OBJ_APPEND` (`CLS_TOSTR` `_view_comp_obj_to_str`; methods; `$slot->attributes`) |

`get_class($o)`: stdClass, or the array class's `AC_NAME` (Collection), for flagged arrays; for a builtin
object its class's `CLS_NAMEOF(instance)` or `CLS_NAME`; a class with neither
(e.g. `$loop`) throws the TypeError, as before. `is_callable`: an object with
`CLS_INVOKE`, or a string `_core_helper_find` knows.

A handler is `(t,a,b) handler(argv, argc)` (`Lang/Helpers` documents the
`HANDLER` / `ARG` / `Lh_*` conventions). `Str::limit` is just the name
`"Str::limit"`.

`$loop` (`OBJ_LOOP`, b = LOOP*): `index iteration remaining count first last
even odd depth parent` (parent → the enclosing loop object, or null).

Session-backed objects (methods registered by Session/src/Bridge/View, Auth;
their string form is `""`, they are always truthy):
- `$errors` (`OBJ_ERRORS`, a `ViewErrorBag` forwarding to its default bag):
  `has(key = null)` (null → `any()`), `any`, `first(key = null)` (`""` if none),
  `get(key)` and `all()` (lists), `count`, `isEmpty`, `isNotEmpty`,
  `getBag(name)` (the one bag). Shared into every view as `errors`.
- `session()` (`OBJ_SESSION`): `get(key, default)`, `has(key)`, `token()`.
- `auth()` / `auth(guard)` (`OBJ_AUTH`): `check`, `guest`, `id` (int or null),
  `user` (a `V_ROW` of the user provider's table: `->id ->name ->email`, or null),
  `guard(name)` (itself; there is one guard).

- `app()` (`OBJ_APP`): `getLocale`, `currentLocale`, `isLocale(l)`.
- `DB::…` (D5): a function name starting `DB::` (no helper has it) goes to
  `_database_facade` (the `statics` registry, Database/src/registry.s); `V_OBJECT
  OBJ_DBCONN` objects' methods go to `_database_method` (`CLS_METHOD`). See
  "Database connection (D5)".
- `array_map(callback, array)` (D5): one array, keys kept; callback null → the array.
- `app('translator')` / `trans()` (`OBJ_TRANSLATOR`): `get(key, replace,
  locale)`, `choice(key, number, replace, locale)`, `has(key, locale)`,
  `getLocale`. Handlers in `Translation/Translator`.

Number functions (Lang/Helpers): `floatval`/`doubleval`, `is_float`/`is_double`,
`is_numeric`, `intval`, `round`, `floor`, `ceil`, `fmod`, `fdiv`, `intdiv`,
`abs`, `min`, `max`, `pi`, `sqrt`, `pow`, `exp`, `expm1`, `log`, `log10`,
`log1p`, `sin`, `cos`, `tan`, `asin`, `acos`, `atan`, `atan2`, `sinh`,
`cosh`, `tanh`, `asinh`, `acosh`, `atanh`, `hypot`, `deg2rad`, `rad2deg`
(see [Libm](#libm)), `is_finite`, `is_infinite`, `is_nan`, `number_format`, `sprintf` (`%e %E %f %F %g %G`), `range`,
`array_sum`, `json_encode`/`json_decode` — see [Floats](#floats). Arguments are
coerced like PHP's `int|float` / `float` / `int` parameters (numeric strings
only; anything else is an error).

Functions (Session/src/Bridge/View, Auth): `csrf_token()` (`V_STR`; starts a session if needed),
`csrf_field()` / `method_field(m)` (`V_HTML`, Laravel's markup, `m` not
escaped), `old(key, default)` (`old()` → array of all old input),
`session(key, default)` / `session()`, `auth()`. Session values are strings,
copied into the arena when read.

## Lang/src/Scope.<arch>.s — scope

The scope stack is Lang's (expressions read and write it; View, tinker and
closures use it); `_view_reset` (View) empties it per request.
`_view_vars` is a stack of `VAR_SIZE` entries (name ptr, name len, value slot)
with `_view_var_count` and `_view_frame_base` (first entry of the current frame).

| Function | Signature | Notes |
|---|---|---|
| `_lang_var_find` | `(name_ptr,len) → slot* \| 0` | newest binding of that name, any frame |
| `_lang_var_slot` | `(name_ptr,len) → slot*` | binding in the *current* frame, created (`V_NULL`) if absent; assignments go here, so includes can't clobber their parent's variables |
| `_lang_view_frame_push` | `() → saved` | starts a frame (include, component) |
| `_lang_view_frame_pop` | `(saved)` | drops it |
| `_lang_view_frame_push_isolated` | `() → (saved, saved_iso)` | a frame that sees only shared variables below it (`@each` items, components) |
| `_lang_view_frame_pop_isolated` | `(saved, saved_iso)` | |
| `_lang_view_share_mark` | `()` | the variables bound so far are `View::share()`d (visible in isolated frames); call after binding shared data |
| `_view_with` `_view_with_cstr` `_view_with_uint` `_view_with_collection` `_view_with_row` | unchanged | bind `V_STR`, `V_STR`, `V_INT`, `V_TABLE`, `V_ROW` |
| `_view_with_int` `_view_with_bool` | `(name_cstr, n)` | |
| `_view_with_value` | `(name_cstr, t,a,b)` | |

Rendering rules that match compiled Blade:
- each rendered view's output is `ltrim`med (`_view_response_ltrim_from`);
- a statement directive eats one newline after it (`_view_skip_nl`);
- `{{ e }}` escapes `_core_val_to_str(e)` unless it is `V_HTML`; `{!! e !!}` doesn't;
- `@foreach` keeps a LOOP chain (`_current_loop`), assigns targets with
  `_lang_expr_assign`, binds `$loop` per iteration and restores the parent loop
  (or null) afterwards. Loop variables stay defined after the loop, as in PHP.

## Blade.<arch>.s — directives

Directives are the `directives` registry: each module registers its own
with `DIRECTIVE "name", handler, flags[, "raw-end"]` (`registry.inc`) —
Blade's in `View/src/registry.s`, the others in their bridges
(`Auth/src/Bridge/View`, `Session/src/Bridge/View`, `Translation/src/Bridge/View`). A
record is `DIR_SIZE` (32) bytes: name cstr (lower case: the lookup lowercases
only the template's side), handler, flags, raw-end cstr / else-condition fn
/ 0. One record per name (link order never matters). Flags are the
directive's *kind* in block structure, optionally conditional on arguments:

| kind | meaning | examples |
|---|---|---|
| `DK_OPEN` | opens a block | `@if @unless @isset @env @switch @foreach @forelse @for @while @once`, `@empty(x)` |
| `DK_CLOSE` | closes the innermost block | `@endif @endforeach @endswitch ...` |
| `DK_MID` | divides a block | `@else @elseif @case @default`, bare `@empty` |
| `DK_RAW` | contents are not Blade; skip to the raw-end string | `@verbatim`, `@php` without `(...)` |
| `DK_NONE` | statement | `@break @continue @class @json @include ...` |

`DF_IF_ARGS` / `DF_IF_NOARGS` make the kind apply only with / without `(...)`;
otherwise the alternative kind `(flags >> DF_ALT_SHIFT) & 7` applies
(`@empty(x)` opens, bare `@empty` is a MID; `@php(x)` is a statement).

**Parsing** (`_view_dir_parse(at, end) → entry | 0`, result in `_dir_tok`, `DT_*`):
Blade's rule — the `@` must not follow a word character (`a@b` is text; the
start of a view file counts as a boundary, found via `_view_file_of`), then the
longest `[A-Za-z0-9_]+` name, matched case-insensitively against the table.
Then `[ \t]*` and a balanced, quote-aware `(...)` are the arguments; without
parentheses the whitespace is left as text. Unknown names are text.
`DT_AFTER` is the first byte after the directive.

**Handlers** are `cursor handler(at, end)` with the directive in `_dir_tok`;
they return where rendering continues. A statement directive compiles to
`<?php ... ?>`, which swallows one newline: `_view_tok_next(end)` = `_view_skip_nl(DT_AFTER)`.
`@class`/`@style` compile to `attr="<?php ... ?>"` and don't. `@verbatim`
doesn't either.

**Block structure.** `_view_dir_find_end(ptr, end)` walks forward counting
OPEN/CLOSE depth (skipping `{{-- --}}`, `@@`, and RAW contents) and stops at
the next depth-0 MID or CLOSE; `_view_dir_skip_block` stops only at the CLOSE.

**Conditionals** keep no state: `_view_if_tail(cond, end)` either continues into
the body or scans for the first `@elseif` that holds / `@else` / a
`DF_ELSE_COND` MID whose condition holds / the CLOSE. `DIRECTIVE_ELSE "name",
handler, cond` registers such a MID (`DK_MID|DF_ELSE_COND`, the record's
last quad is `bool cond()`, called with the MID in `_dir_tok`): `@elseauth`
and `@elseguest` are two.
An `@else`/`@elseif` reached while executing means the branch before it ran:
skip to the CLOSE. CLOSE directives of conditionals do nothing (`_view_bd_end`).

**Loops and `@switch`** live on the control stack `_ctl_stack` (`CT_*`
entries, `_ctl_top`). Each `_view_render` call owns the entries from `_ctl_base`
up (saved/restored around it, unwound at its end), so `@break` can't escape an
`@include`. An entry records the body start, `CT_CLOSE` (the directive that
ends one pass: `@endforeach`/`@endfor`/`@endwhile`, the bare `@empty` of a
`@forelse`, `@endswitch`) and `CT_AFTER` (where execution resumes after the
construct, newline already skipped).
- reaching an entry's `CT_CLOSE` (or `@continue`) calls `_view_ctl_advance`: next
  foreach element / for step + condition / while condition → jump back to
  `CT_BODY`, or `_view_ctl_pop_exit` → `CT_AFTER`.
- `@break` = `_view_ctl_pop_exit` of the innermost entry (loop or switch);
  `@continue` inside a switch acts as `@break` (PHP semantics).
- popping a foreach entry also pops its `$loop` (parent or null).
- `@forelse` with nothing to iterate jumps to after its `@empty` (`CT_EMPTY`);
  finishing normally jumps past `@endforelse`.
- `@switch` scans its depth-0 `@case`s in order (loose `==`), falling back to
  `@default`; text before the first `@case` never prints. A `@case`/`@default`
  reached while executing is a fallthrough (`_view_bd_case` does nothing).

**`@once`** is keyed by (FNV hash of the view path, offset in the file).
View files are cached per request in `_view_files` (`_view_load`), so an
included view keeps one address.

**`@json(x)`** mirrors Blade's naive `explode(',')`: without a comma it is
`json_encode(x)` + `JSON_HEX_TAG|APOS|AMP|QUOT` (`_view_json_hex`); with commas the
parts are re-joined into `json_encode(p0, p1, p2|512)` and evaluated.

`DF_IF_COMMA`: the directive has its first kind with a single argument and
the alternative kind when the arguments contain a top-level comma —
`@section('a')` opens a block, `@section('a', 'text')` is a statement (same
for `@push`, `@prepend`).

### The directive API

What a directive handler outside View may use (documented in `view.inc`,
"Directive API"; these are the only View symbols the bridges call):

| Symbol | Signature | Use |
|---|---|---|
| `T_dir_tok` (`DT_*`) | per-thread | the parsed directive: name, `DT_ARGS`/`DT_ALEN`, `DT_AFTER`, `DT_KIND` |
| `_view_dir_args` | `() → ARR* \| 0` | the arguments evaluated as a PHP argument list |
| `_view_arg` / `_view_arg_str` / `_view_arg_arr` | `(ARR*, i) → (t,a,b) / (ptr,len) / ARR* \| 0` | one evaluated argument (null / "" / 0 when missing) |
| `_view_tok_next` | `(end) → cursor` | a statement's continuation: `DT_AFTER` with one newline eaten |
| `_view_if_tail` | `(cond, end) → cursor` | an `@if`-like opener's continuation |
| `_view_bd_else` / `_view_bd_end` | handlers | reuse for `@else`-like MIDs / conditional CLOSEs |
| `_view_cap_begin` / `_view_cap_end` | `(name_ptr, name_len)` / `() → (name_ptr \| 0, name_len, content_ptr, content_len)` | capture the block's output (`@lang` … `@endlang`) |
| `_view_echo_value_e` / `_http_echo` (Http) | `(t,a,b)` / `(ptr, len)` | output, escaped / raw |
| `_lang_var_find` / `_lang_var_slot` (Lang) | | the bookkeeping variables Blade compiles to (`$message`, `$value`) |
| `_core_cm_report` (Core) | `(msg_cstr, name_ptr, name_len)` | "Blade: msg [name]." on stderr |

## Blade.<arch>.s — views, layouts, sections, stacks

**Rendering a view** (`_view_render_file(ptr, len)`, Blade's `View::render()`):
`_render_count++` (Factory::$renderCount), render the file, then — if the
file ran `@extends(expr)` — render the layout (Blade's compiled footer), then
`ltrim` everything this view produced; `_render_count--`. `_view_make(name)` is
the top level: it flushes sections, stacks and `@once` keys first.

- `@extends(expr)` compiles to nothing, so it does *not* eat its newline; it
  only stores its arguments in `_pending_ext` (saved/restored per view).
  Text outside sections in a child view is output, before the layout.
- The footer is `"\n" + render(layout)`. The `"\n"` disappears when the view
  ends in `?>` — when its last directive or echo ends exactly at the end of
  the file. `_view_render` records the end of the last tag it handled in
  `_last_tag_end` (`@extends` excluded).
- The layout is evaluated and rendered after the child, in a new frame (it
  sees the child's variables, including ones the child assigned).

**Output capture** (ob_start/ob_get_clean): `_view_cap_begin(name)` records
`_res_len`; `_view_cap_end()` cuts the bytes written since into an arena string and
truncates the body → `(name_ptr, name_len, content_ptr, content_len)` — four
results (x86: rax, rdx, rcx, r8).

**Sections** (`_sections_arr`, a PHP array name → string):
- `@section('n')` … `@endsection`/`@stop`: `extendSection`: if the section
  exists, the new content replaces the parent placeholder inside the existing
  content; else it is stored. So the child (rendered first) wins and its
  `@parent` gets the layout's content.
- `@section('n', expr)`: `extendSection(n, e(expr))` (Htmlable unescaped).
- `@show`: end + `yieldContent`. `@overwrite`: replace. `@append`: concatenate.
- `@parent`: echoes the placeholder `##parent-placeholder-<name>##` of the
  innermost open capture.
- `yieldContent`: the content with `@@parent` → `@parent` and its own
  placeholder removed. `@yield(n, default)`: the section, else `e(default)`.
- `@hasSection(n)` / `@sectionMissing(n)`: `!empty(trim(yieldContent(n)))`,
  an if-block closed by `@endif`.

**Stacks** (`_pushes_arr`, `_prepends_arr`: name → array(render count → string)):
pushes append to the entry for the current `_render_count`, prepends put new
content first. `@stack(n, default)` prints the prepend entries newest-first,
then the push entries in order; `default` (raw) if neither exists.
`@pushOnce`/`@prependOnce` use the `@once` keys (view file hash + offset of the
occurrence, or an explicit second-argument id); the *closing* directive
decides push vs prepend. `@pushIf(cond, n)` … `@endPushIf`.

**Includes**: arguments are evaluated as one PHP array literal (`_view_dir_args`
builds `"[" args "]"`). `@include(view, data)` / `@includeIf`: new frame,
the data array's string keys bound in it (`_view_include`). `@includeWhen(c, …)`,
`@includeUnless(c, …)`, `@includeFirst([views], data)`. `@each(view, items,
var, empty)`: an *isolated* frame per item with `$key` and `$var`; no items →
the `empty` view (isolated) or `"raw|text"`. A missing view renders nothing.
`@fragment` / `@endfragment` render in place.

## Components.<arch>.s — `<x-…>` tags

Blade compiles component tags *before* everything else; here `_view_render` stops
at every `<` and calls `_view_comp_tag(at, end) → cursor | 0` (0: not a tag, the
`<` is text). The rules mirror `ComponentTagCompiler`, `ManagesComponents`,
`ComponentAttributeBag` and `AnonymousComponent` (all in
`View/tests/blade/oracle/vendor/illuminate/view`).

**Scanning.** `_view_comp_tag_at(at, end) → TK_*` fills `_ctag` (kind, name after
`x-`/`x:`, raw attribute text, first byte after `>`). Opening tag: `<\s*x[-:]`
name `[\w\-:.]*`, then whitespace-separated attributes — `@class(…)`,
`@style(…)`, `{{ $attributes… }}`, `:$var`, `name[=value]` with `"…"`, `'…'`
or bare values — then `>` (`TK_OPEN`, not right after `/ = -`) or `/>`
(`TK_SELF`). `x-slot` / `x-slot:name` opening tags are `TK_SLOT` (a
self-closing slot is not a tag). `</x-slot…>` is `TK_SLOT_CLOSE`,
`</x-name>` `TK_CLOSE`. `_view_comp_find_close(body, end)` pairs nested tags by
depth (opening and slot tags +1, closing tags −1).

**Attributes.** `_view_comp_parse_attrs(ptr, len) → (list, count)` of `AT_*`
records: `AK_STATIC` (`a="…"`; `::a` is the static attribute `:a`),
`AK_BOUND` (`:a="expr"`, `:$a`, `{{ $attributes }}` → `attributes`),
`AK_BOOL` (bare `a` → `true`), `AK_CLASS`/`AK_STYLE` (`@class([…])` →
`Arr::toCssClasses`). Static values have their `{{ }}` (escaped) and
`{!! !!}` echoes evaluated. `_view_cm_build(list, count, params, all_bound)`
evaluates them **in the parent's scope** into two ARRs:
- *data*: camelCase keys (`data-x` → `dataX`), raw values;
- *bag*: original keys; bound values pass through
  `sanitizeComponentAttribute` (strings `e()`d, slots/HtmlString → their HTML).
  A bound `attributes` bag (`{{ $attributes }}` forwarding) is merged under
  ours: `parent->merge(ours, escape: false)`.

Anonymous components put every attribute in both. A class component's
constructor parameters (the registry's list) go to data only, the rest to the
bag only. `x-dynamic-component` takes its `component` attribute as the name
and sanitizes every remaining attribute (they become bound in Blade).

**Rendering** (`_view_comp_component`), in Blade's order:
1. resolve: the `components` registry (class, `BLADE_COMPONENT`), else the anonymous view
   `components.<name>`, `components.<name>.index`, `components.<name>.<last>`;
   neither → `Blade: Unable to locate a class or view for component [name].`
   on stderr, nothing rendered;
2. build data and bag (parent scope);
3. push `{data, slots}` on `_comp_stack` (`startComponent`), render the body
   with `_view_render` and capture it: the trimmed output is the default slot
   (`CSLOT` record: contents, attribute ARR). `<x-slot>` tags met while doing
   so (`_view_comp_slot`) echo one `" "` into the body (from Blade's
   `" @slot(…) "`), render and capture their own contents (trimmed), and
   store an `OBJ_SLOT` in the innermost component's slots ARR. The slot name
   is `slot:<name>` (kebab → camel), else a `name` / `:name` attribute, else
   `slot`; its other attributes form the slot's bag;
4. pop the entry (`renderComponent`), push the data on `_comp_cur`, open an
   isolated frame (`_lang_view_frame_push_isolated`: only shared variables show)
   and bind: anonymous → forwarded parent attributes, then every data entry;
   class → call `view_cstr handler(data ARR)` (it binds its public
   properties; 0 = don't render) and bind `componentName`; then always
   `attributes` (bag), `slot` (default), and each named slot;
5. `_view_render_file` the view (ltrimmed, may `@extends`), pop frame and
   `_comp_cur`.

The newline after an opening tag (start of the body), after `/>` and after a
closing `</x-…>` or `</x-slot>` is eaten (they compile to statements ending
in `?>`). `_last_tag_end` is set to the end of the tag.

**`@props([...])`** (`_view_bd_props`): prop names are the int-keyed values and
string keys, plus their kebab-case. For each bag entry: a prop sets
`$name ??= value` (in the current frame); others stay in the new bag, bound as
`$attributes`. Then string-keyed defaults: `$key ??= default`. Finally any
variable named like a remaining attribute becomes undefined (`V_UNDEF`).

**`@aware([...])`** (`_view_bd_aware`): `name => default` or `name`; the value
is `_view_cm_consume(name)`: the data of the components whose views are rendering
(`_comp_cur`, innermost first), then of those still collecting their bodies
(`_comp_stack`, innermost first), else the default.

**The bag** (`OBJ_ATTRS`, methods in `Helpers`' `h_methods`, handlers here):
`merge(defaults, escape = true)` — defaults are `e()`d (not null/bool/
Htmlable/`prepends()`), `class`, `style` and keys whose default is a
`prepends()` value are joined `implode(' ', array_unique(array_filter([default,
value])))` (styles `;`-finished), others override; result order is
`array_merge(defaults, joined + others)`. `class(list)`/`style(list)` =
`merge([class => toCssClasses(list)])`. `only`, `except`, `whereStartsWith`
(`thatStartWith`), `whereDoesntStartWith`, `has(...)`, `hasAny(...)`,
`get(key, default)`, `first`, `prepends`, `isEmpty`, `isNotEmpty`, `toHtml`,
`all`/`getAttributes`, `$attributes['key']` (`_core_val_index`). String form
(`_view_attrs_to_str`): ` key="value"` for each entry, value `trim`med with `"` →
`\"`; `false`/null skipped; `true` → the key (`""` for `x-data` and
`wire:*`); the whole trimmed. Bags and slots are Htmlable: `{{ }}` and
`_view_echo_value_e` don't escape them (`_view_val_is_htmlable`).

**Slots** (`OBJ_SLOT`): `->attributes` (bag), `isEmpty()`, `isNotEmpty()`,
`toHtml()` (a plain string, so `{{ $slot->toHtml() }}` escapes); string form
= contents.

**Class components** (`app/View/components.s`, `BLADE_COMPONENT "tag",
handler, "param1,param2"` in `ingot.inc`) — e.g.
`app/View/Components/Greeting.<arch>.s`; its PHP twin lives in
`View/tests/blade/oracle/components.php` so the oracle renders the same thing.

## The View bridges — Session, Auth directives

They compile like Blade, and keep their bookkeeping in view variables
(`_lang_var_find` / `_lang_var_slot`), exactly as the PHP Blade generates. Code in
`Session/src/Bridge/View/` and `Auth/src/Bridge/View/`, registered in each bridge's
`registry.s`; a bridge is linked only with both of its modules:

- `@csrf` → `echo csrf_field()`; `@method(m)` → `echo method_field(m)`
  (statements: they eat a newline).
- `@error(field)` (`DK_OPEN`, `_session_bd_error`): if `$errors->has(field)`:
  `if (isset($message)) $__messageOriginal = $message; $message =
  $errors->first(field);` then `_view_if_tail`. `@enderror` (`DK_CLOSE`) runs only
  when reached by executing: `unset($message)` (stores `V_UNDEF`), then `$message
  = $__messageOriginal` if that is set — it is never unset, as in Blade. With
  `@else`, a taken `@error` branch skips the `@enderror` code (Blade compiles
  it inside the `else`).
- `@session(key)` / `@endsession`: the same with `$value` and the array
  `$__sessionPrevious` (push; `array_pop` on end, unset when empty).
- `@auth` / `@guest` (`DK_OPEN`, an optional guard name is ignored), closed by
  `@endauth` / `@endguest` (`_view_bd_end`). `@elseauth` / `@elseguest` are
  `DIRECTIVE_ELSE` records (handler `_auth_bd_else_auth`, condition
  `_auth_else_auth_cond()`, which reads the name in `_dir_tok`); `_view_if_tail` asks the
  condition whether the branch holds.

## Translations

`framework/Translation/src/Translator.<arch>.s` is `Illuminate\Translation\Translator`
with the JSON loader only. Lines are `<LANG_PATH>/<locale>.json` (`LANG_PATH`
defaults to `lang`; `View/tests/blade/run.sh` sets `View/tests/blade/lang`, like the
oracle), decoded with `_core_json_decode(…, assoc = 1)` into a PHP array and cached
per request (up to 4 locales; `_view_reset` runs `HOOK_VIEW_RESET`, which the
Translation/View bridge registers `_translation_lang_reset` for). The
locale is `APP_LOCALE` (`"en"` when unset or empty); `APP_FALLBACK_LOCALE`
(unset = none, as in the oracle) only matters to `choice()`. A locale
containing `/`, `\`, `..` or NUL has no file; invalid JSON is reported on
stderr (`_core_cm_report`) and treated as an empty file (Laravel throws).

| Function | Signature | Notes |
|---|---|---|
| `_translation_lang_reset` | `()` | leaf; per request |
| `_translation_lang_locale` | `() → (ptr, len)` | the current locale |
| `_translation_lang_fallback` | `() → (ptr, len)` | ptr 0 when none |
| `_translation_lang_table` | `(loc_ptr, loc_len) → ARR* \| 0` | the locale's decoded file (cached) |
| `_translation_lang_line` | `(key_ptr, key_len, loc_ptr, loc_len) → (t,a,b)` | the line, `V_UNDEF` when missing or null |
| `_translation_get` | `(key_ptr, key_len, replace_ARR \| 0, loc_ptr \| 0, loc_len) → (ptr, len)` | `Translator::get`: a missing or falsy line gives the key (`$line ?: $key`), then `_translation_replace` |
| `_translation_replace` | `(ptr, len, replace_ARR \| 0) → (ptr, len)` | `makeReplacements`: for each `key => value` the patterns `:` + `Str::ucfirst(key)` → `ucfirst(value)`, `:` + `Str::upper(key)` → `upper(value)`, `:key` → value, later duplicates winning; then `strtr` — at each `:` the longest pattern, no rescanning. Case mapping is ASCII |
| `_translation_select` | `(ptr, len, num_slot*, loc_ptr \| 0, loc_len) → (ptr, len)` | `MessageSelector::choose`: the first `\|`-segment whose `{n}`/`[a,b]` condition (`/^\s*[\{\[]\s*([-?\d\|*,\.*]*)\s*[\}\]]/`) holds, trimmed; else the plural form (conditions stripped, *not* trimmed), the first segment when that form doesn't exist. Comparisons are PHP 8's (`_core_val_compare` against the condition strings), `*` is open-ended |
| `_translation_plural_index` | `(loc_ptr \| 0, loc_len, num_slot*) → idx` | `getPluralIndex`: `abs()` of numeric values; locales in `_translation_plural_rule1` → `n == 1 ? 0 : 1`, `_translation_plural_rule2` → `n == 0 \|\| n == 1 ? 0 : 1`, anything else (incl. no locale) → 0 |

`trans_choice(key, number, replace, locale)` (`_translation_fn_trans_choice`): countable
numbers are counted; the locale is `localeForChoice` — the given/current one if
its file has the key, else the fallback (possibly none, giving plural index 0:
that is why `trans_choice('Missing|Missings', 2)` is `"Missing"`); the line is
`get(key, [], locale)`; `replace['count'] ??= number` (on a copy). `__(null)`
is null, `trans(null)` the translator. `@lang(args)` / `@choice(args)` echo
`get(...)` / `choice(...)` **unescaped**; `@lang` without arguments or with a
first argument starting `[` is Blade's `startTranslation`: `_view_cap_begin`, and
`@endlang` echoes `get(trim(captured), replacements)`. All three are
statements (`_view_tok_next`), `DK_NONE` records of the Translation/View bridge
(`Translation/src/Bridge/View/`).

**`_core_json_decode(ptr, len, assoc) → (t,a,b)`** (`Core/src/Json`): PHP's
`json_decode`: objects → arrays (assoc) or `ARRF_OBJECT` arrays; `null` on any
syntax error (control characters in strings, unpaired surrogates, trailing
input, depth > 512); `\uXXXX` → UTF-8. Integers are `V_INT`; a fraction, an
exponent or an integer beyond int64 is a `V_FLOAT` (`_math_flt_strtod`). UTF-8 is not
validated. Its state is per thread (`T_jd_st`); it is not reentrant within a thread.

## Sessions, CSRF, validation, auth

Not part of the view layer, but what it reads. `framework/Session/include/session.inc`
has the layout.

**Store** (`framework/Session/src/Store.<arch>.s`): `_sessions` is `SESS_MAX`
(256) records of `SESS_SIZE` (4096) bytes: id, CSRF token (40 random
`[A-Za-z0-9]` each, from `_platform_random_bytes`, rejection-sampled), LRU clock, user
id, and a data area of records `[kind u8, age u8, klen u16, vlen u16, key,
value]` (`SK_PUT`, `SK_FLASH`, `SK_ERROR`, `SK_OLD`). Session data never
points into the arena; a write that does not fit (key > 255, value > 2048, or
a full area) is refused. `_sess_cur` (per thread) is the request's session or 0.
Phase T: the table is shared by every thread under `_sess_mutex`; a request
works on its own copy (`T_sess_work`), loaded by `_session_StartSession` and written
back by `_session_finish`, so two concurrent requests of one session are
last-write-wins, as Laravel's default (non-blocking) sessions (see "Threads").

| Function | Signature | Notes |
|---|---|---|
| `_session_reset` | `()` | per request / `view:render` (through `_session_start(mode)`, the `HOOK_REQUEST_START` hook) |
| `_session_StartSession` | `() → 0` | the `ingot_session` cookie's session, if it is in the table: age its flash data (records with age 1 are dropped, the rest get age 1), touch it |
| `_session_ensure` | `() → slot \| 0` | create the session if there is none (cookie queued) |
| `_session_finish` | `()` | `Set-Cookie` if the session is new or its id changed (`HOOK_REQUEST_HANDLED`) |
| `_session_token` | `() → (ptr, len)` | csrf token (ensures a session) |
| `_session_find` | `(kind, kptr, klen, from) → (vptr, vlen, next)` | first record at or after data offset `from` with that kind (`SK_ANY` = put or flash) and key (kptr 0 = any); `next` = offset after it, or -1. The value points into the session |
| `_session_put` | `(kind, kptr, klen, vptr, vlen) → ok` | copies; put/flash replace the key's put/flash value, old replaces, errors append |
| `_session_forget` | `(kind, kptr, klen)` | kptr 0 = every key of that kind |
| `_session_flash_cstr` | `(key_cstr, value_cstr) → ok` | |
| `_session_regenerate` / `_session_invalidate` | `()` | new id + token (keeping / dropping the data and user) |
| `_session_web_middleware` | `() → handled` | `_session_StartSession` + `_session_VerifyCsrfToken`, skipped for `/api`; registered as `MW_WEB` middleware, which the router runs after a route matched |
| `_session_VerifyCsrfToken` | `() → handled` | non-reading methods need `_token` input or `X-CSRF-TOKEN` = the token (`_session_ct_eq`), else `_http_abort(419)` |
| `_session_ct_eq` | `(a, b, len) → bool` | constant time |
| `_session_ct_eq_slice` | `(secret, slen, given, glen) → bool` | time depends on `slen` only |
| `_session_fake` | `()` | `view:render`: a session whose id and token are the oracle's `TEST_CSRF_TOKEN`, seeded from `$BLADE_STATE` |

**Validator** (`framework/Validation/src/Validator.<arch>.s`): `_validation_validate(rules)
→ ok` with `rules` = `.quad field_cstr, rules_cstr, …, 0`; on failure it has
already forgotten the previous errors and old input, flashed the new ones
(`_validation_vd_flash_input`: every query/body field but the password ones) and
answered `303` via `_validation_redirect_back` (same-origin `Referer` path, else the
current path; only `"/"` + printable ASCII, never `//` or `/\`).
`_validation_error(field, msg)` does the same for one message.

**Guard** (`framework/Auth/src/Guard.<arch>.s`): `_auth_attempt(email, len, pw,
len) → id | 0`, `_auth_login(id)` (regenerates), `_auth_logout()`
(invalidates), `_auth_id() → id | 0`, `_auth_user_row() → row | 0`.

**Fixture state.** `View/tests/blade/state/<case>.tsv` (optional) seeds both the
oracle (`View/tests/blade/oracle/session.php`) and `view:render` (`run.sh` sets
`BLADE_STATE`): lines `kind<TAB>key[<TAB>value]`, kind `error`, `old`,
`session`, `flash` or `user` (key = user id).


## Memory (phase M)

One memory manager for the whole process: `framework/Core/src/Chunks.<arch>.s`
(the chunk pool), `Memory.<arch>.s` (the request arena, the fatal-error
bailout), `Heap.<arch>.s` (the persistent heap); layouts in `core/mem.inc`. It
grows on demand and is capped by budgets read from `.env` at boot
(`_core_mem_boot`, after `_dotenv_env_load`):

| `.env` | Default | Meaning |
|---|---|---|
| `MEMORY_LIMIT` | `512M` | everything the pool hands out (arena blocks, heap chunks, large runs, the response buffer); `-1` = unlimited; at least 2M |
| `MEMORY_REQUEST_LIMIT` | `128M` | one request's arena (PHP's per-request `memory_limit`; phase T); `-1` = unlimited; at least 2M. Checked when the arena takes a new block: `ARN_BYTES - ARN_EBYTES + block > limit` → `MEM_E_REQ`, and the fatal message prints this limit. Blocks taken inside `_sqlite_alloc` (it sets `ARN_ENGINE`) are counted in `ARN_EBYTES` and exempt — PHP doesn't count SQLite's memory; MEMORY_LIMIT still bounds them |
| `MEMORY_ITEM_MAX` | `16M` | the largest single allocation (one string / blob / buffer); `0` or `-1` = no cap |
| `DB_CACHE_SIZE` | `-2000` | the default `PRAGMA cache_size`: n ≥ 0 pages, n < 0 = −n KiB; a K/M/G suffix means bytes (`8M` = −8192) |
| `MEMORY_DEBUG` | off | prints `memory: live= peak= arena= heap= warm= madvise= released=` to stderr after each request / command |

Sizes accept K, M, G (powers of 1024), as PHP's `memory_limit`.

**Chunk pool** (`_core_chunk_alloc(bytes) → (ptr, err)`, `_core_chunk_free(ptr, bytes)`,
`_core_mem_stats() → (live, peak, limit, nmadvise, released, warm)`). Runs are
multiples of 64 KiB. At boot the pool reserves `MEMORY_LIMIT` of address
space once (`_platform_sys_mmap` with `MAP_NORESERVE`, at most 64 GiB,
halved down to 16 MiB when refused; with no region every run is its own
mmap). Freed runs go to a warm LIFO list (≤ 4 MiB, kept resident) or to an
address-ordered, coalescing cold list after `_platform_sys_madvise` (`MADV_DONTNEED` on
Linux, `MADV_FREE` on Darwin): memory a big request used returns to the OS.
Run descriptors live in their own mmap'd node array, so a released run is
never touched. Accounting (`MP_LIVE` against `_core_mem_limit`, peak) is exact.
Errors: `MEM_E_LIMIT` (MEMORY_LIMIT), `MEM_E_OS` (mmap refused),
`MEM_E_ITEM` (one request above MEMORY_ITEM_MAX).

**Locking (thread-ready for phase T).** The pool and its counters are shared:
one spinlock word `MP_LOCK` (`ldaxr`/`stxr` acquire, `stlr` release; 0 free,
1 held, 2 reserved for a futex-waiting state), held only for list and
accounting updates — never across a syscall (mmap / madvise happen outside
it). Statistics updated outside the lock use `ldxr`/`stxr` loops. The heap
has its own spinlock `_heap_lock`; lock order heap → pool. The arena is not
locked: it belongs to one thread, reached through the `ARENA_CTX` macro (the
global `_arena` today; TPIDR_EL0 / `%fs` in phase T).

**Request arena** (`_core_arena_alloc(size) → ptr | 0`, `_core_arena_reset()`): the same
contract as before — 16-byte aligned, freed all at once. Fast path: one
add/compare against the current block (`ARN_PTR`/`ARN_END`). Blocks are 1 MiB
chunk runs chained through a 32-byte header; an allocation above 256 KiB gets
a run of its own. `_core_arena_reset` keeps the first block (1 MiB) and returns
the rest to the pool. No caller may assume two allocations are contiguous
(the old 8 MiB arena's `_arena_mem`/`_arena_used` are gone; growing buffers
— the response body, string builders — reallocate and copy). `_core_mem_grow(cap,
need)` gives the next capacity of a doubling buffer without overshooting
MEMORY_ITEM_MAX.

**Fatal errors.** `_core_arena_alloc` returns 0 with `_core_arena_error()` =
`MEM_E_LIMIT`/`MEM_E_ITEM`. Where PHP would die, `_core_mem_fail(size, reason)`
longjmps to the innermost `_core_mem_catch(buf)` (setjmp-like, one shot; buf is
`MEMJMP_SIZE` bytes on the caller's stack; `_core_mem_uncatch()` ends it;
`_core_mem_nothrow_begin/_end` suspends it for code that handles 0 itself, e.g.
the SQL engine). The message is PHP's: `Allowed memory size of <MEMORY_LIMIT>
bytes exhausted (tried to allocate <n> bytes)` (`_core_mem_fatal_message`), where
n is PHP's own rounding of the request (size + 24 rounded up to 4 KiB above
2 MiB − 4 KiB, else a 2 MiB chunk). HTTP: logged as `PHP Fatal error:  …`,
the 500 page is rendered on a fresh arena. `view:render` prints
`\nFatal error: <msg>\n` and exits 255 (PHP discards the buffered output);
tinker logs it and exits 255. In the SQL engine the same conditions are
SQLite errors: one value above MEMORY_ITEM_MAX (SQLite's `SQLITE_LIMIT_LENGTH`
here) is `string or blob too big` (18) — or NULL where SQLite's printf gives
NULL — and running out of MEMORY_LIMIT is `out of memory` (7)
(`_sqlite_throw_nomem`).

**Persistent heap** (`Heap.<arch>.s`): memory that outlives a request (page
cache, schema cache, prepared statements, session tables).

| Function | Signature | Notes |
|---|---|---|
| `_core_heap_alloc` | `(size) → ptr \| 0` | 16-byte aligned, zeroed; size 0 counts as 1; 0 above MEMORY_ITEM_MAX or when the pool refuses |
| `_core_heap_free` | `(ptr)` | 0 is a no-op; a pointer that is not a live block (double free, arena/stack pointer) is ignored and counted in `_core_heap_bad_frees` |
| `_core_heap_stats` | `() → (live_bytes, reserved_bytes, live_blocks)` | live = payload capacity of live blocks; reserved = chunk bytes taken from the pool |

A block is a 16-byte header `[cap, tag]` + `cap` payload bytes (tag
`"HEAP"<<32 | kind`: `0x55` live, `0xF0` free, `0x5A` large). Sizes up to
64 KiB round up to a power of two (13 classes, 16 B … 64 KiB), carved from
1 MiB chunk runs, each class with a LIFO free list; small blocks are never
split or merged. Larger blocks get a dedicated chunk run (size + 16 rounded
to 64 KiB) that goes back to the pool when freed — the heap grows instead
of failing at a fixed pool size.

**Converted to growable** (were fixed BSS caps): the request buffer (64 KiB
headers + Content-Length, reallocated to the full size), the response body
(`_res_buf`/`_res_cap`, chunk run, kept up to 2 MiB between requests), file
reads (`_core_file_read` on the arena, `_core_file_read_heap`/`_core_fd_read_heap` on the
heap; views and lang files read through them), the `.env` buffer (mmap'd to the file
size), `db:sql` stdin (was 1 MiB), the `__btw` / `__sqlfn` harness inputs
(were 4 MiB), `str_repeat` (was 4 MiB). **Still fixed** (small, bounded by
design): response headers 8 KiB and extra headers 2 KiB, `_log_buf` 2 KiB,
Dump's 64 KiB line buffer, Value's 64 KiB scratch, Float formatting buffers,
the Blade/Components/Session/Translator tables, `range()`'s 1M elements
(PHP's own limit).

`anvil __selftest` exercises it (and the
database file syscalls: `_platform_open3`, `_platform_sys_pread`/`_platform_sys_pwrite`/`_platform_sys_fsync`/
`_platform_sys_ftruncate`/`_platform_sys_unlink`, `_platform_fstat_size`, `_platform_fcntl_lock`, `_platform_now_us`; see
the `framework/Platform/*` headers).

## Registries (phase R)

A registry is a linker section that any object file adds fixed-size records
to; code reads it between its start and end at run time. So each module
registers its own commands, hooks, drivers, helpers, methods, classes and
directives, and a table is exactly what got linked. `Core/include/registry.inc` (in every file through `ingot.inc`) holds
the entry macros; `Core/src/Registry.<arch>.s` the lookups;
`Core/src/registry.s` declares each section empty, so its bounds exist even
when nothing registers.

| Target | Section | Bounds |
|---|---|---|
| ELF (linux arm64, x86-64) | `ingot_<name>`, `"aw"`, 8-aligned | `__start_ingot_<name>` / `__stop_ingot_<name>` (GNU ld, for sections whose name is a C identifier) |
| Mach-O (darwin arm64) | `__DATA,__ig_<name>` (section names ≤ 16 chars) | `section$start$__DATA$__ig_<name>` / `section$end$…` (ld64, ld64.lld; quoted in assembly) |

`REGISTRY_SECTION name` (`os.inc`) switches to the section;
`REG_BOUNDS rs, re, name` (`arch.inc`) loads both bounds — arm64
`adrp`/`add` (`@PAGE`/`@PAGEOFF` on Darwin, `:lo12:` on Linux), x86-64
`lea [rip + …]`. The entry macros are arch-neutral data, for the
architecture-neutral files (`<Pkg>/src/registry.s`); they leave the
registry's section current.

Records are 3 quads (`REG_ENTRY` = 24) except `classes` (`CLS_SIZE` 48),
`arrclass` (`AC_SIZE` 56) and `directives` (`DIR_SIZE` 32):

| Registry | Record | Macro | Lookup |
|---|---|---|---|
| `hooks` | `{kind, order, fn}` | `HOOK kind, order, fn` | `_core_hooks_run(kind, arg)`: every `fn(arg)` of the kind, ascending order; `_core_hook_find(kind) → fn \| 0`: the highest order (a slot an app can override) |
| `commands` | `{name_cstr, fn, order}` | `COMMAND "name", fn[, order]`, `COMMAND_SYM name_sym, fn[, order]` | `_core_command_find(name_cstr) → fn \| 0`, the highest order on a duplicate name; `fn(argc, argv) → exit status` |
| `drivers` | `{name_cstr, table, 0}` | `DRIVER "kind.name", table` | `_core_driver_find(name_cstr) → table \| 0` |
| `helpers` | `{name_cstr, fn, order}` | `HELPER "name", fn[, order]` | `_core_helper_find`, `_core_call_function` (Core/src/Dispatch): hash index built at boot |
| `statics` | `{prefix_cstr, fn, order}` | `STATICS "Prefix::", fn[, order]` | `_core_call_function` when no helper has the full name: `fn(rest_ptr, rest_len, argv, argc)` |
| `methods` | `{class, name_cstr, fn}` | `METHOD OBJ_X, "name", fn` | `_core_call_method`: `fn(recv_slot, argv, argc)` |
| `props` | `{class, name_cstr, fn}` | `PROP OBJ_X, "name", fn` | `_core_obj_prop`: `fn(instance)` |
| `classes` | `{id, name, nameof, tostr, method, invoke}` (`CLS_*`) | `OBJ_CLASS OBJ_X[, name_sym][, nameof=][, tostr=][, method=][, invoke=]` | `_core_obj_class(id)`; see "Dispatch and the Lang registries" |
| `arrclass` | `{flag, name, lcname, tostr, method, prop, new}` (`AC_*`) | `ARRAY_CLASS ARRF_X, name_sym, lcname_sym, tostr, method, prop, new` | `_core_arr_class` (Core/src/Registry): the record whose flag the array's `ARR_FLAGS` carry, or 0 — a leaf with its own convention (x86-64: in r11 = ARR*, out rax, clobbers rax r10 r11; arm64: in/out x9, clobbers x9–x12, no frame), so a caller keeps its argument registers and tail-calls `AC_TOSTR` / `AC_PROP` / `AC_METHOD`. Collections registers `ARRF_COLL` (P1-0) |
| `directives` | `{name, handler, flags, rawend \| cond}` (`DIR_*`) | `DIRECTIVE "name", handler, flags[, "raw-end"]`, `DIRECTIVE_ELSE "name", handler, cond` | `_view_dir_parse` (View/Blade) |
| `routes` (app) | `{method, uri, handler, action, name, order}` (`RT_*`, `ROUTE_SIZE` 48) | `ROUTE method, "uri", handler, "action", "name"[, order]`; apps: `Route_get "/uri", Ctrl, action, "name"` (`ingot.inc`) | `_routing_router_match`, `_routing_routes_print`, `_routing_route_count` (Routing); sorted at boot |
| `middleware` | `{fn, order, group}` (`MW_GLOBAL`, `MW_WEB`) | `MIDDLEWARE fn[, order][, group]` | `_http_middleware_run(group)` (Http): the kernel runs `MW_GLOBAL` before routing, the router `MW_WEB` after a match; sorted at boot |
| `components` (app) | `{tag_cstr, handler, params_cstr}` | `COMPONENT "tag", handler, "params"`; apps: `BLADE_COMPONENT` | `_view_cm_registry` (View/Components) |
| `users` (app) | `{table, passwords, order}` | `USER_PROVIDER table, passwords[, order]` | `_auth_users` (Auth/Guard): the highest order, else an empty table |

Lookups are stateless scans of the section (a handful of records each).
Three registries are prepared once by a boot hook, before any thread starts,
and only read after: `helpers` (~120 records looked up on every template
call) gets a hash index; `routes` and `middleware`, walked in order on every
request, are sorted in place by their order key, stably (`_core_reg_sort(start,
end, size, keyoff)`, Core/src/Registry), so the walk is linear. Nothing
depends on link order — records are ranked by their order key, ties by
address, i.e. declaration order within one file (give the records of one
kind in different files distinct orders). `_core_hooks_run` finds the next record
after the previous one in (order, address) on each pass, so a hook may
safely call `_core_hooks_run` itself, and it is thread-safe.

**Hook kinds** (`registry.inc`):

| Kind | Called by | `fn` | Registered |
|---|---|---|---|
| `HOOK_BOOT` | `_foundation_kernel_main`, after `.env` + `_core_mem_boot`, before any command | `fn(0)` | Core -100: `_core_helpers_boot`; Http -90: `_http_middleware_boot`; Routing -90: `_routing_routes_boot`; the app's `SERVICE_PROVIDER`s at 1000 + order |
| `HOOK_REQUEST_START` | the Kernel per request (after the arena and response reset), `view:render`, `tinker`, and before the 500 page after a fatal memory error | `fn(mode)`: `REQ_HTTP`, `REQ_CLI` (`view:render`), `REQ_RECOVER` | View 10: `_view_reset`; Session 20: `_session_start` (`REQ_CLI`: the fixture session; `REQ_RECOVER`: kept); Routing 30: `_routing_router_reset` (not on `REQ_RECOVER`) |
| `HOOK_REQUEST_READY` | the Kernel once the request parsed, before middleware; `view:render` | `fn(0)` | View 10: `_view_share_defaults` (`app_name`, `platform_*`); Session/src/Bridge/View 20: `_session_view_share_errors` (`$errors`); View 1000: `_lang_view_share_mark` |
| `HOOK_REQUEST_HANDLED` | the Kernel after dispatch, before the response is sent (not after a fatal error) | `fn(0)` | Session 10: `_session_finish` |
| `HOOK_DISPATCH` (slot) | the Kernel after the global middleware | `(handled, method_mismatch) fn()` | Routing 0: `_routing_router_handle` — match, `MW_WEB` middleware, controller; none registered → unrouted (static file, 404 / 405) |
| `HOOK_REQUEST_END` | the Kernel after each request, `tinker` at exit | `fn(0)` | Database 10: `_database_request_end` |
| `HOOK_THREAD_EXIT` | a worker about to exit (`thr_worker_entry`); `__mt`'s threads | `fn(ctx)` | Database 10: `_database_on_thread_exit`; Sqlite 20: `_sqlite_t_exit_hook` |
| `HOOK_VIEW_RESET` | `_view_reset` (per request, `view:render`, tinker) | `fn(0)` | Translation/src/Bridge/View 0: `_translation_lang_reset` |
| `HOOK_ERROR_PAGE` (slot) | `_http_abort(status)` | `handled = fn(status, message_cstr)` | View 0: `_view_error_page` — renders `errors.<status>` with `$message` when the view exists; otherwise (or with no View) abort prints `<status> \| <text>` |

**Commands** (`ingot <name>`; `_console_command` → `_core_command_find`, -1 = not
a command — or a command's own "bad arguments" — then the Kernel prints the
usage; no name at all = `serve`): Foundation `serve`; Routing `route:list`;
View `view:render <view>`; Console (`Console/src/registry.s`) `tinker`,
`migrate`, `migrate:fresh|rollback|status`, `db:seed`, `__selftest`; Sqlite
(`Sqlite/src/registry.s`) `db:sql`, `db:dump`, `__sqlfn`, `__btw`,
`__mt`, `__prep`. A build without a package has none of its commands.

**Drivers**: `db.sqlite` → `_database_drv_sqlite` (`Database/src/Bridge/Sqlite/sqlite.s`: Database's
bridge to Sqlite, linked only with both).

## Threads (phase T)

Real threads sharing one address space (Linux: raw `clone`; Darwin:
pthreads). Layouts in `framework/Core/include/core/thread.inc`.

**Thread context.** Every thread — the main thread included, from its first
instruction — owns a context block; `TCTX xN` loads its address and clobbers
nothing else:

| OS | `TCTX xN` | How the context is found |
|---|---|---|
| Linux arm64 | `mrs xN, tpidr_el0` | `_start` points TPIDR_EL0 at the main context; workers get theirs through `clone(CLONE_SETTLS)` |
| Darwin arm64 | `mov xN, sp` + `and xN, xN, #~(TSTACK_REGION-1)` | TPIDR_EL0 is libSystem's, so the context sits at the base of the thread's stack region (aligned to `TSTACK_REGION` = 8 MiB); `_main` switches the main thread onto such a region before anything else; workers are `pthread_create`d on one (`pthread_attr_setstack`) |

**x86-64** (Linux only; `arch/x86_64/arch.inc` defines `ARCH_X86_64`, which
selects the x86 branch of `core/thread.inc`). The fs base is the context block
itself — `_start` sets it with `arch_prctl(ARCH_SET_FS)`, workers get it
through `clone(CLONE_SETTLS)` — and `TC_SELF` (offset 0) holds the block's
own address, so:

| Macro | Expansion | Clobbers |
|---|---|---|
| `TCTX reg` | `mov reg, qword ptr fs:[0]` | reg |
| `TLA reg, T_x` | `mov reg, qword ptr fs:[0]` + `lea reg, [reg + T_x]` | reg |
| `TLDG reg, T_x` | `mov reg, qword ptr fs:[T_x]` | reg |
| `TSTG reg, T_x[, tmp]` | `mov qword ptr fs:[T_x], reg` (`tmp` accepted for arm64 parity, untouched) | nothing |

None touches the flags. Other widths / read-modify-write go straight to
`fs:` (`mov eax, dword ptr fs:[TC_STATE]`, `inc qword ptr fs:[TC_REQS]`,
`cmp qword ptr fs:[T_expr_skip], 0`). Never use `fs:[T_x]` as an address
operand for `lea` (that yields the offset, not the address) — use `TLA`.
The rest of the runtime on x86-64: `Sync.x86_64.s` — the futex mutex is
`lock cmpxchg` 0→1, else `xchg` 2 + `FUTEX_WAIT_PRIVATE`; unlock `xchg` 0
(+ wake when it was 2); `_core_atomic_add` is `lock xadd` (clobbers rax only);
`_core_spin_pause` saves rax/rcx/r11 and the flags around `sched_yield`. Plain
stores are releases (TSO), so `TS_EXITING` / lock releases are plain `mov`s;
the pool's retire CAS is `lock cmpxchg` on `_foundation_thr_live`. `_platform_sig_install` sets
`SA_RESTORER` (mandatory on x86-64) with a restorer that calls
`rt_sigreturn`. `_platform_thread_start` uses raw `clone(flags, newsp, parent_tid,
child_tid, tls)`; the child pops ctx/entry off its new stack (leaving it
16-aligned) and calls `entry(ctx)`, then `exit`.

Region (both OSes): `[context, TC_PAGES][guard page][stack … top)`, one
mmap, committed lazily. Never use `TCTX` with sp outside the thread's own
stack (the code installs no `sigaltstack`).

| Field | Offset | Owner / meaning |
|---|---|---|
| `TC_SELF` | 0 | the context's own address |
| `TC_SQL` | 8 | the SQL engine's per-thread state: 0 at thread start, allocated lazily by the engine, freed at thread exit by `_sqlite_t_exit_hook` (`HOOK_THREAD_EXIT`, see "Registries") |
| `TC_ID` | 16 | small thread id: main thread 0, workers 1, 2, … (reused after a worker exits) |
| 24 … | | the thread runtime's own fields (arena, Blade/view/request state, …): nobody else touches them |

**Sync API** (`framework/Core/src/Sync.arm64.s`; AAPCS: x0–x17 and x30 may be
clobbered, x19–x28 preserved):

| Function | Signature | Notes |
|---|---|---|
| `_core_mutex_lock` | `(m*)` | `m` = 8 bytes, zero-initialised = unlocked. Linux: futex word in the low 32 bits (0 free, 1 held, 2 held + waiters; `FUTEX_WAIT_PRIVATE`/`FUTEX_WAKE_PRIVATE`). Darwin: `os_unfair_lock` in the low 32 bits. Not recursive; unlock from the locking thread |
| `_core_mutex_unlock` | `(m*)` | |
| `_core_sleep_us` | `(us)` | nanosleep |
| `_core_thread_id` | `() → id` | `TC_ID` of the calling thread |
| `_core_cpu_count` | `() → n` | online CPUs (Linux `sched_getaffinity`, Darwin `sysctl hw.ncpu`); 4 when unknown |
| `_core_atomic_add` | `(quad*, delta) → new` | `ldaxr`/`stlxr` loop (no LSE needed) |
| `_core_spin_pause` | `()` | `sched_yield`; preserves every general register and the flags (x30 aside) — the Chunks/Heap spinlocks call it after 64 spins so a preempted owner gets to run |

**Per-thread state.** What used to be mutable BSS / `__data` of the request
path now lives in the context at `TC_V` and above: each module lists its own
in `<Pkg>/include/<pkg>/tvars.inc` (merged per build into `build/<target>/tvars.inc`,
which `core/thread.inc` includes; see MODULES.md "Extension points") with
`TVAR _name, size[, align]`, which defines the offset `T_name` (the old symbol
with a `T` prefix). Access it with `TLA xN, T_name` (address), `TLDG xN,
T_name` (load a quad) and `TSTG xM, T_name, xTmp` (store) — each one `TCTX`
plus one or two instructions. The arena is at `TC_ARENA` (`ARENA_CTX` =
`TCTX` + add), so `_core_mem_catch` buffers and `_core_arena_*` are per thread. A fresh
context is zero; everything is reset per request as before (`_res_status`'s
200 comes from `_http_response_reset`). The audit of every mutable global (which
moved, which stayed shared and how it is locked) is in DB-PROGRESS.md
("Threads (T1): global-state audit").

**Shared state.** Sessions: `_sess_mutex`; a request copies its record into
`T_sess_work` at StartSession and writes it back at `_session_finish` (under
the id it was loaded with, else into a fresh LRU slot) — Laravel's
load/save, last writer wins. Guestbook: `_gb_mutex`; `_GuestbookEntry_all`
returns a snapshot on the arena. `_foundation_requests_served`: `_core_atomic_add`. Log
lines (request log, `PHP Fatal error`, thread debug): `_core_log_mutex`. Chunk
pool / heap: their spinlocks (phase M). Configuration (`.env`, memory
budgets, routes, thread config) is written at boot only.

**The pool** (`framework/Foundation/src/Threads.arm64.s`, `_foundation_threads_config` /
`_foundation_threads_banner` / `_foundation_threads_serve(fd)`; `.env` keys in README):
`MIN_THREADS` (1), `TARGET_THREADS` (online CPUs), `MAX_THREADS` (4 ×
TARGET), `THREADS=n` (all three), `THREAD_IDLE_TIMEOUT` (30 s, or `<n>ms`),
`THREAD_STACK` (Linux only; Darwin's region is fixed at 8 MiB),
`THREAD_DEBUG`. Workers block in `accept()` on the shared listening socket
(Linux: blocking accept with a 250 ms `SO_RCVTIMEO`, the kernel wakes one;
Darwin: `poll` + non-blocking accept, the accepted socket made blocking
again). `_foundation_thr_busy` counts workers inside a request, `_foundation_thr_live` the pool.
The main thread supervises every 10 ms: it unmaps exited workers (Linux:
`TC_TID` cleared by `CLONE_CHILD_CLEARTID`; Darwin: `pthread_join`) and, when
`busy ≥ live`, `live < MAX` and the listening socket is readable, starts one
more. A worker retires itself after `THREAD_IDLE_TIMEOUT` idle while `live >
TARGET`, or after 10× that while `live > MIN` (a CAS on `_foundation_thr_live`, so the
floor holds under races). A retiring worker runs the `HOOK_THREAD_EXIT` hooks with its context (`_core_hooks_run`, "Registries"), returns
its arena and response buffer to the pool, sets `TS_EXITING` and exits.
`MAX_THREADS=1` serves on the main thread (as before phase T). SIGINT /
SIGTERM (workers block both): `_foundation_thr_stop`, `shutdown(SHUT_RD)` on the
listening socket, in-flight requests finish, every worker is reaped, exit 0.
Ids: `TC_ID` 1…MAX, the lowest free one, reused after reaping.

## SQLite storage

`framework/Sqlite/*.<arch>.s` + `framework/Sqlite/include/sqlite.inc` — the
read side of the native SQLite engine (phase D2): the file format exactly as
<https://www.sqlite.org/fileformat2.html> describes it. D3 (SQL engine) and D4
(writes) build on these calls. Layout constants: `PG_*` (pager), `PCE_*`
(cache entry), `CUR_*`/`CL_*` (cursor), `KI_*` (key info), `SCH_*`/`SE_*`
(schema), `BTP_*` (page types), `SQ_*` (result codes), `LOCK_*`.

**Errors.** Calls return an `SQ_*` code (SQLite's primary codes: `SQ_BUSY` 5,
`SQ_NOMEM` 7, `SQ_IOERR` 10, `SQ_CORRUPT` 11, `SQ_CANTOPEN` 14, `SQ_MISUSE` 21,
`SQ_NOTADB` 26; ours: `SQ_UNSUPPORTED` 0x101 — schema format > 4 or a WAL-mode
file, `SQ_UTF16` 0x102). `_sqlite_errstr(code) → cstr` gives SQLite's message
("database disk image is malformed", "file is not a database", "database is
locked", ...). Every offset, size, varint and page number read from the file
is bounds-checked: a damaged file yields `SQ_CORRUPT`, never a crash or a hang
(`tests/db/run.sh` `robust:*` fuzzes every fixture).

### Pager.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_pager_open` | `(path, flags) → (pager, err)` | flags `PGF_READWRITE` (D4) or 0 = `O_RDONLY`. Validates the header under a SHARED lock, then unlocks. A 0-byte file is an empty database (0 pages) |
| `_sqlite_pager_close` | `(pager)` | unlocks, frees the cache, closes; 0 is ignored |
| `_sqlite_pager_begin_read` | `(pager) → err` | SHARED lock, then re-reads the header; when bytes 24..39 (change counter, size, freelist) differ from the cached copy, the page cache and the cached schema are dropped and the header is re-parsed. No-op if a lock is held |
| `_sqlite_pager_end_read` | `(pager)` | releases our lock bytes; the cache stays (re-validated by the next begin) |
| `_sqlite_pager_get` | `(pager, pgno) → (page, err)` | the page's `PG_PSIZE` bytes in the cache (page 1 includes the 100-byte header: its b-tree header is at +100). pgno 0 or > `PG_NPAGES` → `SQ_CORRUPT`. **Valid until the next `_sqlite_pager_get`** (LRU eviction) |
| `_sqlite_errstr` | `(err) → cstr` | |

Header checks (as SQLite's `lockBtree`): magic, page size a power of two in
512..65536 (1 = 65536), read version ≤ 1 (2 = WAL → `SQ_UNSUPPORTED`), usable
size ≥ 480, payload fractions 64/32/32, schema format ≤ 4, encoding 0/1 (2/3 →
`SQ_UTF16`). The database size is the header's (offset 28) when it is nonzero
and the change counter equals version-valid-for (92), else file size / page
size; a header size larger than the file is corrupt. Header fields are kept
decoded in `PG_CHANGE`, `PG_COOKIE`, `PG_SFORMAT`, `PG_ENCODING`,
`PG_FREETRUNK`/`PG_FREECOUNT`, `PG_AUTOVAC` (largest root page; nonzero =
auto_vacuum, so pointer-map pages exist), `PG_INCRVAC`, `PG_USERVER`,
`PG_APPID`, and raw in `PG_HDR`. Reserved bytes per page: `PG_USABLE` =
page size − reserved, used for every in-page bound and payload formula.

**Locks** are SQLite's (`os_unix.c`), on the same bytes, so `sqlite3` and we
interoperate: SHARED = read-lock `PENDING_BYTE` (0x40000000), read-lock the
SHARED range (0x40000002, 510 bytes), unlock PENDING. A writer holding
PENDING/EXCLUSIVE makes `_sqlite_pager_begin_read` return `SQ_BUSY` (phase T: after
the busy handler's wait, up to `PG_BUSYTO`; "SQL engine — threads"). D4 adds RESERVED (0x40000001), PENDING and EXCLUSIVE (write-lock the
SHARED range) in `LOCK_*` order. The lock-byte page (the page holding byte
0x40000000, in files > 1 GiB) is never referenced by a b-tree; D4 must not
allocate it.

**Cache.** Entries (`PCE_*`) and page buffers live in the persistent heap; a
256-bucket hash on pgno plus an LRU list. At most `PG_MAXCACHE` pages
(`_sqlite_pager_cache_budget`: `PRAGMA cache_size` — per connection, `PG_CACHESZ` —
else |header offset 48| when nonzero, else `DB_CACHE_SIZE`; n ≥ 0 pages,
n < 0 −n KiB / page size; never below 16); the least recently used page is
reused when full. `PG_HITS`/`PG_MISSES` count lookups. `PCE_FLAGS` is
reserved for D4's dirty bit. Freelist trunk/leaf pages and pointer-map pages
are never read on the read side (no b-tree points at them).

### Btree.<arch>.s

A cursor is `CUR_SIZE` bytes of caller memory. It stores page numbers and cell
indexes per level (`CUR_STACK`, up to `BT_MAX_DEPTH` = 20), never page
pointers, so eviction cannot leave it dangling.

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_bt_cursor_init` | `(cur, pager, root, kind)` | kind `BT_TABLE`, `BT_INDEX`, or `BT_ANY` (taken from the root page type) |
| `_sqlite_bt_first` | `(cur) → (err, eof)` | the smallest entry |
| `_sqlite_bt_next` | `(cur) → (err, eof)` | in key order; at eof it stays at eof |
| `_sqlite_bt_seek_rowid` | `(cur, rowid) → (err, eof, exact)` | table: first entry with rowid ≥ the key; exact = equal |
| `_sqlite_bt_seek_index` | `(cur, key, nkey, keyinfo) → (err, eof, exact)` | index: first entry whose first nkey fields compare ≥ key (nkey slots), via `_sqlite_rec_compare`; exact = equal prefix |
| `_sqlite_bt_payload` | `(cur) → (ptr, len, err)` | the entry's record. All local: a pointer into the page cache, valid until the next pager/cursor call. With overflow pages: assembled into the request arena |

On an entry the cursor holds `CUR_ROWID` (table), `CUR_PLEN` (payload size),
`CUR_PLOCAL`, `CUR_POFF`, `CUR_POVFL` (first overflow page) and
`CUR_CELLPG`. Payload thresholds, with U = usable size and P = payload size:
table leaves X = U−35, index cells (leaf and interior) X = ⌊(U−12)·64/255⌋−23;
M = ⌊(U−12)·32/255⌋−23; K = M + (P−M) mod (U−4); local = P if P ≤ X, else K
if K ≤ X, else M; then a 4-byte first overflow page, each overflow page = a
4-byte next pointer + U−4 bytes. Index b-trees (indexes and WITHOUT ROWID
tables) yield their interior cells in order too (child i, cell i, child i+1).
Corrupt (as SQLite's `moveToChild`): a page type that does not match the
tree's kind, a non-root page with no cells, page 1 as a child, a page already
on the cursor's path, depth > 20, cell offsets outside
[end of the cell-pointer array, U−4], a cell or local payload running past U,
an overflow chain that ends early. An empty file has an empty sqlite_schema:
a cursor on root 1 of a 0-page database is at eof.

Not yet (D3/D4): `prev`/`last` (DESC scans read forward and reverse), counts,
writes.

### Record.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_varint` | `(ptr, avail) → (value, nbytes)` | 1–9 bytes, big-endian; the 9th byte gives 8 bits. nbytes 0 = does not fit |
| `_sqlite_rec_decode` | `(ptr, len, out, max, copy) → (ncols, err)` | header varints → the first `max` fields as slots in `out`; ncols counts all fields. copy ≠ 0: TEXT/BLOB bytes copied into the request arena (do this for anything that outlives the next pager call), else pointers into `ptr` |
| `_sqlite_rec_compare` | `(ptr, len, key, nkey, keyinfo) → (cmp, err)` | record vs nkey key slots, KEYINFO collation + DESC per column; fewer record fields = equal on those (a prefix) |
| `_sqlite_value_cmp` | `(slot1*, slot2*, coll) → -1/0/1` | SQLite's order: NULL < INTEGER/REAL (exact int/float comparison, like `sqlite3IntFloatCompare`) < TEXT (collation; 0 = BINARY) < BLOB (memcmp, then length) |
| `_sqlite_coll_binary` `_sqlite_coll_nocase` `_sqlite_coll_rtrim` | `(p1,l1,p2,l2) → -1/0/1` | NOCASE folds ASCII A–Z only; RTRIM ignores trailing spaces |
| `_sqlite_copy` | `(dst, src, len) → dst_end` | 16 bytes at a time |

Serial types → values: 0 `V_NULL`; 1–6 (1, 2, 3, 4, 6, 8 bytes,
big-endian two's complement) and 8/9 (constants 0/1) `V_INT`; 7 `V_FLOAT`
(a = the IEEE-754 bits); N ≥ 12 even `V_BLOB` ((N−12)/2 bytes); N ≥ 13 odd
`V_STR` ((N−13)/2 bytes, UTF-8); 10/11 and any field running past the
payload → `SQ_CORRUPT`. Values are the *stored* ones: column affinity (a
REAL column's integral value is stored as an integer), the rowid alias
(an INTEGER PRIMARY KEY is stored as NULL) and defaults for columns added by
ALTER TABLE ADD COLUMN (records with fewer fields) are D3's job.

**KEYINFO** (caller memory): quad `KI_N`, then per column 16 bytes
`[collation fn | 0 = BINARY, flags (KIF_DESC)]`; fields past `KI_N` compare
BINARY ascending (the trailing rowid of an index on a rowid table). D3 builds
it from the parsed CREATE INDEX / PRIMARY KEY (a column's declared collation
is the default for an index column without COLLATE).

### Schema.<arch>.s

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_schema_get` | `(pager) → (schema, err)` | cached in `PG_SCHEMA`; loaded on first use; dropped with the page cache when the file changes |
| `_sqlite_schema_load` | `(pager) → (schema, err)` | always reads sqlite_schema (the table b-tree on page 1); the caller owns the result |
| `_sqlite_schema_free` | `(schema)` | |
| `_sqlite_schema_find` | `(schema, ptr, len) → entry* \| 0` | by name, ASCII case-insensitive |

`SCH_COUNT` entries of `SE_SIZE` at `SCH_ENTRIES`, in sqlite_schema rowid
order: `SE_TYPE`/`SE_NAME`/`SE_TBL` (ptr, len; NUL-terminated copies in the
persistent heap), `SE_ROOT`, `SE_SQL` (0 for NULL, e.g. automatic indexes),
`SE_ROWID`, `SE_KIND` (`SEK_TABLE`/`INDEX`/`VIEW`/`TRIGGER`), `SE_FLAGS`
(`SEF_WITHOUT_ROWID`: the table's root page is an index b-tree). A WITHOUT
ROWID table's primary-key index has no sqlite_schema row of its own; its
records are the key columns (in PRIMARY KEY order) followed by the remaining
columns. Index records on a rowid table are the indexed columns + the rowid;
on a WITHOUT ROWID table, + the primary-key columns not already indexed.
Parsing the CREATE statements is D3's.

### Dump.<arch>.s — `anvil db:dump [--all] [--check] [--reread] <file>`

The storage oracle hook (hidden): one JSON line per b-tree entry in
sqlite_schema order; see the file header and `tests/db/oracle/run.php` (mode
`dump`, which produces the same lines through PDO: tables `ORDER BY rowid`,
WITHOUT ROWID tables and indexes ordered by every record column of `PRAGMA
index_xinfo` with its collation and DESC flag — exactly the b-tree order).
`--check` re-finds every entry with the seek calls on a second cursor;
`--reread` dumps twice from one pager, waiting for a line on stdin in
between (`robust:reread` changes the file with `sqlite3` meanwhile: the
change-counter check must drop the page and schema caches).

### SQLite storage — write API (D4)

`Pager`, `Journal`, `BtreeWrite`, `Record` (`_sqlite_rec_encode`) `.<arch>.s`. The
SQL layer (DML / DDL / transactions) builds only on these calls. Same error
convention: an `SQ_*` code (`_sqlite_errstr` has the text). New codes:
`SQ_FULL` 13 "database or disk is full", `SQ_READONLY` 8 "attempt to write a
readonly database" (pager opened without `PGF_READWRITE`), `SQ_AUTOVAC`
0x103 "writing auto_vacuum databases is not supported" (see below).

**Opening.** `_sqlite_pager_open(path, PGF_READWRITE | PGF_CREATE)` creates a
missing file (0 bytes, mode 0644 — an empty database, as SQLite). The first
write transaction on an empty database creates page 1 exactly as SQLite
3.45 does (page size `PG_PSIZE`: 4096 unless `_sqlite_pager_set_page_size` ran
first; auto_vacuum NONE; legacy read/write versions 1/1; fractions
64/32/32). Schema format 4 and UTF-8 are written by the first
`_sqlite_pager_bump_schema_cookie` (= SQLite's first CREATE).

**Transactions (rollback journal, DELETE mode, SQLite-compatible).**

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_pager_begin_write` | `(pager) → err` | SHARED (via `_sqlite_pager_begin_read`, which also rolls back a hot journal) when no lock is held, then RESERVED. `SQ_BUSY` when another connection (thread or process) holds RESERVED or higher, after the busy handler's wait (phase T: up to `PG_BUSYTO`); `SQ_READONLY`; `SQ_AUTOVAC`. Inside a write transaction already: no-op `SQ_OK` (`PG_TXN` = 1) |
| `_sqlite_pager_write` | `(pager, pgno) → (page, err)` | **must be called before modifying a page.** Journals the original (first time in the transaction, pgno ≤ size at begin) and records the savepoint copy. The page is then dirty and pinned: **the pointer stays valid until commit / rollback / a savepoint rollback** (unlike `_sqlite_pager_get`) |
| `_sqlite_pager_alloc_page` | `(pager) → (pgno, page, err)` | a free-list page (the last leaf of the first trunk, else the trunk), else a new page at the end (never the lock-byte page). Zero-filled, already writable |
| `_sqlite_pager_free_page` | `(pager, pgno) → err` | onto the free list (leaf of the first trunk while it has room, else a new trunk); its content is not touched |
| `_sqlite_pager_commit` | `(pager) → err` | change counter +1 (header 24, version-valid-for 92 = it, 96 = 3045002), page count (28); journal fsync → nRec → fsync; EXCLUSIVE lock (`SQ_BUSY` if readers remain: the transaction stays open, retry or roll back); pages written; db fsync; journal unlinked. Ends with **no lock held**. No dirty page: only unlocks |
| `_sqlite_pager_rollback` | `(pager) → err` | drops every dirty page (the file was never touched before commit), deletes the journal, restores the header fields; ends with no lock. No transaction: no-op |
| `_sqlite_pager_savepoint_open` | `(pager) → (level, err)` | level = number of savepoints open before (0 = outermost) |
| `_sqlite_pager_savepoint_release` | `(pager, level) → err` | closes `level` and every newer one (their changes stay in the transaction) |
| `_sqlite_pager_savepoint_rollback` | `(pager, level) → err` | pages, database size, free list and header fields back to when `level` was opened; `level` stays open, newer ones are closed (SQLite's ROLLBACK TO) |
| `_sqlite_pager_bump_schema_cookie` | `(pager) → err` | header 40 += 1 (SQLite's `sqlite3ChangeCookie`; once per schema-changing statement); format 4 + UTF-8 when still 0; the cached schema is detached (`_sqlite_schema_get` reloads from the — dirty — sqlite_schema; the old SCHEMA* stays valid until the next bump / commit / rollback) |
| `_sqlite_pager_set_meta` | `(pager, off, value) → err` | a 4-byte header field inside a write transaction: 60 user_version, 68 application_id (updates `PG_USERVER` / `PG_APPID`) |
| `_sqlite_pager_set_page_size` | `(pager, size) → err` | only while the database has 0 pages and no transaction is open; otherwise ignored (as SQLite) |

- `_sqlite_pager_end_read` is a **no-op inside a write transaction** (statements
  keep calling begin/end_read as before; the write lock outlives them).
- **Statement rollback** (a constraint failing in the middle of a
  multi-row statement): open a savepoint when the statement starts,
  release it when it ends, roll back to it (then release it) when it fails.
  `SAVEPOINT x` / `RELEASE x` / `ROLLBACK TO x` map onto the same calls (the
  name stack is the SQL layer's). A transaction that is open only because
  of `SAVEPOINT` commits on the outermost RELEASE: that is the SQL layer's
  call to `_sqlite_pager_commit`.
- **Hot journals**: `_sqlite_pager_begin_read` sees `<db>-journal`, takes RESERVED
  (busy → another process is writing: not hot) then EXCLUSIVE, plays it
  back exactly as SQLite (header, checksums, nRec 0 = nothing, truncate to
  the original size), fsyncs and deletes it. `sqlite3` rolls back ours.
- **Cache spill (phase M)**: when the cache is full of dirty pages,
  `_sqlite_pager_get` calls `_sqlite_pager_spill`, as SQLite's pagerStress: dirty pages
  that the current b-tree operation has not used (`PCE_EPOCH` ≠ `PG_EPOCH`;
  `bw_init` bumps the epoch, `_sqlite_pager_get` stamps it; page 1 stays) are
  written to the database file after EXCLUSIVE, a journal fsync, nRec (all
  records so far) at offset 8 and a second fsync — then they are clean and
  evicted first. Readers present (BUSY) or nothing eligible: the cache grows
  instead. A page is journaled once per transaction (`PG_JBITS`, not the
  cache flag); rollback after a spill plays the journal back (the EXCLUSIVE
  path), a savepoint rollback re-loads evicted pages through `_sqlite_pager_write`,
  commit truncates to the final size. Crash point `after-spill`
  (`DB_FAULT`). Savepoint page copies stay in the heap (no sub-journal),
  bounded by MEMORY_LIMIT.
- **auto_vacuum**: `_sqlite_pager_begin_write` refuses an auto_vacuum database
  (`PG_AUTOVAC` ≠ 0) with `SQ_AUTOVAC`; reads are unaffected. Fixtures that
  are written to say `PRAGMA auto_vacuum = NONE`. `PRAGMA auto_vacuum = x`
  and `VACUUM` are not provided by the storage layer.
- **Fault injection**: `DB_FAULT=<point>` (read at begin_write) makes
  `_sqlite_pager_commit` `_exit(77)` at `after-journal-write`, `after-journal-sync`,
  `mid-db-write`, `before-journal-delete` or `after-commit` (the crash
  oracle, `tests/db/run.sh crash:*`).

**B-tree writes.** Other cursors on a tree that is modified become stale
(SQLite saves and restores them; we do not): the SQL layer must collect the
rowids / keys to change first (or materialize the SELECT), then modify, and
re-seek any cursor it keeps. Trees stay valid for SQLite's
`PRAGMA integrity_check` (balanced, no empty non-root page, free list and
overflow chains exact); page layouts are not byte-identical to SQLite's.

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_bt_insert` | `(cur, rowid, data, len) → err` | table tree: inserts the record under rowid; an existing rowid is **replaced** (its overflow pages freed). Afterwards the cursor is on the new entry |
| `_sqlite_bt_insert_index` | `(cur, rec, len, nkey, keyinfo) → err` | index / WITHOUT ROWID tree: inserts the record in KEYINFO order; an entry whose first `nkey` fields compare equal is replaced (`nkey` 0 = all fields: index on a rowid table, its rowid included; a WITHOUT ROWID table passes its PRIMARY KEY column count). Afterwards the cursor is on the new entry |
| `_sqlite_bt_delete` | `(cur, keyinfo) → err` | deletes the entry the cursor is on (`CUR_STATE` 1), frees its overflow pages, rebalances. Afterwards the cursor is **on the following entry** (`CUR_STATE` 1: read it as is, do not `_sqlite_bt_next` first) or at eof (`CUR_STATE` 0). keyinfo: the tree's, for index trees (ignored for tables) |
| `_sqlite_bt_last` | `(cur) → (err, eof)` | the largest entry |
| `_sqlite_bt_new_rowid` | `(cur) → (rowid, err)` | max rowid + 1 (1 for an empty table); at 2⁶³−1 random free rowids as SQLite, `SQ_FULL` when none is found. AUTOINCREMENT (sqlite_sequence) is the SQL layer's |
| `_sqlite_bt_create_table` | `(pager, kind) → (root, err)` | a new empty tree, `BT_TABLE` or `BT_INDEX` (indexes and WITHOUT ROWID tables) |
| `_sqlite_bt_drop_table` | `(pager, root) → err` | frees every page of the tree (overflow pages included). Root 1: `SQ_MISUSE` |
| `_sqlite_bt_clear_table` | `(pager, root) → (count, err)` | frees every page but the root, which becomes an empty leaf of the same kind; count = entries removed (`DELETE FROM t` without WHERE) |

**Record encoding.**

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_rec_encode` | `(slots, n, flags) → (ptr, len)` | n slots → a record in the request arena (ptr 0 = `SQ_NOMEM`). NULL / V_UNDEF → 0; V_INT / V_BOOL → the smallest of serial types 1–6, or 8 / 9 for 0 / 1 with `REC_FMT4` (pass it when `PG_SFORMAT` ≥ 4, i.e. always for databases we create); V_FLOAT → 7 (8 bytes, even when integral: converting an integral REAL in a REAL column to an integer, as SQLite's OP_MakeRecord, is affinity — the SQL layer's); V_STR / V_HTML / V_JSON → TEXT; V_BLOB → BLOB |

REQUEST (D4b): `_sqlite_pager_rollback` and `_sqlite_pager_savepoint_rollback` should drop the cached
schema (`PG_SCHEMA`, as `_sqlite_pager_bump_schema_cookie` does) whenever the schema cookie they
restore differs from the current one (a failed / rolled-back CREATE, DROP or ALTER), so the
next `_sqlite_schema_get` reloads sqlite_schema.
DONE (storage): both already do this. `_sqlite_pager_bump_schema_cookie` increments the cookie
on every call (not once per transaction) and detaches the cached schema, and both rollbacks
compare the restored cookie with the current one and detach on a difference, so a rolled-back
DDL inside a savepoint is seen. A detached schema stays readable (as `PG_SCHEMA_OLD`) until
the next detach, in case a caller still holds the pointer.

Header fields the SQL layer reads directly: `PG_NPAGES` (page_count),
`PG_FREECOUNT` (freelist_count), `PG_COOKIE` (schema_version), `PG_USERVER`,
`PG_APPID`, `PG_SFORMAT`, `PG_PSIZE` — all current inside a transaction.

## SQL engine

`framework/Sqlite/{Mem,Lexer,Parser,Resolve,Plan,Exec,Window,Eval,Pragma,Api}.<arch>.s`
+ `framework/Sqlite/include/sql.inc` (every layout below)
(phase D3, read side) on top of "SQLite storage", plus the SQL function
library `framework/Sqlite/src/Func*.<arch>.s` + the shared table
`framework/Sqlite/src/functions.s`. Target dialect and messages: the
SQLite that PHP's PDO links (`SELECT sqlite_version()` = **3.45.2**), checked
by `tests/db/oracle/run.php sql`.

### Values at runtime

SQL values are the engine's `(t,a,b)` triples / 24-byte slots: `V_NULL`,
`V_INT` (int64), `V_FLOAT` (a = IEEE bits), `V_STR` (TEXT, UTF-8, ptr/len),
`V_BLOB` (ptr/len), and inside the engine `V_JSON` (= `V_STR | VF_JSON`,
`sqlite.inc`): TEXT carrying SQLite's JSON subtype — see "JSON subtype" in
the function library notes. Nothing else ever reaches a function or the
result; `_sqlite_eval` and `_sqlite_column` never return `V_JSON`.
Memory for results comes from the request arena (`_core_arena_alloc`); a returned
`V_STR`/`V_BLOB` may point into the arguments (they outlive the call).

### Function library contract (`functions.s`, `Func*.<arch>.s`)

Table (macros in `sqlite.inc`), entries `SF_SIZE` = 56 bytes:

```
SQL_FUNCTIONS_BEGIN
SQL_FUNCTION "abs", 1, SFF_DET, _sqlite_f_abs
SQL_FUNCTION "count", -1, SFF_AGG|SFF_WINDOW, 0, _sqlite_f_count_step, _sqlite_f_count_final, 8
SQL_FUNCTIONS_END                       (defines the global _sqlite_functions)
SQL_TVFS_BEGIN
SQL_TVF "json_each", 1, 2, _sqlite_tvf_json_each, "key,value,type,atom,id,parent,fullkey,path"
SQL_TVFS_END                            (defines the global _sqlite_tvfs)
```

- `SF_NAME` lower-case cstr, `SF_NARGS` (-1 = any count), `SF_FLAGS`
  (`SFF_DET` deterministic, `SFF_AGG` aggregate, `SFF_WINDOW` the aggregate
  may also be used with OVER, `SFF_COLL` the call's collation matters —
  min/max, `SFF_SUBTYPE` reads its arguments' subtypes — gets `V_JSON`
  arguments, `SFF_PASS` may return an argument as is — the subtype goes
  along; see "JSON subtype"), `SF_FUNC` scalar handler, `SF_STEP`/`SF_FINAL` aggregate hooks,
  `SF_STATE` bytes of per-group state. Several entries may share a name with
  different arities (scalar `max(a,b,…)` = nargs -1 vs aggregate `max(x)` =
  nargs 1). Lookup (`_sqlite_func_find(ptr,len,argc)`) is ASCII
  case-insensitive; an exact arity wins over -1. A name that exists with no
  matching arity → "wrong number of arguments to function NAME()"; no name →
  "no such function: NAME" (the resolver raises both, with the name as
  written).
- **Scalar**: `(t,a,b) handler(argv, argc, ctx)` — argv = `argc` slots
  (already evaluated; never V_UNDEF). Return the value. Errors:
  `_sqlite_error(ctx, msg_cstr)` (the message must outlive the statement: a
  constant or arena text), then return anything (it is ignored).
- **Aggregate**: `x0 step(state, argv, argc, ctx)`, `(t,a,b) final(state, ctx)`.
  `state` = `SF_STATE` zeroed bytes per group (per frame for windows: the
  executor recomputes a window aggregate from a fresh state per frame, so no
  inverse hook is needed). `final` is called exactly once per state; for an
  empty group it is called without any step (count → 0, sum → NULL,
  total → 0.0, ...). `step` returns x0 = 1 when the current row became the
  group's selected row (min/max: a new extreme, for SQLite's bare-column rule),
  else 0. DISTINCT, FILTER (WHERE …) and `ORDER BY` inside the call are
  handled by the executor (it feeds `step` the right rows in the right order).
- **Window-only built-ins** (`row_number rank dense_rank percent_rank
  cume_dist ntile lag lead first_value last_value nth_value`) are implemented
  in the executor (Exec) and are **not** table entries.
- **Operators** handled by the evaluator, not the table: arithmetic,
  comparison, `||`, `LIKE`/`GLOB` (+ `ESCAPE`), `IS`, `IN`, `BETWEEN`, `CASE`,
  `CAST`, `COLLATE`. The function forms `like(p,s[,e])` and `glob(p,s)` are
  Mem's exported handlers `_sqlite_f_like` / `_sqlite_f_glob` — the library's table
  lists them (`SQL_FUNCTION "like", 2, SFF_DET, _sqlite_f_like`, `"like", 3`,
  `"glob", 2`). `a -> b` and `a ->> b` are parsed as calls of the functions
  named `->` and `->>` (2 args): the library registers them with the JSON1
  functions. `REGEXP` / `MATCH` call functions `regexp(y,x)` / `match(y,x)`
  (absent in PDO's SQLite → "no such function: REGEXP").
- **Table-valued functions** (`SQL_TVF name, minargs, maxargs, handler,
  "col,col,…"`): `(rowset) handler(argv, argc, ctx)` returns a ROWSET (below)
  whose rows have exactly the listed columns (0 + `_sqlite_error` on failure).
  `pragma_*` TVFs are built into the engine (Pragma), not table entries.
- **ctx** (`CTX_*` in `sqlite.inc`): `CTX_ERR` (message cstr, 0 = none),
  `CTX_COLL` (the call's collation fn, 0 = BINARY; set for every call),
  `CTX_DB` (DB*), `CTX_NOW` (the statement's time in unix µs, read through
  `_sqlite_now(ctx)`: taken once per statement, so `'now'` is stable inside it).

### Helpers the library may call (Mem.<arch>.s owns them)

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_error` | `(ctx, msg_cstr)` | first error wins |
| `_sqlite_now` | `(ctx) → unix µs` | |
| `_sqlite_cmp` | `(slot*, slot*, coll) → -1/0/1` | = `_sqlite_value_cmp` (SQLite's cross-type order, coll 0 = BINARY); `V_JSON` compares as `V_STR` |
| `_sqlite_coll_find` | `(ptr, len) → coll fn \| 0` | BINARY (returns `_sqlite_coll_binary`), NOCASE, RTRIM, case-insensitive; 0 = unknown |
| `_sqlite_to_text` | `(t,a,b) → (t,a,b)` | NULL stays NULL; INT decimal; REAL as SQLite prints it; BLOB → V_STR same bytes |
| `_sqlite_flt_text` | `(bits) → (ptr, len)` | SQLite 3.45's REAL → TEXT: `%!.15g` (`0.1+0.2` → `0.3`, `1e15` → `1.0e+15`, `100.0` → `100.0`, `Inf`/`-Inf`, NaN → NULL is the caller's job) |
| `_sqlite_int` | `(t,a,b) → int64` | `sqlite3_value_int64`: REAL truncates (saturating), TEXT/BLOB = the leading integer prefix (`'12.9x'` → 12, `'1e3'` → 1), NULL → 0 |
| `_sqlite_real` | `(t,a,b) → bits` | `sqlite3_value_double`: TEXT/BLOB = the longest numeric prefix (`'1e3x'` → 1000.0), NULL → 0.0 |
| `_sqlite_num` | `(t,a,b) → (t,a,b)` | the operand of arithmetic: NULL stays NULL; INT/REAL as is; TEXT/BLOB → INT if the numeric prefix is an integer that fits, else REAL (`'12abc'` → 12, `'1.5x'` → 1.5, `'x'` → 0) |
| `_sqlite_cast` | `(t,a,b, aff) → (t,a,b)` | `CAST(x AS <aff>)`: `AFF_BLOB` `AFF_TEXT` `AFF_NUMERIC` `AFF_INTEGER` `AFF_REAL` |
| `_sqlite_affinity` | `(t,a,b, aff) → (t,a,b)` | column affinity (only lossless conversions; TEXT that looks numeric → INT/REAL under NUMERIC/INTEGER/REAL) |
| `_sqlite_is_true` | `(t,a,b) → 0/1/-1` | WHERE truth: NULL → -1, numbers ≠ 0, TEXT/BLOB by `_sqlite_real` ≠ 0 |
| `_sqlite_rs_new` | `(ncol) → ROWSET*` | |
| `_sqlite_rs_push` | `(rs) → slots*` | appends a row of `ncol` NULL slots and returns it |

### The function library (`Func*.<arch>.s`, D3 part B)

SQLite 3.45.2's built-in SQL functions, ported routine by routine from the
amalgamation (each handler's comment names the C function it mirrors).

| File | Functions |
|---|---|
| `FuncCore` | `abs char coalesce ifnull iif likelihood likely unlikely concat concat_ws hex unhex instr length octet_length lower upper ltrim rtrim trim max min` (scalar, ≥ 2 args) `nullif random randomblob zeroblob replace round sign substr substring typeof sqlite_version unicode changes total_changes last_insert_rowid` (+ the table lists Mem's `like`/`glob`) |
| `FuncPrintf` | `printf format quote` — the whole `sqlite3_str_vappendf` engine (all conversions and flags, `%q %Q %w`, `%!`, `,`), plus the long-double float code below |
| `FuncAgg` | `count sum total avg min max group_concat string_agg` (Kahan-Babuska-Neumaier sums, "integer overflow") |
| `FuncDate` | `date time datetime julianday unixepoch strftime timediff current_date current_time current_timestamp` — date.c: every input form, all modifiers (`auto julianday unixepoch localtime utc subsec weekday start of …`, ±NNN units, ±HH:MM, ±YYYY-MM-DD), all strftime specifiers |
| `FuncMath` | `ceil ceiling floor trunc ln log log10 log2 exp pow power mod acos asin atan atan2 cos sin tan cosh sinh tanh acosh asinh atanh sqrt radians degrees pi` |
| `FuncJson` | `json json_array json_array_length json_error_position json_extract -> ->> json_insert json_replace json_set json_remove json_object json_patch json_quote json_type json_valid` + aggregates `json_group_array json_group_object` + TVFs `json_each json_tree` (json.c's JSONB design; no `jsonb_*`, no parse cache) |
| `FuncTest` | hidden `anvil __sqlfn <file>`: calls handlers straight from the table (scratch oracle harness; not a user command) |

Shared helpers (exported; the engine may use them too):

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_u_atof` | `(ptr, len) → (bits, rc)` | `sqlite3AtoF` exactly, including its x87 long-double arithmetic (the oracle's build): rc = 1 integer / 2 has `.` / 3 has exponent when the whole text is a number, -1 a valid prefix only, 0 none |
| `_sqlite_u_flt_text` | `(bits) → (ptr, len)` | REAL → TEXT, `%!.15g` through `sqlite3FpDecode`'s long-double path (exact; `_sqlite_flt_text` goes through `_math_flt_dtoa`) |
| `_sqlite_u_flt_fmt` | `(bits, prec, flags, width) → (ptr, len)` | one `%f/%e/%g` conversion; flags bit0 `!`, bit1 `0`, bit2 `#`, bit3 `-`, conversion char in bits 24–31 |
| `_sqlite_u_numeric` | `(slot*) → (t,a,b)` | `sqlite3_value_numeric_type`: TEXT that is a number → INT/REAL (`'3.0'` stays REAL) |
| `_sqlite_u_value_double` | `(slot*) → bits` | `sqlite3_value_double` via `_sqlite_u_atof` |
| `_sqlite_u_text` | `(slot*) → (ptr, len, isnull)` | `sqlite3_value_text` (INT/REAL rendered, BLOB bytes) |
| `_sqlite_u_alloc` | `(n, ctx) → ptr` | n+1 arena bytes; on failure 0 with "string or blob too big" (code 18) / "out of memory" (7) set |
| `_sqlite_u_slot_copy` | `(dst, src)` | slot copy, TEXT/BLOB bytes duplicated into the arena |

Notes:

- **Math**: the transcendental functions call Math/src/Libm's `_math_<fn>`
  (musl's algorithms, bit-exact with the oracle's static-musl PHP); ceil,
  floor, trunc, sqrt, fmod (`mod`, musl's exact integer algorithm), radians
  and degrees are done in FuncMath. A NaN result is NULL.
- **Dates**: `'now'` is `CTX_NOW` (one reading per statement). There is no
  timezone database: `localtime` and `utc` treat local time as UTC.
- **Determinism**: date/time functions are registered without `SFF_DET`
  (`'now'`); `random`, `randomblob`, `changes` & co. likewise.
- **likelihood**: SQLite checks at prepare time that the 2nd argument is a
  REAL literal; the handler checks the value at run time (a V_FLOAT in
  [0, 1]), so `likelihood(x, 0.5+0)` is accepted here and an error there.
- **JSON subtype** (`sqlite3_result_subtype` 'J', what makes
  `json_array(json('[1]'))` nest instead of quote): the type word carries it —
  `V_JSON` = `V_STR | VF_JSON` (`sqlite.inc`). FuncJson returns `V_JSON` where
  json.c sets the subtype (json, json_array/object/quote/set/insert/replace/
  remove/patch, json_extract / `->` of an array or object or of several
  paths, the group aggregates, json_each/json_tree `value` of an array or
  object). Where it travels (all checked against the oracle,
  `Sqlite/tests/sql/fn-json-subtype.sql`):
  - `_sqlite_eval` never returns it; `_sqlite_eval_st` (Eval) does, for function
    results, CASE results, `COLLATE`, `CAST(… AS TEXT)`, aggregate / window
    values, scalar subqueries and columns of rows that hold it. Everything
    else (operators, comparisons, `||`, LIKE, IN, WHERE, keys, storage,
    `_sqlite_column`) gets plain values.
  - Function arguments are evaluated with `_sqlite_eval_st`. `SFF_SUBTYPE`
    functions (json_array, json_object, json_quote, json_insert/replace/set,
    json_group_array/object — json.c's SQLITE_SUBTYPE readers) get `V_JSON`
    as is; every other function gets `V_STR`. `SFF_PASS` scalars (coalesce,
    ifnull, iif, nullif, min, max, likely, unlikely, likelihood: they return
    `sqlite3_result_value(argv[i])`) re-tag a `V_STR` result whose (ptr, len)
    is a `V_JSON` argument's.
  - Aggregates (`_sqlite_agg_step`): `SFF_SUBTYPE` ones get `V_JSON` arguments,
    also as window functions (SQLite's bExprArgs); `SFF_PASS` min/max only
    outside OVER (FuncAgg compares through `_sqlite_cmp`, keeps the pick's
    subtype). Buffered `ORDER BY` / `DISTINCT` arguments keep it.
  - Rows: a scalar subquery's result keeps it unless the subquery has ORDER
    BY or a compound operator other than UNION ALL (`SLF_ST_ALL`,
    `_sqlite_mark_st`); a FROM subquery / view / CTE keeps it for bare-column
    results only (SQLite flattens those), and not with ORDER BY, DISTINCT,
    aggregates, windows or a non-ALL compound (`SLF_ST_COL`). GROUP BY and
    window stage rows drop it (SQLite's sorter / ephemeral table); the
    aggregate-without-GROUP-BY row keeps it. Sorting, DISTINCT and compound
    comparisons go through `_sqlite_cmp`.
  - Differences: `WITH c AS MATERIALIZED (…)` keeps bare columns (the parser
    does not record the hint); a scalar subquery with an ORDER BY that
    SQLite satisfies from an index (no sorter) drops it here.
  json_each/json_tree have no hidden `json`/`root` columns.
- **Large results** (phase M) are bounded by MEMORY_ITEM_MAX per value
  (`string or blob too big`, 18; printf's result is NULL, as SQLite's) and
  MEMORY_LIMIT in total (`out of memory`, 7); `printf('%5000000c','x')`
  works as in SQLite.

### Driver API (Api.<arch>.s) — what D5's PDO-like driver builds on

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_open` | `(path_cstr, flags) → (db, err)` | flags as `_sqlite_pager_open`; DB* lives in the persistent heap |
| `_sqlite_close` | `(db)` | |
| `_sqlite_prepare` | `(db, sql, len) → (stmt, tail, err)` | compiles the first statement; `tail` = bytes consumed; stmt 0 for empty input; err ≠ 0 → `_sqlite_errmsg(db)` |
| `_sqlite_bind` | `(stmt, idx, t,a,b) → err` | 1-based; `SQ_RANGE` (25) when out of range |
| `_sqlite_bind_index` | `(stmt, name_ptr, name_len) → idx \| 0` | `:name`, `@name`, `$name`, `?NNN` (name includes the prefix char) |
| `_sqlite_bind_count` | `(stmt) → n` | largest parameter index |
| `_sqlite_step` | `(stmt) → SQ_ROW (100) \| SQ_DONE (101) \| err` | runs the query on the first step |
| `_sqlite_column_count` | `(stmt) → n` | 0 for statements without a result |
| `_sqlite_column` | `(stmt, i) → (t,a,b)` | the current row's value, valid until the next step |
| `_sqlite_column_name` | `(stmt, i) → (ptr, len)` | |
| `_sqlite_reset` | `(stmt)` | rewinds (keeps bindings) |
| `_sqlite_finalize` | `(stmt)` | |
| `_sqlite_errmsg` / `_sqlite_errcode` | `(db) → cstr / code` | SQLite's text and primary code of the last failure |
| `_sqlite_readonly` | `(stmt) → 0/1` | 1 for SELECT / VALUES / WITH … SELECT / read pragmas |
| `_sqlite_sqlstate` | `(code) → cstr` | PDO's message prefix for a result code, e.g. `"SQLSTATE[HY000]: General error: "` (12 → `42S02` Base table or view not found, 9 → `01002`, 22 → `HYC00`, 18 → `22001`, 19 → `23000` Integrity constraint violation, else `HY000`); the PDO-format error line is that + the code + `" "` + `_sqlite_errmsg` |

Statements (AST, plan, results) live in the request arena: a prepared
statement is valid until the next `_core_arena_reset`.

### Pipeline

`_sqlite_prepare`: **Lexer** (`_sqlite_lex` → TK array ending in `T_EOF`; keyword
ids with SQLite's reserved / join-keyword flags — `NOTHING` is reserved) →
**Parser** (`_sqlite_parse` → `STK_SELECT` + SEL*, or `STK_PRAGMA`; anything
else is a write statement, D4) → **Resolve** (`_sqlite_resolve`: names, `*`,
functions, aggregates, windows; every prepare-time error SQLite raises) .
`_sqlite_step` (first call) → **Exec** `_sqlite_run(sel)`, which plans each core
(**Plan** `_sqlite_plan`, once per core, `SLF_PLANNED`) and returns a ROWSET
(`RS_ROWS` = row pointers of `SL_NCOL (+ SL_NKEY)` slots, `RS_N`); steps
then walk it. Errors anywhere `_sqlite_throw(cstr)` / `_sqlite_throw_code(code,
cstr)` back to the API (a longjmp-like unwind to `_sqlite_prepare` /
`_sqlite_step`).

### AST (sql.inc)

- **SEL** (`SL_*`, one per core): `SL_COLS` (LIST of RCOL: expr + alias),
  `SL_FROM` (LIST of SRC), `SL_WHERE`, `SL_GROUP`, `SL_HAVING`,
  `SL_WINDOWS` (named WDEFs), `SL_ORDER` (LIST of OT: expr, `OTF_DESC` /
  `OTF_NULLSFIRST|LAST`, resolved result-column index), `SL_LIMIT` /
  `SL_OFFSET`, `SL_WITH` (CTEs), `SL_VALUES`. A compound is a chain:
  the *last* core is the top, `SL_PRIOR` points left, `SL_OP` is the operator
  joining it (`CO_UNION|UNIONALL|INTERSECT|EXCEPT`); ORDER BY / LIMIT / WITH
  sit on the top core. Resolve fills `SL_NCOL`, `SL_NAMES`, `SL_RCOLL`
  (per column: the leftmost core's collation that has one — a column or
  COLLATE — else BINARY), `SL_AGGS`, `SL_WINS`, `SLF_*`.
- **SRC** (`SR_*`, a FROM item): `SR_KIND` (`SK_TABLE`, `SK_SUBQ` for
  subqueries / views / CTEs — materialized, `SK_TVF`, `SK_PRAGMA`,
  `SK_RCTE` / `SK_RSELF` for recursive CTEs, `SK_NONE`), `SR_JOIN`
  (`JT_INNER|LEFT|RIGHT|CROSS|NATURAL`; a comma join is `JT_INNER`),
  `SR_ON` / `SR_USING`, `SR_HINT` / `SR_HINTL` (INDEXED BY: name → IX*;
  `-1` NOT INDEXED), `SR_GENX` (per VIRTUAL generated column: its
  expression, copied and bound to this source; computed by `table_row`
  with the column's affinity), `SR_LEVEL` (position in FROM after
  planning: the bit in masks), the row buffer `SR_ROW` (`SR_NCOL + 1`
  slots, the last = rowid), and the plan fields below.
- **expr** nodes (`E_*`, `OP_*`): `OP_ID` (unresolved) becomes `OP_COL`
  (`E_V` = SRC*, column; `EF_OUTER` when correlated), `OP_FUNC` / `OP_AGG` /
  `OP_WIN` carry the function (`E_AUX` = SF*); `OP_INLIST`, `OP_INSEL`,
  `OP_SUBQ`, `OP_EXISTS` (`E_AUX` = SEL*), `OP_VECTOR` (row values),
  `OP_BOUNDCOL` (compound / alias references). Parser rewrites as SQLite's:
  `x IN (<one literal or parameter>)` → `x = v` (`NOT IN` → `NOT (x = v)`).
  Resolve rewrites row-value comparisons `(a, b) op (c, d)` into scalar
  ones (`=`/`IS`: AND chain; `<>`/`IS NOT`: OR chain; `< <= > >=`:
  `a < c OR (a = c AND (b op d))`); `(a, b) IN (SELECT x, y …)` is
  evaluated directly (Eval `vec_in`). Other row-value uses: "row value
  misused".
- **CTE** (`CT_*`), **WDEF** (`WD_*`: partition, order, frame), **WN** (a
  window call's state), **AG** (aggregate state), **KS** (sort key spec:
  slot index, DESC, NULLS, collation per key).

### Plan (Plan.<arch>.s)

SQLite's `where.c` without ANALYZE data, reduced to what decides **which rows
are visited in which order** (WHERE is always evaluated in full, so a plan
may visit a superset):

- **Terms**: WHERE conjuncts, then each ON clause in FROM order (`TM`:
  expr, source mask, owner, SQLite's equality selectivity guess).
  LEFT JOINs that WHERE makes null-rejecting become inner joins
  (`sqlite3ExprImpliesNonNullRow`); inner ON clauses move into WHERE.
  A LEFT/CROSS join's right side stays after the items before it; a RIGHT
  join anywhere fixes the written order.
- **Loops** per source (`gen_loops`, whereLoopAddBtree): full scan
  (`rSize + 16`), rowid `=` (one row), rowid range, `rowid IN (…)`, automatic
  index (costed only), and per index (newest first): a full index scan when
  it helps ORDER BY or is covering and narrower, and the longest equality
  prefix (an `IN` may stand for one equality) + a range on the next column.
  LogEst costs exactly as `whereLoopAddBtreeIndex` (default `aiRowLogEst`
  `[200, 33, 32, 30, 28, 26, 23…]`, unique full key = 0 rows, ranges −20 per
  bound, `nIn` = LogEst(list size) or 46 for a subquery), then
  `whereLoopOutputAdjust`. Table-valued functions: cost 43/43, after the
  sources their arguments read. INDEXED BY: only that index (scan or seek);
  NOT INDEXED: no index, no automatic index.
- **Path search** (`solve`, wherePathSolver): the N-best beam (1 / 5 / 10),
  run twice like SQLite (without, then with the sorting cost), with
  `wherePathSatisfiesOrderBy` (`path_order`) deciding how many ORDER BY /
  GROUP BY / DISTINCT terms the visiting order already gives, which loops run
  backwards (`revMask`), `bOrderedInnerLoop` and the GROUP BY = ORDER BY rule.
  A window query's "ORDER BY" is its last window's PARTITION BY + ORDER BY.
- **Output** (`apply`): `SL_FROM` reordered; per source `SR_PLAN`
  (`PL_SCAN`, `PL_ROWID_EQ`, `PL_ROWID_RANGE`, `PL_INDEX`,
  `PL_INDEX_SCAN`), `SR_IDX`, `SR_PEQ` (equality pairs to seek), `SR_PLO` /
  `SR_PHI` / `SR_PFLAGS` (range), `SR_REV` (visit backwards).
- An IN "seek" executes as the scan of the same index (or the table) from
  the equality prefix before it: the same rows in the same order.

### Exec (Exec.<arch>.s, Window.<arch>.s)

- **Cores**: nested loops over the planned FROM (b-tree cursors with index
  seeks; `SR_REV` collects the forward visit's rowids and replays them
  backwards), LEFT / RIGHT / FULL null rows, WHERE, then either streaming
  output, a streaming aggregate (no GROUP BY; bare columns from the
  `min()`/`max()` row, else the first row), or sorted GROUP BY stage rows,
  HAVING, windows, DISTINCT, ORDER BY (stable merge sort, `_sqlite_msort`),
  LIMIT / OFFSET (integral REALs accepted). Rows come out in the order
  SQLite's plan gives them; when that order already satisfies ORDER BY no
  sort is needed, but sorting anyway is stable so results are identical.
- **Compounds** (`combine`): UNION ALL appends; UNION / INTERSECT / EXCEPT
  sort with the compound's collations and keep one row per key — the
  **last** equal row without ORDER BY (SQLite's temporary index replaces
  it), the **first** with ORDER BY (SQLite's merge).
- **Subqueries / views / CTEs** are materialized (uncorrelated ones once,
  `SL_RESULT`); recursive CTEs run as SQLite's queue (ORDER BY / LIMIT /
  OFFSET of the recursive part apply to the queue).
- **Windows** (`_sqlite_window_run`): stage rows, then per window: sort by
  PARTITION BY + ORDER BY, peer groups, frames (`ROWS` / `RANGE` /
  `GROUPS`, offsets, `EXCLUDE`; a RANGE offset over a TEXT / BLOB / NULL
  key is the row's peers), output in the last window's order.
- **Guard**: `_sqlite_guard()` counts steps; past 10⁸ the statement fails with
  `SQ_INTERRUPT` "interrupted" (no statement runs forever).

### `anvil db:sql <file|->`

`_sqlite_cli_command` (Api; a `commands` registry entry in `Sqlite/registry.s`)
reads the file, or stdin for `-`, and calls `_sqlite_cli` on `DB_DATABASE`.
Runs each statement of the file (split like `tests/db/oracle/run.php`) on
`DB_DATABASE` and prints the oracle's lines: a JSON array of row objects
(column name → value; floats PHP-formatted, blobs as strings), or
`{"error":"<PDO message>"}`. A statement without a result set (INSERT /
UPDATE / DELETE without RETURNING, DDL, BEGIN / COMMIT / SAVEPOINT …, a
`PRAGMA x = v` that reports nothing) prints PDO's
`{"changes":N,"last_insert_id":"R"}` with `_sqlite_changes` / `_sqlite_last_insert_rowid`
(DDL and transaction statements carry the last DML's counts, as PDO does). Statements
are split as SQLite's `sqlite3_complete` does: a `CREATE TRIGGER … BEGIN … END;` is
one statement.

## SQL engine — writes (D4 part B)

Files (all `framework/Sqlite/`): `Dml` (INSERT / UPDATE / DELETE, rows,
indexes, constraints, AUTOINCREMENT, RETURNING), `Txn` (statement run, transactions,
savepoints, write PRAGMAs), `Ddl` (CREATE / DROP), `Alter` (ALTER TABLE), `Trigger`,
`Fkey`. Structures are in `sql.inc`.

### Flow

- `_sqlite_prepare` sends `STK_WRITE` statements to `_sqlite_w_prepare(st)`. It resolves
  them, and for RETURNING (and an ALTER ADD COLUMN that SQLite gives a result column)
  sets `ST_NCOL` / `ST_NAMES`. `ST_SEL` holds the `WS*`; `WS_PLAN` holds the
  RETURNING `SEL`.
- `_sqlite_step` runs `_sqlite_w_run(st)`:
  1. `_sqlite_w_begin_write` opens the write transaction if none is open.
  2. A statement savepoint is opened.
  3. The DML / DDL / PRAGMA runs.
  4. `_sqlite_dw_autoinc_flush` writes sqlite_sequence.
  5. `_sqlite_dw_fk_stmt_end` checks for immediate FK violations.
  6. The savepoint is released.
  7. In autocommit mode the transaction is committed.
  8. `DB_CHANGES` is set to the rows the statement itself changed, `DB_TOTAL` grows by
     every row changed (trigger and FK-action rows included), and `DB_LASTID` gets
     the last top-level rowid (it is restored after triggers).
- Errors throw (`_sqlite_throw*`). `_sqlite_w_fail(st)` then applies the conflict mode:
  - ABORT (default): roll back to the statement savepoint.
  - ROLLBACK: roll back the whole transaction.
  - FAIL: keep the rows already changed.
  
  `changes()` becomes 0 only when a row had been touched (`_dw_rows_done`), as in
  SQLite, where prepare errors leave it alone.
- Per-statement state lives in the arena and is reset by `_sqlite_dw_reset` / `_sqlite_tg_reset`:
  - the `WT` cache `_dw_wts`
  - the trigger recursion set
  - FK counters
  - AUTOINCREMENT registers

### WT (one per table written, `_sqlite_dw_wt(tb)`)

`WT_TB` and a pseudo `SEL`/`SRC` (`WT_SEL`, `WT_SRC`; `SR_ROW` points at the row being
checked) bind every table-level expression once:
- CHECKs (`WT_CHECKS`), generated columns (`WT_GEN`) and DEFAULTs (`WT_DFLT`).
- Indexes, in `WT_IXS`: `WT_NIX` `WIX` records, newest index first, REPLACE ones
  last. Each `WIX` holds `WX_EXPRS` (expression-index fields), `WX_WHERE` (partial
  index) and `WX_KEY` / `WX_TMP` buffers.
- Cursors `WT_CUR` / `WT_ICUR`.
- Triggers and FKs, loaded lazily: `WT_TRIGS`, `WT_FKS`, `WT_REFBY`.
- AUTOINCREMENT: `WT_SEQ*` holds the register, its sqlite_sequence row and the
  value read.

A row is `ncol + 1` slots: the columns, then the rowid (NULL for WITHOUT ROWID).

### Row primitives (Dml)

| Function | What |
|---|---|
| `_sqlite_dw_insert_row(wt, row, oe, upsert)` | affinity / STRICT, generated columns, NOT NULL, CHECK, rowid (AUTOINCREMENT), uniqueness with conflict modes and upsert, BEFORE/AFTER triggers, FK child check, then `_sqlite_dw_raw_insert` |
| `_sqlite_dw_update_row(wt, old, new, oe)` | same checks; writes in the order fk_row → raw delete → raw insert → fk_parent |
| `_sqlite_dw_delete_row(wt, old, flags)` | triggers, fk_row → raw delete → fk_parent (actions) |
| `_sqlite_dw_raw_insert` / `_sqlite_dw_raw_delete(wt, row)` | the table entry plus every applicable index entry, no checks |
| `_sqlite_dw_table_put(wt, row)` | the table b-tree entry only (ALTER rewrites, sqlite_sequence) |
| `_sqlite_dw_load(wt, key_row, out)` / `_sqlite_dw_cur_row(wt, out)` | read a stored row |
| `_sqlite_dw_reset()` | per top-level statement |

Conflict messages are SQLite's:
- `UNIQUE constraint failed: t.a, t.b`, or `index 'name'` for expression indexes.
- `CHECK constraint failed: <name or expression text>`.
- `NOT NULL constraint failed: t.c`.
- `FOREIGN KEY constraint failed`.
- STRICT: `cannot store TEXT value in INT column t.c`.

### Triggers (Trigger)

`_sqlite_dw_fire(wt, time, event, old, new)` runs the matching row triggers, newest first.
- Each firing re-parses the stored CREATE TRIGGER text.
- NEW / OLD are pseudo sources.
- The body runs under its own catch point.
- A trigger already running is not fired again (`recursive_triggers` is off by
  default; when it is on, the depth limit is 1000).
- It returns 1 when `RAISE(IGNORE)` fired in a BEFORE trigger, which skips the row.
- `_sqlite_dw_raise(node)` implements RAISE (`OP_RAISE` in Eval).
- Only BEFORE / AFTER triggers on tables are supported (see DB-PROGRESS deviations).

### Foreign keys (Fkey)

Foreign keys are enforced only while `PRAGMA foreign_keys = ON` (`DB_FKON`).
- `_sqlite_dw_fk_row` checks a row as a child; `_sqlite_dw_fk_parent` handles a row as a parent.
- Actions are CASCADE, SET NULL, SET DEFAULT, RESTRICT and NO ACTION. NO ACTION and
  DEFERRABLE INITIALLY DEFERRED violations are counted and checked at statement end
  (or at COMMIT for deferred ones).
- Parents and children are found by scanning, in SQLite's order: tables newest
  first, keys last-declared first. That order decides which action wins and the
  `total_changes()` count.
- `_sqlite_dw_fk_drop(se)` implements DROP TABLE's implicit DELETE.

### DDL (Ddl, Alter)

`_sqlite_w_ddl(ws)` dispatches. The stored `sqlite_schema.sql` is SQLite's text:
- `CREATE` and the object type in upper case, the rest verbatim from the name token on.
- CTAS columns are quoted by `_sqlite_dd_ident`.
- ALTER RENAME quotes the new name everywhere (`CREATE TABLE "u"(…)`).

Helpers used by Alter (and available to D7):
- `_sqlite_dd_se_at(i)`, `_sqlite_dd_se_row(se)`, `_sqlite_dd_sch_put(row)`, `_sqlite_dd_sch_del(se)`
- `_sqlite_dd_set_text(row, i, ptr, len)`, `_sqlite_dd_rows(wt)`, `_sqlite_dd_find(ptr, len)`
- `_sqlite_dd_reserved(ptr, len)`, `_sqlite_dd_ident(prefix, ptr, len)`, `_sqlite_dd_table_for`
- `_sqlite_dd_thr(prefix, ptr, len, suffix)`
- `_sqlite_dd_done()`, which bumps the schema cookie and invalidates the caches once per statement

ALTER rewrites the stored statements token by token: identifiers equal to the old
name are replaced. RENAME TO also updates `tbl_name`, autoindex names and
sqlite_sequence. DROP COLUMN cuts the definition out of the text as
`sqlite3AlterDropColumn` does and rewrites every row.

### Transactions and PRAGMAs (Txn)

- BEGIN [DEFERRED|IMMEDIATE|EXCLUSIVE], COMMIT / END, ROLLBACK.
- SAVEPOINT / RELEASE / ROLLBACK TO map onto the pager savepoints; a SAVEPOINT outside
  a transaction starts one.
- Settings, read and written: `foreign_keys`, `user_version`, `application_id`,
  `journal_mode` (`delete` only; asking for another mode reports the current one),
  `busy_timeout` (column `timeout`), `synchronous`, `legacy_alter_table`,
  `recursive_triggers`, `cache_size` (phase M: per connection — stored on the
  pager; reads back as set, sqlite3Atoi semantics; signed values `= -500`).
- ANALYZE / REINDEX are accepted and do nothing.

### API additions (Api)

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_changes` | `(db) → n` | rows changed by the last INSERT / UPDATE / DELETE (not triggers); PDO `rowCount()` |
| `_sqlite_last_insert_rowid` | `(db) → rowid` | PDO `lastInsertId()` |
| `_sqlite_total_changes` | `(db) → n` | since open, every row including triggers / FK actions |

- `_sqlite_open` opens read-write and falls back to read-only.
- `_sqlite_readonly` is 0 for every write statement.
- `changes()` / `total_changes()` / `last_insert_rowid()` in SQL use these getters.

## SQL engine — threads (phase T)

`framework/Sqlite/src/Os.<arch>.s` (new), `sql.inc` (`SQT_*`),
`sqlite.inc` (`PG_INODE`, `PG_BUSYTO`, `IN_*`),
`framework/Sqlite/include/arch/<arch>/sqlthread.inc` (access macros). The thread
runtime itself is "Threads (phase T)" above.

### Per-thread state block

Every global the engine used to keep its working state in (parser position,
catch point, current DB, planner scratch, DML counters, printf digits, …;
the audit is DB-PROGRESS.md "Threads (T2)") is a field of one heap block per
thread, `SQT_SIZE` (576) bytes, found through the thread context:
`TCTX xN; ldr xN, [xN, #TC_SQL]`.

| Field | Was | Field | Was |
|---|---|---|---|
| `SQT_CTX` | `_sql_ctx` | `SQT_PS_*` (8) | `_ps_*` (Parser / ParseW) |
| `SQT_JMP` (24 B) | `_sql_jmp` | `SQT_PL_*` (13) | `pl_*` (Plan) |
| `SQT_FALLBACK` (`CTX_SIZE`) | `l_ctx_fallback` | `SQT_DW_*` (12) | `_dw_*` (Dml, Trigger) |
| `SQT_AP_DB/ST/SQL/LEN` | `ap_*` (Api) | `SQT_TG_ACTIVE/IGNORE` | `tg_*` (Trigger) |
| `SQT_GEN` | `_sql_gen` | `SQT_TX_SP/AUTO/DDL` | `tx_*` (Txn; `SQT_TX_SP` starts at −1) |
| `SQT_STMT`, `SQT_DB` | `_sql_stmt`, `_sql_db` | `SQT_FPD_BUF` (32 B) + `SQT_FPD_*` | `fpd_*` (FuncPrintf) |
| `SQT_RV_*` (4) | `_rv_*` (Resolve) | | |

- `block _sqlite_t_get()` returns it, allocating it zeroed on the thread's first
  call (0 = the heap is exhausted: the entry point fails with `SQ_NOMEM`).
  `_sqlite_t_exit_hook(ctx)` frees it when a worker exits: a `HOOK_THREAD_EXIT`
  entry at order 20 (`Sqlite/registry.s`), after Database's
  `_database_on_thread_exit` (order 10) has closed the thread's connection. Entry points call it first: `_sqlite_prepare`,
  `_sqlite_step`, `_sqlite_cli`, the `__sqlfn` hook, `__mt` workers. Engine code
  below them assumes the block exists.
- Access: `SQLT xN` (the block), `LDQ xN, F`, `STQ xM, F, xT`, `LAQ xN, F`
  — `TCTX` plus one load, one instruction more than the old `LDG`/`STG`,
  clobbering only the named registers, never the flags.
- x86-64 (`arch/x86_64/sqlthread.inc`): the context is fs-based, so
  `SQLT reg` is the single `mov reg, qword ptr fs:[TC_SQL]`; `LDQ reg, F`
  adds `mov reg, [reg + F]`, `LAQ reg, F` adds `lea reg, [reg + F]`, and
  `STQ src, F, tmp` loads the block into `tmp` and stores `src` there
  (`tmp` ≠ `src`). 64-bit registers only; like arm64 they clobber only the
  named registers and never the flags (mov/lea), so they may sit between a
  `cmp` and its `jcc`.
- Not per thread on purpose: the function table (`functions.s`), constant
  tables, and the hidden test hooks' buffers (`db:dump`, `__btw`, `__sqlfn`,
  `__mt`: main thread only).

### Connections

One connection (DB* + pager + page cache + schema cache + journal) belongs
to one thread at a time, like one PDO per PHP-FPM worker; a thread may hold
several. Nothing in a connection is locked. Different connections to the
same file — in one thread or many — coordinate exactly as separate SQLite
processes do, through the file's lock bytes, with the in-process table below
in front of fcntl.

- `_sqlite_pager_begin_read` keeps the cached schema when the database changed but
  the schema cookie (header 40) did not; otherwise it detaches it
  (`PG_SCHEMA_OLD`, freed at the next detach) instead of freeing it, because
  a statement prepared earlier may still use it.
- Transaction-control statements (`BEGIN`, `COMMIT`/`END`, `ROLLBACK`,
  `SAVEPOINT`, `RELEASE`, `ROLLBACK TO`; `ST_NOLOCK`) are prepared and run
  without the statement's SHARED lock (the parser runs before the lock is
  taken), so a `ROLLBACK` works while another connection holds PENDING.
- `_sqlite_pager_open` treats `SQ_BUSY` from its header check as success (checked
  again at the first statement): opening never fails because of a writer.

### The inode lock table (SQLite's unixInodeInfo)

POSIX fcntl locks belong to the process: threads never conflict with each
other, and closing *any* descriptor of a file drops all of the process's
locks on it. So every pager attaches (`_sqlite_os_attach`, at open: `fstat` →
`(st_dev, st_ino)`) to one shared `INODE` (heap; list `_sqlite_inodes` under
`_sqlite_inodes_mtx`):

| Field | Meaning |
|---|---|
| `IN_MUTEX` | guards the rest (`_core_mutex_lock`) |
| `IN_DEV`, `IN_INO` | the key |
| `IN_NREF` | pagers attached (the last detach frees the entry) |
| `IN_LEVEL` | the process-wide lock (`LOCK_*`): what the fcntl locks say |
| `IN_NSHARED` | pagers of this process holding SHARED or more |
| `IN_NLOCK` | pagers holding any lock |
| `IN_UNUSED` | descriptors whose close is deferred: `[next, fd]` heap nodes |

| Function | Signature | Notes |
|---|---|---|
| `_sqlite_os_lock` | `(pager, level) → err` | `unixLock`: `LOCK_SHARED` from NONE, `LOCK_RESERVED` from SHARED, `LOCK_EXCLUSIVE` from SHARED / RESERVED / PENDING. `SQ_BUSY` when this pager's level differs from the process's and the process holds PENDING+ (or more than SHARED is asked); SHARED while the process holds SHARED / RESERVED only counts; EXCLUSIVE needs `IN_NSHARED` = 1. PENDING is taken first (read-lock for SHARED, write-lock for EXCLUSIVE); a failed EXCLUSIVE leaves the pager at PENDING |
| `_sqlite_os_unlock` | `(pager, level)` | `posixUnlock`: to `LOCK_SHARED` (shared range read-locked again, PENDING + RESERVED released) or `LOCK_NONE` (the fcntl lock goes when `IN_NSHARED` reaches 0; deferred descriptors are closed when `IN_NLOCK` reaches 0); `LOCK_RESERVED` from PENDING drops only PENDING (a spill that found readers) |
| `_sqlite_os_reserved` | `(pager) → bool` | `CheckReservedLock`: another connection here holds RESERVED+, or another process holds the RESERVED byte (probed) |
| `_sqlite_os_close_fd` | `(pager, fd)` | close another descriptor of the same file (the read-only one `_sqlite_pager_rw_upgrade` replaces), deferred while `IN_NLOCK` > 0 |
| `_sqlite_os_detach` | `(pager)` | closes `PG_FD` the same way, drops the reference |
| `_platform_file_id` | `(fd) → (dev, ino)` | the platform package (Linux `fstat` syscall / Darwin `fstat`) |

Every former direct `_sqlite_pager_lock` call of the pager goes through these:
`begin_read` (SHARED), `end_read` (NONE), `begin_write` (RESERVED),
`lock_exclusive` / `lock_downgrade_shared` (Journal). Hot journals: under
SHARED, a journal is hot only if `_sqlite_os_reserved` says no writer is alive (a
thread of this process at RESERVED counts); the rollback goes SHARED →
EXCLUSIVE directly (as `pagerSharedLock`, without RESERVED), so two readers
that both see the journal cannot both decide it is not hot; one that cannot
get EXCLUSIVE returns `SQ_BUSY` and retries through the busy handler.

### Busy handler

`bool _sqlite_busy(pager, count)` is `sqliteDefaultBusyHandler`: the count-th
retry sleeps (`_core_sleep_us`) 1, 2, 5, 10, 15, 20, 25, 25, 25, 50, 50, 100,
100, … ms while the total stays within `PG_BUSYTO` ms, then gives up.
`PG_BUSYTO` is 0 for a bare pager (storage hooks never wait); `_sqlite_open`
sets `DB_DEFAULT_BUSYTO` = 60000, what PDO's `sqlite3_busy_timeout(db,
PDO::ATTR_TIMEOUT * 1000)` gives (`PRAGMA busy_timeout` reads 60000 under
PDO; `Sqlite/tests/sql/busy.sql`); `PRAGMA busy_timeout = n` (Laravel's
`busy_timeout` config) sets `DB_BUSYTO` and `PG_BUSYTO`; ≤ 0 = no waiting.
It is used where SQLite uses it:

- SHARED (`_sqlite_pager_begin_read`, including a hot-journal rollback that found
  readers): each attempt starts with no lock.
- RESERVED (`_sqlite_pager_begin_write`): the statement's own SHARED is released
  while waiting, then SHARED and RESERVED are taken again
  (`sqlite3BtreeBeginTrans` with the btree unlocked between attempts). A
  statement holds SHARED only while it runs, so this cannot deadlock.
- EXCLUSIVE at commit (`_sqlite_pager_commit`): PENDING is kept while waiting, so
  no new reader gets in (`pager_wait_on_lock`).

Afterwards the error is `SQ_BUSY` "database is locked" — PDO's
`SQLSTATE[HY000]: General error: 5 database is locked`. An autocommit
statement is rolled back; an explicit `COMMIT` that got it leaves the
transaction open (retry or `ROLLBACK`), as SQLite.

### `anvil __mt <db> <threads> <script>` (ThreadTest, hidden)

N threads (raw `_platform_thread_start` on regions of their own), each with its own
connection to `<db>`, run a script: `@setup` (main thread, once), `@conn`
(per connection), `@role <loops>` (thread i runs role i mod roles); `$T`,
`$I` are replaced; `?stmt` may fail; `!reopen` closes and reopens the
thread's connection. It prints `ok`, `aborted`, `err <code> <n>`, `role <r>
<n>`; `tests/db/run.sh mt:*` checks them against the file with the sqlite3
CLI (`MT_VERBOSE=1` echoes unexpected errors, `=2` also SQLITE_BUSY).

## Database connection (D5)

`Database/src/Connection.<arch>.s` is Laravel's `Connection` + `ManagesTransactions` +
the `DB` facade / `DatabaseManager::connection()`; a PDO driver is a table of
operations (`DRIVER`, `Database/include/db.inc`); the sqlite one is `Database/src/Bridge/Sqlite/sqlite.s`
(data, registered as `db.sqlite` in the `drivers` registry: the connection gets it
with `_core_driver_find`, and throws Laravel's InvalidArgumentException "Unsupported
driver [sqlite]." when no such entry exists — a build without `sqlite`, P1-0)
over the SQL engine's driver API plus `Database/src/Bridge/Sqlite/Sqlite.<arch>.s`
(the driver is Database's bridge to Sqlite: built only with both;
`_database_dsq_prepare`: blank text → no statement; `_database_dsq_bind`: SQLITE_RANGE sets the
connection's error; `_database_dsq_column`: BLOB → string; `_database_dsq_error`: PDO's
`SQLSTATE[…]: …: <code> <message>`; `_database_dsq_openerr`; `_database_dsq_intxn` / `_database_dsq_commit` /
`_database_dsq_rollback`).

| Function | Signature | Notes |
|---|---|---|
| `_database_facade` | `(name_ptr, name_len, argv, argc) → (t,a,b)` | the name after `DB::`; `connection($name = null)` returns the connection object, anything else is a method of the default connection |
| `_database_method` | `(recv_slot, name_ptr, name_len, argv, argc) → (t,a,b)` | `OBJ_DBCONN` methods; unknown → BadMethodCallException "Method Illuminate\Database\SQLiteConnection::x does not exist." |
| `_database_conn` | `(name_ptr, name_len) → CONN* \| 0` | len 0 = `DB_CONNECTION` (default `sqlite`); other names throw InvalidArgumentException |
| `_database_request_end` | `()` | `HOOK_REQUEST_END` (`Database/src/registry.s`; the Kernel and tinker run the hooks): rolls back an open transaction (PDO's destructor), level 0, no query log, connector PRAGMAs again next time |
| `_database_thread_exit` | `(CONN*)` | close + free; from `_database_on_thread_exit` |
| `_database_on_thread_exit` | `(ctx)` | `HOOK_THREAD_EXIT`, order 10 (`Database/src/registry.s`): `_database_thread_exit(ctx→T_db_conn)`, clears the slot; the engine frees its block after it (order 20) |
| `_database_cat` | `(p1, l1, p2, l2) → (p, l)` | arena concatenation, NUL-terminated |
| `_sqlite_exec` | `(db, sql, len) → err` | Api: PDO::exec / sqlite3_exec — every statement, rows dropped, first error stops |
| `_sqlite_print_stmt` | `(db, stmt, flags) → ()` | Api: one statement's db:sql output line (`__prep`, `db:sql`) |

CONN (`CN_*`, persistent heap, one per thread: `T_db_conn`, Database's own per-thread
slot — `Database/include/database/tvars.inc`; until P1-0 it was `SQT_CONN` in the engine's
block, now reserved): driver,
handle (opened at the first query: the database must exist — SQLiteDatabaseDoesNotExistException
— then `pragma foreign_keys = 1|0` as SQLiteConnector, once per request), name,
configured database, foreign keys, transaction level, logging flag, query log (arena
ARR), fresh flag.

Methods (`l_methods`): `select selectOne scalar insert update delete statement
affectingStatement unprepared transaction beginTransaction commit rollBack
transactionLevel enableQueryLog disableQueryLog logging getQueryLog flushQueryLog
getDriverName getName getDatabaseName getTablePrefix`. `db_run` is `Connection::run`
+ the callbacks: empty text → ValueError (PDO's), prepare, bind each binding in array
order (int key k → index k + 1; string key → `:key` unless it starts with `:`, looked up
with `DRV_BINDNAME`; unknown → index 0 → SQLITE_RANGE), values as
`prepareBindings` + `bindValues` (bool → int, int → INTEGER, null → NULL, anything else
→ TEXT through PHP's string conversion — a float is bound as `"1.5"`), then: select →
`fetchAll(FETCH_OBJ)`; statement → one step, `true`; affecting → one step,
`rowCount()` (= `_sqlite_changes`); unprepared → `_sqlite_exec`, `true`. A blank statement
gives `[]` / `false` / `0`. Failures throw QueryException (UniqueConstraintViolationException
when the message has "UNIQUE constraint failed: ") with `<PDO message> (Connection: sqlite,
Database: <configured database>, SQL: <query, each ? replaced by the next binding, bool → int,
null / missing → ?>)`; a failed query is not logged. The log entry is `query`, the
bindings as given, `time` (ms, 2 decimals), `readWriteType` `write`.

Transactions: level 0 → `BEGIN DEFERRED TRANSACTION` (Laravel's sqlite on PHP ≥ 8.4),
deeper → `SAVEPOINT trans<level+1>`; `commit` at level 1 → PDO commit ("There is no
active transaction" when the engine is in autocommit), deeper → level − 1 only;
`rollBack($to = level − 1)` ignores levels out of range, `0` → PDO rollBack (when in a
transaction), else `ROLLBACK TO SAVEPOINT trans<to+1>`. PDO-level failures are
PDOException. `transaction($cb, $attempts = 1)` calls `$cb($connection)`; an
exception rolls back one level and is re-thrown, unless it is a concurrency error
(ConcurrencyErrorDetector's messages, e.g. "database is locked") with attempts left
(retry), or one in a nested transaction (DeadlockException); a failed commit follows
handleCommitTransactionException.

### `anvil __prep <db> <script>` (PrepTest, hidden)

Two connections a and b to `<db>`; `a <sql>` runs now, `a+ <sql>` prepares and keeps
the statement, `a.` runs the oldest kept one (also `b…`); output lines as `db:sql`.
`tests/db/run.sh prep:*` compares with two PDO objects (`run.php prep`).

### Automatic re-prepare (D5)

`_sqlite_schema_get` bumps the pager's `PG_SCHEMA_GEN` whenever it loads a schema; a statement
records the generation it was compiled against (`ST_SGEN`, at the end of
`_sqlite_prepare`). A fresh statement's `_sqlite_step` loads the schema under its read lock
and, when the generation moved (the schema cookie changed: another connection's or
its own DDL), compiles the SQL text again, carries the bindings over and runs the new
plan (`reprepare`: the new ST is copied over the old one), as `sqlite3_step` on
SQLITE_SCHEMA; a compile error is the step's error; after 50 attempts SQLITE_SCHEMA
"database schema has changed". So a statement never runs on a freed schema
(`PG_SCHEMA_OLD` keeps only one old schema alive). Transaction-control statements
(`ST_NOLOCK`) are not checked. A file that is still empty keeps its empty schema
across reads (it used to be dropped and reloaded at every statement).

## Collection (D6) — `Collections/src/Collection.<arch>.s`

`Illuminate\Support\Collection` is the package `ingot/collections` (P1-0): one source
file per arch plus `Collections/src/registry.s` — its helpers and one **array class**
record (`ARRAY_CLASS ARRF_COLL, …`, the `arrclass` registry, `Core/include/registry.inc`).
The core never names it: Value (`__toString`, `__get`), Dispatch (methods), Lang's `new`
and `get_class` find the record with `_core_arr_class` and call through it, so a build
without `collections` has no `collect()` and nothing that refers to it.

A collection is a `V_ARRAY` whose ARR has `ARRF_COLL` (2; `ARRF_OBJMASK` = 3 means
"stdClass or Collection: an object"; bit 2 is Value's internal `ARRF_HASINT`, moved
from 2 in D6). Its entries are the items, so JSON, `count()`, `$c[k]`, `isset`,
`foreach` and Blade `@foreach` / `$loop` work as for an array. It is an object:
`_core_arr_cow` never copies it, `===` is identity, `is_array` false / `is_object`
true, `get_class` `Illuminate\Support\Collection`, truthy even when empty, string
conversion is `toJson()`. Methods that change the collection (`push put prepend
pull forget transform pop shift add`) change the ARR in place (all holders see it);
every other method builds a new ARR. `DB::select()` still returns an array.

Entry points (the whole API; method handlers are internal):

| Function | Signature | Called from |
|---|---|---|
| `_collections_method` | `(recv_slot, name_ptr, name_len, argv, argc) → (t,a,b)` | `AC_METHOD`: `_core_call_method` (Core/src/Dispatch) for a `V_ARRAY` with `ARRF_COLL`; unknown name: BadMethodCallException "Method Illuminate\Support\Collection::x does not exist." |
| `_collections_construct` | `(argv, argc) → (t,a,b)` | `AC_NEW`: `new Collection($items)` (Expression `Lx_new` matches `AC_LCNAME`) |
| `_collections_to_str` | `(t,a,b) → (ptr, len)` | `AC_TOSTR`: `_core_val_to_str` (`__toString` = `toJson()`) |
| `_collections_prop` | `(t,a,b, name_ptr, name_len) → (t,a,b)` | `AC_PROP`: `_core_val_prop`: throws Exception "Property [x] does not exist on this collection instance." (no higher-order proxies) |
| `_collections_fn_collect` `_collections_fn_make` `_collections_fn_wrap` `_collections_fn_empty` `_collections_fn_times` `_collections_fn_range` | Blade function handlers `(argv, argc)` | `collect()`, `Collection::make / wrap / empty / times / range` (helpers registered in `Collections/src/registry.s`) |

Methods (names case-insensitive, Laravel 13 semantics incl. key preservation):
all toArray toJson jsonSerialize collect count isEmpty isNotEmpty keys values first
last get has hasAny map mapWithKeys filter reject each pluck where whereStrict
whereNull whereNotNull whereIn whereInStrict whereNotIn whereNotInStrict
whereBetween firstWhere sortBy sortByDesc sortKeys sortKeysDesc sort sortDesc
reverse unique uniqueStrict groupBy keyBy countBy partition chunk implode join sum
avg average min max median contains some doesntContain containsStrict every search
firstOrFail push add put prepend pull forget transform pop shift merge union concat
flatten collapse flatMap flip slice take skip forPage only except diff intersect
diffKeys intersectByKeys combine zip reduce pipe tap when unless whenEmpty
whenNotEmpty. Internals worth knowing: `c_data_get` (data_get without wildcards:
arrays / collections by `array_key_exists`, stdClass by `isset`, `a.b` paths),
`c_retr` (valueRetriever: closures are called, strings are never callables),
`c_wp_init` / `c_wp_test` (operatorForWhere, `>` as swapped `<`), `c_sort` (stable
bottom-up merge sort of entry pointers: asort / arsort / ksort / uasort), callbacks
via `_core_val_call` (a function named by a string gets only the value, as Laravel's
array_map fallback).

