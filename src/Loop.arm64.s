// ============================================================================
//  $loop — the builtin loop object's properties (OBJ_LOOP, instance = LOOP*),
//  registered as PROP records in View/registry.s. Leaf getters: (t,a,b) fn(LOOP*).
// ============================================================================
.include "ingot.inc"

.globl _view_lp_index, _view_lp_iteration, _view_lp_remaining, _view_lp_count, _view_lp_depth
.globl _view_lp_first, _view_lp_last, _view_lp_even, _view_lp_odd, _view_lp_parent
SECTION_TEXT
.p2align 2
_view_lp_index:
    ldr x1, [x0, #LOOP_INDEX]
    b 9f
_view_lp_iteration:
    ldr x1, [x0, #LOOP_INDEX]
    add x1, x1, #1
    b 9f
_view_lp_remaining:
    ldr x9, [x0, #LOOP_COUNT]
    tbnz x9, #63, 8f
    ldr x10, [x0, #LOOP_INDEX]
    sub x1, x9, x10
    sub x1, x1, #1
    b 9f
_view_lp_count:
    ldr x1, [x0, #LOOP_COUNT]
    tbnz x1, #63, 8f
    b 9f
_view_lp_depth:
    ldr x1, [x0, #LOOP_DEPTH]
    b 9f
_view_lp_first:
    ldr x9, [x0, #LOOP_INDEX]
    cmp x9, #0
    cset x1, eq
    b 7f
_view_lp_last:
    ldr x9, [x0, #LOOP_COUNT]
    ldr x10, [x0, #LOOP_INDEX]
    add x10, x10, #1
    cmp x9, x10
    cset x1, eq
    b 7f
_view_lp_even:                           // iteration (index + 1) is even
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, ne
    b 7f
_view_lp_odd:
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, eq
    b 7f
_view_lp_parent:
    ldr x2, [x0, #LOOP_PARENT]
    cbz x2, 8f
    mov x0, #V_OBJECT
    mov x1, #OBJ_LOOP
    ret
7:  mov x0, #V_BOOL
    mov x2, #0
    ret
8:  mov x0, #V_NULL
    mov x1, #0
    mov x2, #0
    ret
9:  mov x0, #V_INT
    mov x2, #0
    ret
