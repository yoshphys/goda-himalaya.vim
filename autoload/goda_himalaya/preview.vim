" A toggleable preview split for a goda-himalaya-envelope/goda-himalaya-mailbox
" list buffer: shows the readable body of whatever envelope is under
" the cursor, updating live as the cursor moves (debounced), WITHOUT
" marking it seen. This is a passive "just looking" view, unlike
" goda-himalaya-read (an explicit "I am reading this" action: marks seen,
" supports the raw/detail toggle, next()/prev()) -- closer in spirit to
" goda-himalaya-finder's own preview pane, whose debounce/cache/scroll
" mechanics this mirrors (autoload/goda_himalaya/finder.vim), just scoped to
" a list buffer's own window instead of a dedicated tab.
"
" Every function below assumes the list buffer's own window is current
" when called -- true when bound as a buffer-local keymap, which is
" the only way these are meant to be invoked directly. The one
" exception is the
" debounced render itself, which re-validates both windows by id once
" the timer actually fires, since the cursor (or the window layout
" entirely) may have moved on by then.
"
" g:goda_himalaya#preview_split: which side of the list window a fresh
" preview opens on -- 'below' (default), 'above', 'left', or 'right'.
"
" Buffer-local state, on the LIST buffer (envelope/mailbox), not on the
" preview buffer itself: b:himalaya_preview_winid (unset/invalid means
" "no preview open" -- re-validated with win_id2win() everywhere,
" rather than trusting the variable's mere existence, so closing the
" preview window by any other means, e.g. a bare :close or a "q"
" mapped directly in it, needs no explicit teardown on this side);
" b:himalaya_preview_cache ({"account\x01mailbox\x01id": msg});
" b:himalaya_preview_timer (the debounce timer id).

function! s:preview_winid() abort
  return get(b:, 'himalaya_preview_winid', 0)
endfunction

function! s:preview_open() abort
  return win_id2win(s:preview_winid()) !=# 0
endfunction

" Whether THIS list window currently has a preview open -- for a
" <C-u>/<C-d> binding to decide whether to scroll it or fall back to a
" plain page up/down in the list itself.
function! goda_himalaya#preview#active() abort
  return s:preview_open()
endfunction

" Closes {bufnr}'s own attached preview window, if it has one open --
" meant for
" ftplugin/goda-himalaya-envelope.vim's/autoload/goda_himalaya/mailbox.vim's
" own BufWipeout/BufDelete autocmd, so a preview pane never outlives
" the list view it belongs to (bufhidden=hide means merely switching
" away from, or hiding, {bufnr} leaves it -- and so this -- alone;
" only it actually being wiped or deleted should take the preview down
" with it).
"
" Wiping {bufnr} out of its own window already closes THAT window on
" its own, confirmed empirically (plain Vim behaviour, not something
" this plugin does): a window whose own buffer just got wiped is
" closed outright rather than left showing some empty buffer, as long
" as another window exists. Which means that by the time this runs,
" the preview window can end up being the only one left in its tab --
" closing it then would error (E444), since Vim never allows a tab to
" reach zero windows; the best this can still do there is empty it
" out (:enew) instead, so it at least stops showing content for a
" list view that is now gone.
function! goda_himalaya#preview#close_for(bufnr) abort
  let winid = getbufvar(a:bufnr, 'himalaya_preview_winid', 0)
  if win_id2win(winid) ==# 0
    return
  endif
  " BufDelete and BufWipeout both fire for one :bwipeout (see
  " ftplugin/goda-himalaya-envelope.vim's/autoload/goda_himalaya/mailbox.vim's
  " own autocmd, registered on both), so this runs twice per buffer
  " destruction. Clearing the bufvar right away makes the second call a
  " plain no-op (win_id2win(0) is always 0) instead of re-running the
  " E444 fallback below a second time, which would otherwise :enew the
  " SAME window again and abandon the first :enew's own buffer as an
  " orphaned, unlisted "[No Name]" one.
  call setbufvar(a:bufnr, 'himalaya_preview_winid', 0)
  try
    call win_execute(winid, 'close')
  catch /E444:/
    call win_execute(winid, 'enew')
  endtry
endfunction

" {list_winid}'s own currently selected envelope, without needing to
" make it current -- the same (bufnr, idx)-explicit style
" goda_himalaya#envelope#mark_seen_locally()/goda_himalaya#mailbox#mark_seen_locally()
" already use for exactly this reason (this runs from a debounce timer
" callback, by which point the list window may no longer be current,
" or even still be the window last active when schedule() was called).
" Mirrors goda_himalaya#envelope#current()/goda_himalaya#mailbox#current()'s own
" guards (filetype, spinner-active) exactly, just read via getbufvar()
" instead of requiring currentness. Returns {} (nothing to preview) if
" {list_winid} is gone, is not actually a goda-himalaya-envelope/
" goda-himalaya-mailbox window, or its own spinner/frozen-error placeholder
" is showing -- otherwise {ft, account, mailbox, envelope}. {account}/
" {mailbox} are resolved per filetype, NOT read off the envelope
" itself: a plain goda-himalaya-envelope row carries neither of its own (see
" autoload/goda_himalaya/read.vim's s:jump(), the same split for the same
" reason) -- only goda-himalaya-mailbox's own merged-view rows do.
function! s:target_at(list_winid) abort
  if win_id2win(a:list_winid) ==# 0
    return {}
  endif
  let bufnr = winbufnr(a:list_winid)
  let ft = getbufvar(bufnr, '&filetype')
  if ft ==# 'goda-himalaya-envelope'
    if getbufvar(bufnr, 'himalaya_spinner_active', v:false)
      return {}
    endif
  elseif ft ==# 'goda-himalaya-mailbox'
    if getbufvar(bufnr, 'himalaya_mailbox_spinner_active', v:false)
      return {}
    endif
  else
    return {}
  endif
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes', [])
  let envelope = get(envelopes, line('.', a:list_winid) - 1, {})
  if empty(envelope)
    return {}
  endif
  let account = ft ==# 'goda-himalaya-mailbox' ? envelope.account : getbufvar(bufnr, 'himalaya_account')
  let mailbox = ft ==# 'goda-himalaya-mailbox' ? envelope.mailbox : getbufvar(bufnr, 'himalaya_mailbox')
  return #{account: account, mailbox: mailbox, envelope: envelope}
endfunction

function! s:split_command() abort
  let dir = get(g:, 'goda_himalaya#preview_split', 'below')
  if dir ==# 'above'
    return 'aboveleft new'
  elseif dir ==# 'left'
    return 'aboveleft vnew'
  elseif dir ==# 'right'
    return 'belowright vnew'
  endif
  return 'belowright new'
endfunction

function! s:setup_preview_buffer(list_bufnr) abort
  silent! execute 'file' fnameescape('goda-himalaya-preview://' . a:list_bufnr)
  setlocal filetype=goda-himalaya-preview
endfunction

" Opens a fresh preview split (g:goda_himalaya#preview_split) for this list
" window if none is open yet, or closes the existing one otherwise.
" Leaves the list window itself current either way.
function! goda_himalaya#preview#toggle() abort
  if s:preview_open()
    call win_execute(s:preview_winid(), 'close')
    return
  endif
  let list_winid = win_getid()
  let list_bufnr = bufnr('%')
  execute s:split_command()
  let preview_winid = win_getid()
  call s:setup_preview_buffer(list_bufnr)
  call win_gotoid(list_winid)
  let b:himalaya_preview_winid = preview_winid
  let b:himalaya_preview_cache = get(b:, 'himalaya_preview_cache', {})
  call goda_himalaya#preview#schedule()
endfunction

" Debounces the preview fetch (goda_himalaya#readable() shells out to
" himalaya): restarts a short timer on every call, so moving the
" cursor around only ever fetches for wherever it settles. No-op if
" this list window has no preview open at all -- cheap, so safe to
" call unconditionally from CursorMoved.
function! goda_himalaya#preview#schedule() abort
  if !s:preview_open()
    return
  endif
  let list_winid = win_getid()
  let preview_winid = s:preview_winid()
  if exists('b:himalaya_preview_timer')
    call timer_stop(b:himalaya_preview_timer)
  endif
  let b:himalaya_preview_timer = timer_start(120, {-> s:render(list_winid, preview_winid)})
endfunction

" Timer callback: re-validates both windows by id before doing
" anything, since the cursor may have moved the list window elsewhere
" entirely (or both windows may be gone) by the time this actually
" fires.
function! s:render(list_winid, preview_winid) abort
  if win_id2win(a:list_winid) ==# 0 || win_id2win(a:preview_winid) ==# 0
    return
  endif
  let target = s:target_at(a:list_winid)
  let preview_bufnr = winbufnr(a:preview_winid)
  if empty(target)
    call s:set_preview_lines(preview_bufnr, ['(nothing selected)'])
  else
    let list_bufnr = winbufnr(a:list_winid)
    let cache = getbufvar(list_bufnr, 'himalaya_preview_cache', {})
    let key = target.account . "\x01" . target.mailbox . "\x01" . target.envelope.id
    if has_key(cache, key)
      let msg = cache[key]
    else
      let msg = goda_himalaya#readable(target.account, target.mailbox, target.envelope.id, v:false)
      " Only a SUCCESSFUL fetch is worth caching: goda_himalaya#readable()
      " returns {} on error (the same convention goda_himalaya#format_readable()
      " already turns into a "(failed to load this message)" line
      " below), and caching that would keep showing the failure forever
      " for this {key}, even past a transient error, until this list
      " buffer itself is wiped.
      if !empty(msg)
        let cache[key] = msg
        call setbufvar(list_bufnr, 'himalaya_preview_cache', cache)
      endif
    endif
    call s:set_preview_lines(preview_bufnr, goda_himalaya#format_readable(msg))
  endif
  call win_execute(a:preview_winid, 'call winrestview(#{topline: 1, lnum: 1})')
endfunction

" Replaces {bufnr}'s own content with {lines} without needing it
" current (setbufline()/deletebufline(), not :edit/win_execute -- the
" same style goda_himalaya#envelope#_more_loaded() already uses for a
" similarly non-current buffer).
function! s:set_preview_lines(bufnr, lines) abort
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent call deletebufline(a:bufnr, 1, '$')
  call setbufline(a:bufnr, 1, a:lines)
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

" Scrolls the preview window's own view by half a page, up ({dir} < 0)
" or down ({dir} > 0) -- meant for a <C-u>/<C-d> binding that falls
" back to a plain page up/down in the list itself when no preview is
" open (goda_himalaya#preview#active()). No-op if none is.
" winsaveview()/winrestview() only ever act on the current window, so
" this runs via win_execute() against the preview window specifically
" (mirrors autoload/goda_himalaya/finder.vim's own s:scroll_preview()/
" s:scroll_view()).
function! goda_himalaya#preview#scroll(dir) abort
  if !s:preview_open()
    return
  endif
  call win_execute(s:preview_winid(), 'call s:scroll_view(' . a:dir . ')')
endfunction

" Run via win_execute() against the preview window; not meant to be
" called directly.
function! s:scroll_view(dir) abort
  let view = winsaveview()
  let half = max([1, winheight('.') / 2])
  let last = line('$')
  let view.topline = max([1, min([last, view.topline + a:dir * half])])
  let view.lnum = max([view.topline, min([last, view.lnum])])
  call winrestview(view)
endfunction
