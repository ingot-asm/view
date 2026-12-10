// ============================================================================
//  view.inc — View's public header: the directive records and the directive
//  API that a <Module>/Bridge/View/ may use (the value model it builds on is
//  core/value.inc). Full description: framework/View/ENGINE.md
// ============================================================================

// --- Blade directives (the directives registry: DIRECTIVE, registry.inc) ------
//  record, 32 bytes: name cstr, handler, flags, raw-end cstr | else-condition fn | 0
.equ DIR_NAME,    0
.equ DIR_HANDLER, 8
.equ DIR_FLAGS,   16
.equ DIR_RAWEND,  24
.equ DIR_SIZE,    32

//  structural kind, used to find where blocks end
.equ DK_NONE,  0      /* a statement */
.equ DK_OPEN,  1      /* opens a block: @if @foreach @switch @once ... */
.equ DK_CLOSE, 2      /* closes the innermost block: @endif @endforeach ... */
.equ DK_MID,   3      /* splits a block: @else @elseif @case @default, bare @empty */
.equ DK_RAW,   4      /* contents are not Blade, skip to DIR_RAWEND: @verbatim, @php */

//  flags = kind | (alternative kind << DF_ALT_SHIFT) | DF_*
.equ DF_ALT_SHIFT, 4
.equ DF_IF_ARGS,   0x100  /* the kind needs (args); without them it's the alternative */
.equ DF_IF_NOARGS, 0x200  /* the kind needs no (args); with them it's the alternative */
.equ DF_IF_COMMA,  0x400  /* the kind needs one argument; with a top-level comma it is the alternative */
.equ DF_ELSE_COND, 0x800  /* a DK_MID whose DIR_RAWEND is  bool cond()  (DIRECTIVE_ELSE): inside an
                             @if-like block (_view_if_tail) its branch runs when cond() holds (@elseauth) */

//  the directive just parsed (_dir_tok in Blade.<arch>.s), for handlers in
//  other files (Components.<arch>.s)
.equ DT_ENTRY, 0      /* table entry (DIR_*) */
.equ DT_NAME,  8      /* name as written, after the '@' */
.equ DT_NLEN,  16
.equ DT_ARGS,  24     /* inside the (...), or 0 without parentheses */
.equ DT_ALEN,  32
.equ DT_AFTER, 40     /* first byte after the directive */
.equ DT_KIND,  48     /* DK_* once the arguments are known */
.equ DT_SIZE,  56

// --- Directive API ---------------------------------------------------------------
//  What a directive handler outside View (a <Module>/Bridge/View/) may use;
//  every other View symbol is internal. Register directives with DIRECTIVE /
//  DIRECTIVE_ELSE (registry.inc). Contract: View/ENGINE.md, "The directive API".
//
//    cursor fn(at_ptr, end)            a handler; the directive is in T_dir_tok (DT_*)
//    ARR*   _view_dir_args()                the (...) evaluated as an argument list, or 0
//    (t,a,b) _view_arg(ARR*, i)             argument i, null when missing
//    (ptr,len) _view_arg_str(ARR*, i)       argument i as a string
//    ARR*   _view_arg_arr(ARR*, i)          argument i if it is an array, else 0
//    cursor _view_tok_next(end)             continue after a statement (eats one newline)
//    cursor _view_if_tail(cond, end)        continue an @if-like opener: the body, or
//                                      the branch @else / @elseif / DF_ELSE_COND picks
//    _view_bd_else, _view_bd_end                 handlers to reuse for else-like MIDs / CLOSEs
//    void   _view_cap_begin(name_ptr, name_len)   capture the block's output
//    (name_ptr|0, name_len, ptr, len) _view_cap_end()   … and take it back
//    void   _view_echo_value_e(t,a,b)       echo, escaped unless Htmlable (raw: Http's _http_echo)
//  plus Lang's _lang_var_find / _lang_var_slot for the variables a directive compiles to,
//  and Support's _core_cm_report for "Blade: …" diagnostics.
