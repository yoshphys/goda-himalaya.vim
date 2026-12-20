" Shared framework for this plugin's "open a window, pick one line,
" see it close" family of buffers: goda-himalaya-destination-picker,
" goda-himalaya-flag-picker, goda-himalaya-sender-picker,
" goda-himalaya-action-picker, and anything else built the same way later. Builds on top of
" autoload/goda_himalaya/popup.vim's own title+items rendering; adds the
" window/anchor/callback bookkeeping every one of them shares.
"
" Keymaps: <CR> and q are bound for you (goda_himalaya#picker#bind_keymaps()),
" so a picker is usable the moment it opens and config-driven behaviour that
" hangs off select() -- goda-himalaya-account-picker's own {default_action} --
" works without any wiring. Everything beyond those two is yours to bind, as
" everywhere else in this plugin.
"
" They are overridable. Every picker filetype is named
" goda-himalaya-{what}-picker, so one FileType autocmd can rebind the whole
" family at once (see |goda-himalaya-picker|), and the binding below happens
" BEFORE 'filetype' is set -- so that autocmd runs last and wins. Setting
" 'filetype' to the same value fires FileType again, so an override survives a
" reused picker buffer too. The anchor and the callback are in place by then
" as well.
"
" goda-himalaya-account-picker is NOT built on this (see
" autoload/goda_himalaya/account_picker.vim's own file header): its own selection
" semantics (an expandable tree, config-driven default_action, select() that
" often does not close the window at all) do not fit "hand back the thing
" under the cursor, then close" in any way.

" Binds the two keymaps every picker shares: <CR> calls {select_fn_name} (a
" function name, called by name the same way async callbacks are elsewhere in
" this plugin -- avoids any Funcref/string() round-trip fragility), q just
" :close. Call this from render()/open() BEFORE setting 'filetype', never from
" a FileType autocmd: a picker is then working as soon as it opens, while the
" user's own FileType autocmd still runs afterwards and can override either
" key (see the file header).
function! goda_himalaya#picker#bind_keymaps(select_fn_name) abort
  execute 'nnoremap <buffer> <CR> <Cmd>call ' . a:select_fn_name . '()<CR>'
  nnoremap <buffer> q <Cmd>close<CR>
endfunction

" The buffer options every goda-himalaya-*-picker filetype shares, and the
" b:undo_ftplugin to match. Called from each ftplugin/goda-himalaya-*-picker.vim:
" they were byte-identical apart from their header comments, so they
" delegate here rather than drift apart. Keymaps are NOT set here: they are
" bound from render()/open() instead, before 'filetype' is set, so that a
" FileType autocmd can override them (see the file header).
function! goda_himalaya#picker#ftplugin() abort
  setlocal buftype=nofile
  setlocal bufhidden=wipe
  setlocal noswapfile
  setlocal nomodifiable
  setlocal nowrap
  setlocal nonumber norelativenumber
  setlocal cursorline

  let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable<'
        \ . ' wrap< number< relativenumber< cursorline<'
endfunction

" Shared mechanics for this plugin's "pick one line from a flat list,
" see it close" pickers (goda-himalaya-destination-picker,
" goda-himalaya-flag-picker, goda-himalaya-sender-picker,
" goda-himalaya-action-picker, and anything else built the same way) -- NOT goda-himalaya-account-picker, see the file
" header.
"
" Buffer-local: b:himalaya_picker_items (0-indexed, see
" autoload/goda_himalaya/popup.vim for how that maps onto actual buffer
" lines). Window-local: w:himalaya_picker_anchor (the window
" goda_himalaya#picker#finish() returns to), w:himalaya_picker_callback
" (func(item), called there).

" Opens/reuses {bufname} in the current window, stores {anchor} (default the
" previous window)/{callback}, binds the shared keymaps
" (goda_himalaya#picker#bind_keymaps(), {select_fn_name} as there) and sets
" {filetype} last of all (see the file header). Callers still own drawing the
" actual content (goda_himalaya#picker#render() below, or their own loading
" placeholder while an async fetch is in flight).
function! goda_himalaya#picker#open(bufname, filetype, anchor, callback, select_fn_name) abort
  " Anchored (^...$): bufnr() falls back to a substring match with no
  " exact one (see :help bufname()), and e.g. "goda-himalaya://move" is
  " itself a substring of "goda-himalaya://move/INBOX" -- an unrelated
  " envelope-list buffer of an account actually named "move" -- which
  " would otherwise get mistaken for this one.
  let bufnr = bufnr('^' . a:bufname . '$')
  if bufnr ==# -1
    execute 'edit' fnameescape(a:bufname)
  else
    execute 'buffer' bufnr
  endif
  let w:himalaya_picker_anchor = a:anchor isnot# 0 ? a:anchor : win_getid(winnr('#'))
  let w:himalaya_picker_callback = a:callback
  call goda_himalaya#picker#bind_keymaps(a:select_fn_name)
  execute 'setlocal filetype=' . a:filetype
endfunction

" Renders {title}/{items} (goda_himalaya#popup#render() under it, optional
" {empty_placeholder} forwarded verbatim -- see its own doc comment),
" storing {items} for goda_himalaya#picker#current() to read back.
" {Format}: a func(item) -> this item's own display line.
function! goda_himalaya#picker#render(title, items, Format, empty_placeholder = '(none)') abort
  let b:himalaya_picker_items = a:items
  call goda_himalaya#popup#render(a:title,
        \ map(copy(a:items), {_, i -> a:Format(i)}), a:empty_placeholder)
endfunction

" The item under the cursor, or v:null if none (the title line, or an empty
" list) -- v:null rather than goda_himalaya#popup#item()'s own {} sentinel: an
" item here might itself be a plain string (goda-himalaya-flag-picker's own
" color names), not always a dict, so {} cannot double as "nothing here"
" without also colliding with a genuinely empty dict item.
function! goda_himalaya#picker#current() abort
  if !exists('b:himalaya_picker_items')
    return v:null
  endif
  let idx = goda_himalaya#popup#index()
  return idx >= 0 ? get(b:himalaya_picker_items, idx, v:null) : v:null
endfunction

" Closes this window, returns to its own anchor window, and calls its
" own callback there with {item}. No-op (with a message) if the
" anchor window is gone.
function! goda_himalaya#picker#finish(item) abort
  let anchor = w:himalaya_picker_anchor
  " Vim requires a :let-assigned Funcref variable's name to start with
  " a capital letter.
  let Callback = w:himalaya_picker_callback
  close
  if win_gotoid(anchor) ==# 0
    echomsg 'himalaya: the window this picker was opened from is gone'
    return
  endif
  call Callback(a:item)
endfunction
