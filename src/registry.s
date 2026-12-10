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
.include "view.inc"

HOOK HOOK_ERROR_PAGE, 0, _view_error_page  /* abort()'s page: errors/<status>.blade.html */
HOOK HOOK_REQUEST_START, 10, _view_reset   /* each request starts with no views, sections, … */
HOOK HOOK_REQUEST_READY, 10, _view_share_defaults  /* View::share(): app_name, platform_* (Command.<arch>.s) */
HOOK HOOK_REQUEST_READY, 1000, _lang_view_share_mark    /* … and whatever other modules shared before: shared data */
COMMAND "view:render", _view_cmd_view_render    /* anvil view:render <view> (Command.<arch>.s) */

// --- directives ---------------------------------------------------------------
// conditionals
DIRECTIVE "if",            _view_bd_if,          DK_OPEN
DIRECTIVE "elseif",        _view_bd_else,        DK_MID
DIRECTIVE "else",          _view_bd_else,        DK_MID
DIRECTIVE "endif",         _view_bd_end,         DK_CLOSE
DIRECTIVE "unless",        _view_bd_unless,      DK_OPEN
DIRECTIVE "endunless",     _view_bd_end,         DK_CLOSE
DIRECTIVE "isset",         _view_bd_isset,       DK_OPEN
DIRECTIVE "endisset",      _view_bd_end,         DK_CLOSE
DIRECTIVE "empty",         _view_bd_empty,       DK_OPEN|(DK_MID<<DF_ALT_SHIFT)|DF_IF_ARGS
DIRECTIVE "endempty",      _view_bd_end,         DK_CLOSE
DIRECTIVE "env",           _view_bd_env,         DK_OPEN
DIRECTIVE "endenv",        _view_bd_end,         DK_CLOSE
DIRECTIVE "production",    _view_bd_production,  DK_OPEN
DIRECTIVE "endproduction", _view_bd_end,         DK_CLOSE
DIRECTIVE "switch",        _view_bd_switch,      DK_OPEN
DIRECTIVE "case",          _view_bd_case,        DK_MID
DIRECTIVE "default",       _view_bd_case,        DK_MID
DIRECTIVE "endswitch",     _view_bd_endswitch,   DK_CLOSE
// loops
DIRECTIVE "foreach",       _view_bd_foreach,     DK_OPEN
DIRECTIVE "endforeach",    _view_bd_loop_end,    DK_CLOSE
DIRECTIVE "forelse",       _view_bd_forelse,     DK_OPEN
DIRECTIVE "endforelse",    _view_bd_end,         DK_CLOSE
DIRECTIVE "for",           _view_bd_for,         DK_OPEN
DIRECTIVE "endfor",        _view_bd_loop_end,    DK_CLOSE
DIRECTIVE "while",         _view_bd_while,       DK_OPEN
DIRECTIVE "endwhile",      _view_bd_loop_end,    DK_CLOSE
DIRECTIVE "break",         _view_bd_break,       DK_NONE
DIRECTIVE "continue",      _view_bd_continue,    DK_NONE
// attributes and output
DIRECTIVE "class",         _view_bd_class,       DK_NONE
DIRECTIVE "style",         _view_bd_style,       DK_NONE
DIRECTIVE "checked",       _view_bd_attr,        DK_NONE
DIRECTIVE "selected",      _view_bd_attr,        DK_NONE
DIRECTIVE "disabled",      _view_bd_attr,        DK_NONE
DIRECTIVE "readonly",      _view_bd_attr,        DK_NONE
DIRECTIVE "required",      _view_bd_attr,        DK_NONE
DIRECTIVE "json",          _view_bd_json,        DK_NONE
DIRECTIVE "once",          _view_bd_once,        DK_OPEN
DIRECTIVE "endonce",       _view_bd_end,         DK_CLOSE
// raw blocks
DIRECTIVE "php",           _view_bd_php,         DK_RAW|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_NOARGS, "@endphp"
DIRECTIVE "verbatim",      _view_bd_verbatim,    DK_RAW, "@endverbatim"
// layouts and sections
DIRECTIVE "extends",       _view_bd_extends,     DK_NONE
DIRECTIVE "section",       _view_bd_section,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endsection",    _view_bd_endsection,  DK_CLOSE
DIRECTIVE "stop",          _view_bd_endsection,  DK_CLOSE
DIRECTIVE "show",          _view_bd_show,        DK_CLOSE
DIRECTIVE "append",        _view_bd_append,      DK_CLOSE
DIRECTIVE "overwrite",     _view_bd_overwrite,   DK_CLOSE
DIRECTIVE "parent",        _view_bd_parent,      DK_NONE
DIRECTIVE "yield",         _view_bd_yield,       DK_NONE
DIRECTIVE "hassection",    _view_bd_has_section, DK_OPEN
DIRECTIVE "sectionmissing", _view_bd_section_missing, DK_OPEN
DIRECTIVE "fragment",      _view_bd_end,         DK_OPEN
DIRECTIVE "endfragment",   _view_bd_end,         DK_CLOSE
// stacks
DIRECTIVE "stack",         _view_bd_stack,       DK_NONE
DIRECTIVE "push",          _view_bd_push,        DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endpush",       _view_bd_endpush,     DK_CLOSE
DIRECTIVE "prepend",       _view_bd_prepend,     DK_OPEN|(DK_NONE<<DF_ALT_SHIFT)|DF_IF_COMMA
DIRECTIVE "endprepend",    _view_bd_endprepend,  DK_CLOSE
DIRECTIVE "pushonce",      _view_bd_push_once,   DK_OPEN
DIRECTIVE "endpushonce",   _view_bd_endpush,     DK_CLOSE
DIRECTIVE "prependonce",   _view_bd_push_once,   DK_OPEN
DIRECTIVE "endprependonce", _view_bd_endprepend, DK_CLOSE
DIRECTIVE "pushif",        _view_bd_push_if,     DK_OPEN
DIRECTIVE "endpushif",     _view_bd_endpush,     DK_CLOSE
// includes
DIRECTIVE "include",       _view_bd_include,     DK_NONE
DIRECTIVE "includeif",     _view_bd_include,     DK_NONE
DIRECTIVE "includewhen",   _view_bd_include_when, DK_NONE
DIRECTIVE "includeunless", _view_bd_include_unless, DK_NONE
DIRECTIVE "includefirst",  _view_bd_include_first, DK_NONE
DIRECTIVE "each",          _view_bd_each,        DK_NONE
// components (framework/View/Components.<arch>.s)
DIRECTIVE "props",         _view_bd_props,       DK_NONE
DIRECTIVE "aware",         _view_bd_aware,       DK_NONE

// --- builtin objects ------------------------------------------------------------
OBJ_CLASS OBJ_LOOP                                  /* $loop: no string form */
PROP OBJ_LOOP, "index", _view_lp_index                   /* Loop.<arch>.s */
PROP OBJ_LOOP, "iteration", _view_lp_iteration
PROP OBJ_LOOP, "remaining", _view_lp_remaining
PROP OBJ_LOOP, "count", _view_lp_count
PROP OBJ_LOOP, "first", _view_lp_first
PROP OBJ_LOOP, "last", _view_lp_last
PROP OBJ_LOOP, "even", _view_lp_even
PROP OBJ_LOOP, "odd", _view_lp_odd
PROP OBJ_LOOP, "depth", _view_lp_depth
PROP OBJ_LOOP, "parent", _view_lp_parent

// components (Components.<arch>.s)
OBJ_CLASS OBJ_ATTRS, tostr=_view_comp_obj_to_str         /* $attributes (ComponentAttributeBag) */
METHOD OBJ_ATTRS, "merge", _view_am_merge
METHOD OBJ_ATTRS, "class", _view_am_class
METHOD OBJ_ATTRS, "style", _view_am_style
METHOD OBJ_ATTRS, "only", _view_am_only
METHOD OBJ_ATTRS, "except", _view_am_except
METHOD OBJ_ATTRS, "has", _view_am_has
METHOD OBJ_ATTRS, "hasAny", _view_am_has_any
METHOD OBJ_ATTRS, "get", _view_am_get
METHOD OBJ_ATTRS, "first", _view_am_first
METHOD OBJ_ATTRS, "whereStartsWith", _view_am_where_starts_with
METHOD OBJ_ATTRS, "thatStartWith", _view_am_where_starts_with
METHOD OBJ_ATTRS, "whereDoesntStartWith", _view_am_where_doesnt_start_with
METHOD OBJ_ATTRS, "prepends", _view_am_prepends
METHOD OBJ_ATTRS, "isEmpty", _view_am_is_empty
METHOD OBJ_ATTRS, "isNotEmpty", _view_am_is_not_empty
METHOD OBJ_ATTRS, "toHtml", _view_am_to_html
METHOD OBJ_ATTRS, "all", _view_am_all
METHOD OBJ_ATTRS, "getAttributes", _view_am_all

OBJ_CLASS OBJ_SLOT, tostr=_view_comp_obj_to_str          /* $slot, named slots (ComponentSlot) */
PROP OBJ_SLOT, "attributes", _view_sp_attributes
METHOD OBJ_SLOT, "isEmpty", _view_sm_is_empty
METHOD OBJ_SLOT, "isNotEmpty", _view_sm_is_not_empty
METHOD OBJ_SLOT, "toHtml", _view_sm_to_html

OBJ_CLASS OBJ_APPEND, tostr=_view_comp_obj_to_str        /* $attributes->prepends(v) */
