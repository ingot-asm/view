// ============================================================================
//  view/tvars.inc — per-thread state of View: Blade, components, $loop; T_dir_tok is the directive API's (view.inc).
//  TVAR name, size[, align]: one copy per thread at context + T<name> (zero at
//  thread start). The build merges the selected modules' files, in layer
//  order, into build/<target>/tvars.inc (tools/modules.sh): scalars (no
//  align argument) first, so TLDG/TSTG reach them, then the arrays.
//  Line-start // comments and trailing /* */ comments only.
// ============================================================================
TVAR _comp_top, 8
TVAR _comp_cur_top, 8
TVAR _current_loop, 8
TVAR _view_depth, 8
TVAR _sections_arr, 8
TVAR _pushes_arr, 8
TVAR _prepends_arr, 8
TVAR _cap_top, 8
TVAR _render_count, 8
TVAR _pending_ext, 16
TVAR _last_tag_end, 8
TVAR _view_root, 8
TVAR _view_root_len, 8
TVAR _ctl_top, 8
TVAR _ctl_base, 8
TVAR _view_file_count, 8
TVAR _once_count, 8
TVAR _ctag, 48, 16
TVAR _dir_tok, 56, 16
TVAR _comp_stack, 512, 16
TVAR _comp_cur, 256, 16
TVAR _view_path_buf, 512, 16
TVAR _cap_stack, 1536, 16
TVAR _once_keys, 2048, 16
TVAR _view_files, 3072, 16
TVAR _ctl_stack, 7168, 16
