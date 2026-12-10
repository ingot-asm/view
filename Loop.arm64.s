// ============================================================================
//  $loop — the builtin loop object's properties (OBJ_LOOP, instance = LOOP*),
//  registered as PROP records in View/registry.s. Leaf getters: (t,a,b) fn(LOOP*).
// ============================================================================
.include "ingot.inc"

.globl _lp_index, _lp_iteration, _lp_remaining, _lp_count, _lp_depth
.globl _lp_first, _lp_last, _lp_even, _lp_odd, _lp_parent
SECTION_TEXT
.p2align 2
_lp_index:
    ldr x1, [x0, #LOOP_INDEX]
    b 9f
_lp_iteration:
    ldr x1, [x0, #LOOP_INDEX]
    add x1, x1, #1
    b 9f
_lp_remaining:
    ldr x9, [x0, #LOOP_COUNT]
    tbnz x9, #63, 8f
    ldr x10, [x0, #LOOP_INDEX]
    sub x1, x9, x10
    sub x1, x1, #1
    b 9f
_lp_count:
    ldr x1, [x0, #LOOP_COUNT]
    tbnz x1, #63, 8f
    b 9f
_lp_depth:
    ldr x1, [x0, #LOOP_DEPTH]
    b 9f
_lp_first:
    ldr x9, [x0, #LOOP_INDEX]
    cmp x9, #0
    cset x1, eq
    b 7f
_lp_last:
    ldr x9, [x0, #LOOP_COUNT]
    ldr x10, [x0, #LOOP_INDEX]
    add x10, x10, #1
    cmp x9, x10
    cset x1, eq
    b 7f
_lp_even:                           // iteration (index + 1) is even
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, ne
    b 7f
_lp_odd:
    ldr x9, [x0, #LOOP_INDEX]
    tst x9, #1
    cset x1, eq
    b 7f
_lp_parent:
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
