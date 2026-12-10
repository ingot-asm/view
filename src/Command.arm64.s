// ============================================================================
//  View's request glue and its command: the variables every view shares,
//  and `anvil view:render <view>`.
// ============================================================================
.include "ingot.inc"
.include "core/mem.inc"

// Variables every view sees, like View::share() in a service provider
// (HOOK_REQUEST_READY 10; Session/Bridge/View adds $errors at 20, and
// _lang_view_share_mark at 1000 makes them all shared data).
FN _view_share_defaults
    ENTER
    LSTR x0, "APP_NAME"
    LSTR x1, "Ingot"
    bl _dotenv_env_or
    mov x2, x1
    mov x1, x0
    LSTR x0, "app_name"
    bl _view_with
    LA x1, _platform_arch           // where this binary runs, for the views
    LSTR x0, "platform_arch"
    bl _view_with_cstr
    LA x1, _platform_os
    LSTR x0, "platform_os"
    bl _view_with_cstr
    LA x1, _platform_format
    LSTR x0, "platform_format"
    bl _view_with_cstr
    LEAVE

// int _view_cmd_view_render(argc, argv) — `anvil view:render <view>`: render a
// view to stdout, outside any request (View/registry.s). Used by
// View/tests/blade/run.sh; VIEW_PATH can point it at another view root.
// Exit status 1 when the view is missing or rendering fails (status >= 500);
// -1 (the usage) without a view name. The request is a REQ_CLI one: with the
// Session module, the session has the oracle's fixed CSRF token and the
// state in $BLADE_STATE (_session_fake).
FN _view_cmd_view_render
    ENTER
    sub sp, sp, #MEMJMP_SIZE
    mov x9, x0
    mov x0, #-1
    cmp x9, #3
    b.lt 9f
    ldr x19, [x1, #16]              // view name (cstr)
    bl _core_arena_reset
    bl _http_response_reset
    mov x0, #HOOK_REQUEST_START     // each module's per-request state
    mov x1, #REQ_CLI
    bl _core_hooks_run
    mov x0, sp
    bl _core_mem_catch
    cbnz x0, 7f
    mov x0, #HOOK_REQUEST_READY     // View::share()
    mov x1, #0
    bl _core_hooks_run
    mov x0, x19
    bl _view_make
    bl _core_mem_uncatch
    TLDG x0, T_res_buf
    TLDG x1, T_res_len
    bl _core_print
    TLDG x9, T_res_status
    cmp x9, #500
    cset x0, hs
    b 9f
    // a fatal memory error: PHP's message as the CLI displays it
    // (display_errors=STDOUT); what the view rendered so far was in an
    // output buffer, which PHP discards after running out of memory
    // (php_request_shutdown), so it is dropped here too; exit status 255
7:  LSTR x0, "\nFatal error: "
    bl _core_print_cstr
    bl _core_mem_fatal_message
    bl _core_print
    LSTR x0, "\n"
    bl _core_print_cstr
    mov x0, #255
9:  add sp, sp, #MEMJMP_SIZE
    LEAVE

