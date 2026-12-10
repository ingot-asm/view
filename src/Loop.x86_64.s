# ============================================================================
#  $loop — the builtin loop object's properties (OBJ_LOOP, instance = LOOP*),
#  registered as PROP records in View/registry.s. Leaf getters: (t,a,b) fn(LOOP*).
# ============================================================================
.include "ingot.inc"

.globl _view_lp_index, _view_lp_iteration, _view_lp_remaining, _view_lp_count, _view_lp_depth
.globl _view_lp_first, _view_lp_last, _view_lp_even, _view_lp_odd, _view_lp_parent
SECTION_TEXT
.p2align 2
_view_lp_index:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    jmp 9f
_view_lp_iteration:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    inc rdx
    jmp 9f
_view_lp_remaining:
    mov rax, qword ptr [rdi + LOOP_COUNT]
    test rax, rax
    js 8f
    sub rax, qword ptr [rdi + LOOP_INDEX]
    lea rdx, [rax - 1]
    jmp 9f
_view_lp_count:
    mov rdx, qword ptr [rdi + LOOP_COUNT]
    test rdx, rdx
    js 8f
    jmp 9f
_view_lp_depth:
    mov rdx, qword ptr [rdi + LOOP_DEPTH]
    jmp 9f
_view_lp_first:
    xor edx, edx
    cmp qword ptr [rdi + LOOP_INDEX], 0
    sete dl
    jmp 7f
_view_lp_last:
    mov rax, qword ptr [rdi + LOOP_INDEX]
    inc rax
    xor edx, edx
    cmp qword ptr [rdi + LOOP_COUNT], rax
    sete dl
    jmp 7f
_view_lp_even:                           # iteration (index + 1) is even
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    and edx, 1
    jmp 7f
_view_lp_odd:
    mov rdx, qword ptr [rdi + LOOP_INDEX]
    and edx, 1
    xor edx, 1
    jmp 7f
_view_lp_parent:
    mov rcx, qword ptr [rdi + LOOP_PARENT]
    test rcx, rcx
    jz 8f
    mov eax, V_OBJECT
    mov edx, OBJ_LOOP
    ret
7:  mov eax, V_BOOL
    xor ecx, ecx
    ret
8:  xor eax, eax
    xor edx, edx
    xor ecx, ecx
    ret
9:  mov eax, V_INT
    xor ecx, ecx
    ret
