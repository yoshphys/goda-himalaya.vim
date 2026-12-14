" Shared rendering for this plugin's "pick one line, see it close"
" family of buffers (the account picker, the move-target picker, and anything
" later built the same way): a fixed line 1, {title}, that is never
" itself an item -- highlighted distinctly (GodaHimalayaPopupTitle, linked
" by default to Pmenu, the completion popup menu's own background;
" override it in the user's own config to change that) so it reads as
" this buffer's own chrome rather than something to select -- then the
" real items below it. The highlight itself is applied with matchadd(),
" not :syntax match: a :syntax-based highlight can quietly stop
" rendering once something elsewhere (a lazily-loaded syntax/treesitter
" plugin, a colorscheme reload, ...) re-triggers this buffer's own
" FileType/Syntax handling, since nothing re-applies a :syntax match
" afterward; matchadd()'s own match lives on the window directly,
" independent of 'syntax' or any such event, so there is nothing later
" to silently undo it. Callers keep their own item list 0-indexed
" exactly as if line 1 did not exist; goda_himalaya#popup#index()/item()/
" goto() below are the one place the "+1 line for the title" offset
" actually lives.
"
" goda_himalaya#popup#render()/index()/item()/goto() below render into
" whatever buffer is current; they manage no window of their own, same
" as everything else in this plugin (see goda-himalaya-account-picker's own file
" header). goda_himalaya#popup#open() below is the one exception: the
" shared singleton window THIS family of buffers takes turns occupying
" (see its own doc comment).

" (Re-)draws the current buffer: {title} on line 1, then {lines} (or
" [{empty_placeholder}] if empty, default '(none)' -- a caller
" deliberately rendering a still-loading, not-really-empty list (e.g.
" the move-target picker before its background fetch lands) passes
" '' here instead, to leave {title} as the last line rather than assert
" "there is nothing to pick" while that is still unknown; a trailing
" spinner (goda_himalaya#spinner#start_trailing()) right after it then reads
" naturally as "loading", not as a second, contradictory empty-list
" line), nomodifiable. Does not move the cursor -- callers position it
" with goda_himalaya#popup#goto() afterward. Clears every match already set
" in the current window first (matchadd()'s own matches are
" window-local, not buffer-local, but this buffer only ever occupies a
" window of its own kind -- see the file header -- so nothing else's
" matches are lost by this).
function! goda_himalaya#popup#render(title, lines, empty_placeholder = '(none)') abort
  setlocal modifiable
  silent %delete _
  let body = empty(a:lines) ? (empty(a:empty_placeholder) ? [] : [a:empty_placeholder]) : a:lines
  call append(0, [a:title] + body)
  silent $delete _
  setlocal nomodifiable
  let &l:modified = 0
  highlight default link GodaHimalayaPopupTitle Pmenu
  call clearmatches()
  call matchadd('GodaHimalayaPopupTitle', '\%1l.*')
endfunction

" The cursor's own 0-based index into this buffer's item list (line 2
" is index 0, ...), or -1 on the title line itself (line 1) or past the
" last rendered line.
function! goda_himalaya#popup#index() abort
  let idx = line('.') - 2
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
  call cursor(a:idx + 2, 1)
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
