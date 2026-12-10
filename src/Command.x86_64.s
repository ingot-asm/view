# ============================================================================
#  View's request glue and its command (x86-64 port of Command.arm64.s):
#  the variables every view shares, and `anvil view:render <view>`.
# ============================================================================
.include "ingot.inc"
.include "core/mem.inc"

# Variables every view sees, like View::share() in a service provider
# (HOOK_REQUEST_READY 10; Session/Bridge/View adds $errors at 20, and
# _lang_view_share_mark at 1000 makes them all shared data).
FN _view_share_defaults
    ENTER
    LSTR rdi, "APP_NAME"
    LSTR rsi, "Ingot"
    call _dotenv_env_or
    mov rsi, rax                            # rdx = len already
    LSTR rdi, "app_name"
    call _view_with
    LA rsi, _platform_arch                  # where this binary runs, for the views
    LSTR rdi, "platform_arch"
    call _view_with_cstr
    LA rsi, _platform_os
    LSTR rdi, "platform_os"
    call _view_with_cstr
    LA rsi, _platform_format
    LSTR rdi, "platform_format"
    call _view_with_cstr
    LEAVE

# int _view_cmd_view_render(argc, argv) — `anvil view:render <view>`: render a
# view to stdout, outside any request (View/registry.s). Used by
# View/tests/blade/run.sh; VIEW_PATH can point it at another view root.
# Exit status 1 when the view is missing or rendering fails (status >= 500);
# -1 (the usage) without a view name. The request is a REQ_CLI one: with the
# Session module, the session has the oracle's fixed CSRF token and the
# state in $BLADE_STATE (_session_fake).
FN _view_cmd_view_render
    ENTER MEMJMP_SIZE
    mov rax, -1
    cmp rdi, 3
    jl 9f
    mov rbx, qword ptr [rsi + 16]           # view name (cstr)
    call _core_arena_reset
    call _http_response_reset
    mov edi, HOOK_REQUEST_START             # each module's per-request state
    mov esi, REQ_CLI
    call _core_hooks_run
    mov rdi, rsp
    call _core_mem_catch
    test rax, rax
    jnz 7f
    mov edi, HOOK_REQUEST_READY             # View::share()
    xor esi, esi
    call _core_hooks_run
    mov rdi, rbx
    call _view_make
    call _core_mem_uncatch
    TLDG rdi, T_res_buf
    TLDG rsi, T_res_len
    call _core_print
    xor eax, eax
    cmp qword ptr fs:[T_res_status], 500
    setae al
9:  LEAVE
    # a fatal memory error: PHP's message as the CLI displays it
    # (display_errors=STDOUT); what the view rendered so far was in an
    # output buffer, which PHP discards after running out of memory
    # (php_request_shutdown), so it is dropped here too; exit status 255
7:  LSTR rdi, "\nFatal error: "
    call _core_print_cstr
    call _core_mem_fatal_message
    mov rdi, rax
    mov rsi, rdx
    call _core_print
    LSTR rdi, "\n"
    call _core_print_cstr
    mov eax, 255
    LEAVE

