" Shared rendering for this plugin's "pick one line, see it close"
" family of buffers (the account picker, the move-target picker, and anything
" later built the same way): the header every buffer of this plugin
" carries (see autoload/goda_himalaya/header.vim), tagged {title}, then the
" real items. Callers keep their own item list 0-indexed whether or not
" the header takes a line of the buffer ('buffer' mode);
" goda_himalaya#popup#index()/item()/goto() below are the one place that
" offset is applied.
"
" goda_himalaya#popup#render()/index()/item()/goto() below render into
" whatever buffer is current; they manage no window of their own, same
" as everything else in this plugin (see goda-himalaya-account-picker's own file
" header). goda_himalaya#popup#open() below is the one exception: the
" shared singleton window THIS family of buffers takes turns occupying
" (see its own doc comment).

" (Re-)draws the current buffer: {title} in the header, then {lines} (or
" [{empty_placeholder}] if empty, default '(none)' -- a caller
" deliberately rendering a still-loading, not-really-empty list (e.g.
" the move-target picker before its background fetch lands) passes
" '' here instead, rather than assert "there is nothing to pick" while that
" is still unknown; the header's own "loading..." status says the rest),
" nomodifiable. Does not move the cursor -- callers position it
" with goda_himalaya#popup#goto() afterward. Clears every match already set
" in the current window, so that a caller's own matchadd() (the account
" picker's badges, say) starts from nothing (matchadd()'s own matches are
" window-local, not buffer-local, but this buffer only ever occupies a
" window of its own kind -- see the file header -- so nothing else's
" matches are lost by this).
function! goda_himalaya#popup#render(title, lines, empty_placeholder = '(none)') abort
  let body = empty(a:lines) ? (empty(a:empty_placeholder) ? [] : [a:empty_placeholder]) : a:lines
  setlocal nomodifiable
  call setbufvar(bufnr('%'), 'himalaya_header_tag', a:title)
  call goda_himalaya#header#replace(bufnr('%'), body)
  call clearmatches()
endfunction

" The cursor's own 0-based index into this buffer's item list (the line
" below the header is index 0, ...), or -1 on the header line itself.
function! goda_himalaya#popup#index() abort
  let idx = line('.') - 1 - goda_himalaya#header#lines()
  return idx >= 0 ? idx : -1
endfunction

" {items}[goda_himalaya#popup#index()], or {} if the cursor is not on one
" (the title line, or {items} has nothing there, e.g. an empty list
" rendered as "(none)").
function! goda_himalaya#popup#item(items) abort
  let idx = goda_himalaya#popup#index()
  return idx >= 0 ? get(a:items, idx, {}) : {}
endfunction

" Moves the cursor onto {idx}'s own line (the inverse of
" goda_himalaya#popup#index()).
function! goda_himalaya#popup#goto(idx) abort
  call cursor(a:idx + 1 + goda_himalaya#header#lines(), 1)
endfunction

" All of this plugin's own "pick one line, see it close" buffers (the
" account picker, the move-target picker, the action menu, and anything
" later built the same way -- NOT the search window, a horizontal
" split rather than this shared singleton, see goda-himalaya-search's own
" file header) take turns occupying the exact same ONE window: opening
" a second kind while one is already open replaces it rather than
" stacking a second window, and pressing whatever key opens the one
" already showing again just closes it (toggle). s:popup below tracks
" which one, if any, currently holds it.
"
" This is the one function in this module that manages a window: how
" that window actually gets created (floating on Neovim, a plain split
" on Vim, its size/position, ...) is not this module's concern at all
" -- {OpenWindow} (a func(anchor), {anchor} being whatever window was
" current just before this call) is the caller's own job to supply
" (see the README's own configuration example for one way to write
" one), called only when a genuinely new window is needed, and
" expected to leave that new window current when it returns (this
" function captures win_getid() right after, not {OpenWindow}'s own
" return value). {Render} (a func(anchor)) then draws into it via
" goda_himalaya#popup#render() above, the same {anchor} in hand to
" reach back into whatever window this was opened from (e.g.
" goda-himalaya-account-picker's own expand()/jump_to_child(), or an action
" menu's own Action() running back in it).
let s:popup = #{winid: -1, kind: ''}

function! goda_himalaya#popup#open(kind, OpenWindow, Render) abort
  if s:popup.winid != -1 && !empty(getwininfo(s:popup.winid))
    let was_showing = s:popup.kind
    call win_execute(s:popup.winid, 'close')
    let s:popup = #{winid: -1, kind: ''}
    if was_showing ==# a:kind
      return
    endif
  endif
  let anchor = win_getid()
  call a:OpenWindow(anchor)
  let s:popup = #{winid: win_getid(), kind: a:kind}
  call a:Render(anchor)
endfunction
