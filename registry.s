// ============================================================================
//  The view layer's registrations (include/registry.inc): Blade's own
//  directives, the builtin objects View owns ($loop, $attributes, $slot) and
//  the error page. Other modules add directives through their View bridges
//  (Auth/Bridge/View, Session/Bridge/View, Translation/Bridge/View).
//
//  A directive handler is  cursor fn(at_ptr, end)  with the parsed directive
//  in T_dir_tok; the flags give its role in block structure (DK_*, DF_* in
//  view.inc). After an '@' the renderer reads the longest identifier and
//  looks it up case-insensitively; unregistered names are plain text.
// ============================================================================
.include "ingot.inc"

HOOK HOOK_ERROR_PAGE, 0, _view_error_page  /* abort()'s page: errors/<status>.blade.html */
HOOK HOOK_REQUEST_START, 10, _view_reset   /* each request starts with no views, sections, … */
HOOK HOOK_REQUEST_READY, 10, _view_share_defaults  /* View::share(): app_name, platform_* (Command.<arch>.s) */
HOOK HOOK_REQUEST_READY, 1000, _view_share_mark    /* … and whatever other modules shared before: shared data */
COMMAND "view:render", _cmd_view_render    /* ingot view:render <view> (Command.<arch>.s) */

// --- directives ---------------------------------------------------------------
// conditionals
DIRECTIVE "if",            _bd_if,          DK_OPEN
DIRECTIVE "elseif",        _bd_else,        DK_MID
DIRECTIVE "else",          _bd_else,        DK_MID
DIRECTIVE "endif",         _bd_end,         DK_CLOSE
DIRECTIVE "unless",        _bd_unless,      DK_OPEN
DIRECTIVE "endunless",     _bd_end,         DK_CLOSE
DIRECTIVE "isset",         _bd_isset,       DK_OPEN
DIRECTIVE "endisset",      _bd_end,         DK_CLOSE
DIRECTIVE "empty",         _bd_empty,       DK_OPEN|(DK_MID<<DF_ALT_SHIFT)|DF_IF_ARGS
DIRECTIVE "endempty",      _bd_end,         DK_CLOSE
DIRECTIVE "env",           _bd_env,         DK_OPEN
DIRECTIVE "endenv",        _bd_end,         DK_CLOSE
DIRECTIVE "production",    _bd_production,  DK_OPEN
DIRECTIVE "endproduction", _bd_end,         DK_CLOSE
DIRECTIVE "switch",        _bd_switch,      DK_OPEN
DIRECTIVE "case",          _bd_case,        DK_MID
DIRECTIVE "default",       _bd_case,        DK_MID
DIRECTIVE "endswitch",     _bd_endswitch,   DK_CLOSE
// loops
DIRECTIVE "foreach",       _bd_foreach,     DK_OPEN
DIRECTIVE "endforeach",    _bd_loop_end,    DK_CLOSE
DIRECTIVE "forelse",       _bd_forelse,     DK_OPEN
DIRECTIVE "endforelse",    _bd_end,         DK_CLOSE
DIRECTIVE "for",           _bd_for,         DK_OPEN
DIRECTIVE "endfor",        _bd_loop_end,    DK_CLOSE
DIRECTIVE "while",         _bd_while,       DK_OPEN
DIRECTIVE "endwhile",      _bd_loop_end,    DK_CLOSE
DIRECTIVE "break",         _bd_break,       DK_NONE
DIRECTIVE "continue",      _bd_continue,    DK_NONE
// attributes and output
DIRECTIVE "class",         _bd_class,       DK_NONE
DIRECTIVE "style",         _bd_style,       DK_NONE
DIRECTIVE "checked",       _bd_attr,        DK_NONE
DIRECTIVE "selected",      _bd_attr,        DK_NONE
DIRECTIVE "disabled",      _bd_attr,        DK_NONE
DIRECTIVE "readonly",      _bd_attr,        DK_NONE
DIRECTIVE "required",      _bd_attr,        DK_NONE
DIRECTIVE "json",          _bd_json,        DK_NONE
DIRECTIVE "once",          _bd_once,        DK_OPEN
DIRECTIVE "endonce",       _bd_end,         DK_CLOSE
// raw blocks
DIRECTIVE "php",           _bd_php,         DK_RAW|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_NOARGS, "@endphp"
DIRECTIVE "verbatim",      _bd_verbatim,    DK_RAW, "@endverbatim"
// layouts and sections
DIRECTIVE "extends",       _bd_extends,     DK_NONE
DIRECTIVE "section",       _bd_section,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endsection",    _bd_endsection,  DK_CLOSE
DIRECTIVE "stop",          _bd_endsection,  DK_CLOSE
DIRECTIVE "show",          _bd_show,        DK_CLOSE
DIRECTIVE "append",        _bd_append,      DK_CLOSE
DIRECTIVE "overwrite",     _bd_overwrite,   DK_CLOSE
DIRECTIVE "parent",        _bd_parent,      DK_NONE
DIRECTIVE "yield",         _bd_yield,       DK_NONE
DIRECTIVE "hassection",    _bd_has_section, DK_OPEN
DIRECTIVE "sectionmissing", _bd_section_missing, DK_OPEN
DIRECTIVE "fragment",      _bd_end,         DK_OPEN
DIRECTIVE "endfragment",   _bd_end,         DK_CLOSE
// stacks
DIRECTIVE "stack",         _bd_stack,       DK_NONE
DIRECTIVE "push",          _bd_push,        DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endpush",       _bd_endpush,     DK_CLOSE
DIRECTIVE "prepend",       _bd_prepend,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endprepend",    _bd_endprepend,  DK_CLOSE
DIRECTIVE "pushonce",      _bd_push_once,   DK_OPEN
DIRECTIVE "endpushonce",   _bd_endpush,     DK_CLOSE
DIRECTIVE "prependonce",   _bd_push_once,   DK_OPEN
DIRECTIVE "endprependonce", _bd_endprepend, DK_CLOSE
DIRECTIVE "pushif",        _bd_push_if,     DK_OPEN
DIRECTIVE "endpushif",     _bd_endpush,     DK_CLOSE
// includes
DIRECTIVE "include",       _bd_include,     DK_NONE
DIRECTIVE "includeif",     _bd_include,     DK_NONE
DIRECTIVE "includewhen",   _bd_include_when, DK_NONE
DIRECTIVE "includeunless", _bd_include_unless, DK_NONE
DIRECTIVE "includefirst",  _bd_include_first, DK_NONE
DIRECTIVE "each",          _bd_each,        DK_NONE
// components (framework/View/Components.<arch>.s)
DIRECTIVE "props",         _bd_props,       DK_NONE
DIRECTIVE "aware",         _bd_aware,       DK_NONE

// --- builtin objects ------------------------------------------------------------
OBJ_CLASS OBJ_LOOP                                  /* $loop: no string form */
PROP OBJ_LOOP, "index", _lp_index                   /* Loop.<arch>.s */
PROP OBJ_LOOP, "iteration", _lp_iteration
PROP OBJ_LOOP, "remaining", _lp_remaining
PROP OBJ_LOOP, "count", _lp_count
PROP OBJ_LOOP, "first", _lp_first
PROP OBJ_LOOP, "last", _lp_last
PROP OBJ_LOOP, "even", _lp_even
PROP OBJ_LOOP, "odd", _lp_odd
PROP OBJ_LOOP, "depth", _lp_depth
PROP OBJ_LOOP, "parent", _lp_parent

// components (Components.<arch>.s)
OBJ_CLASS OBJ_ATTRS, tostr=_comp_obj_to_str         /* $attributes (ComponentAttributeBag) */
METHOD OBJ_ATTRS, "merge", _am_merge
METHOD OBJ_ATTRS, "class", _am_class
METHOD OBJ_ATTRS, "style", _am_style
METHOD OBJ_ATTRS, "only", _am_only
METHOD OBJ_ATTRS, "except", _am_except
METHOD OBJ_ATTRS, "has", _am_has
METHOD OBJ_ATTRS, "hasAny", _am_has_any
METHOD OBJ_ATTRS, "get", _am_get
METHOD OBJ_ATTRS, "first", _am_first
METHOD OBJ_ATTRS, "whereStartsWith", _am_where_starts_with
METHOD OBJ_ATTRS, "thatStartWith", _am_where_starts_with
METHOD OBJ_ATTRS, "whereDoesntStartWith", _am_where_doesnt_start_with
METHOD OBJ_ATTRS, "prepends", _am_prepends
METHOD OBJ_ATTRS, "isEmpty", _am_is_empty
METHOD OBJ_ATTRS, "isNotEmpty", _am_is_not_empty
METHOD OBJ_ATTRS, "toHtml", _am_to_html
METHOD OBJ_ATTRS, "all", _am_all
METHOD OBJ_ATTRS, "getAttributes", _am_all

OBJ_CLASS OBJ_SLOT, tostr=_comp_obj_to_str          /* $slot, named slots (ComponentSlot) */
PROP OBJ_SLOT, "attributes", _sp_attributes
METHOD OBJ_SLOT, "isEmpty", _sm_is_empty
METHOD OBJ_SLOT, "isNotEmpty", _sm_is_not_empty
METHOD OBJ_SLOT, "toHtml", _sm_to_html

OBJ_CLASS OBJ_APPEND, tostr=_comp_obj_to_str        /* $attributes->prepends(v) */
