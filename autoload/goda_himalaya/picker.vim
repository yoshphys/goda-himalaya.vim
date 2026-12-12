" Shared framework for this plugin's "open a window, pick one line,
" see it close" family of buffers: goda-himalaya-move, goda-himalaya-flagcolor,
" goda-himalaya-action, and anything else built the same way later. Builds
" on top of autoload/goda_himalaya/popup.vim's own title+items rendering;
" adds the window/anchor/callback bookkeeping and keymap binding every
" one of them shares, so a new picker needs no separate dotfiles-side
" wiring to get working <CR>/q at all.
"
" goda-himalaya-switcher is NOT built on this (see below): its own
" selection semantics (an expandable tree, config-driven
" default_action, select() that often does not close the window at
" all) do not fit "hand back the thing under the cursor, then close"
" in any way -- only goda_himalaya#picker#bind_keymaps() (its own <CR>/q,
" see below) is shared with it.

" Binds this buffer's own standard picker keymaps: <CR> calls
" {select_fn_name} (a function name, called by name the same way
" async callbacks are elsewhere in this plugin -- avoids any Funcref/
" string() round-trip fragility), q just :close -- the one pattern
" goda-himalaya-switcher/goda-himalaya-move/goda-himalaya-flagcolor/goda-himalaya-action
" all share. Call this from render() itself (not a dotfiles-side
" FileType autocmd): a new picker then needs zero dotfiles-side
" changes to get working keymaps. A caller needing its own additional
" keymaps (goda-himalaya-switcher's own <C-o>) just nnoremaps them itself
" right after this returns.
function! goda_himalaya#picker#bind_keymaps(select_fn_name) abort
  execute 'nnoremap <buffer> <CR> <Cmd>call ' . a:select_fn_name . '()<CR>'
  nnoremap <buffer> q <Cmd>close<CR>
endfunction

" Shared mechanics for this plugin's "pick one line from a flat list,
" see it close" pickers (goda-himalaya-move, goda-himalaya-flagcolor,
" goda-himalaya-action, and anything else built the same way) -- NOT
" goda-himalaya-switcher, see the file header.
"
" Buffer-local: b:himalaya_picker_items (0-indexed, see
" autoload/goda_himalaya/popup.vim for how that maps onto actual buffer
" lines). Window-local: w:himalaya_picker_anchor (the window
" goda_himalaya#picker#finish() returns to), w:himalaya_picker_callback
" (func(item), called there).

" Opens/reuses {bufname} in the current window, sets {filetype},
" stores {anchor} (default the previous window)/{callback}, and binds
" the standard keymaps (goda_himalaya#picker#bind_keymaps(),
" {select_fn_name} as there). Callers still own drawing the actual
" content (goda_himalaya#picker#render() below, or their own loading
" placeholder while an async fetch is in flight).
function! goda_himalaya#picker#open(bufname, filetype, anchor, callback, select_fn_name) abort
  " Anchored (^...$): bufnr() falls back to a substring match with no
  " exact one (see :help bufname()), and e.g. "himalaya://move" is
  " itself a substring of "himalaya://move/INBOX" -- an unrelated
  " envelope-list buffer of an account actually named "move" -- which
  " would otherwise get mistaken for this one.
  let bufnr = bufnr('^' . a:bufname . '$')
  if bufnr ==# -1
    execute 'edit' fnameescape(a:bufname)
  else
    execute 'buffer' bufnr
  endif
  execute 'setlocal filetype=' . a:filetype
  let w:himalaya_picker_anchor = a:anchor isnot# 0 ? a:anchor : win_getid(winnr('#'))
  let w:himalaya_picker_callback = a:callback
  call goda_himalaya#picker#bind_keymaps(a:select_fn_name)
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
" item here might itself be a plain string (goda-himalaya-flagcolor's own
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
