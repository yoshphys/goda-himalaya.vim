" A toggleable preview split for a goda-himalaya-envelope/goda-himalaya-bundle
" list buffer: shows the readable body of whatever envelope is under
" the cursor, updating live as the cursor moves (debounced), without
" marking it seen unless goda_himalaya#config()'s preview_mark_seen asks
" for it. Otherwise a passive "just looking" view, unlike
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
" goda_himalaya#config()'s preview_split: which side of the list window a fresh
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
" ftplugin/goda-himalaya-envelope.vim's/autoload/goda_himalaya/bundle.vim's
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
  " ftplugin/goda-himalaya-envelope.vim's/autoload/goda_himalaya/bundle.vim's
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
" goda_himalaya#envelope#mark_seen_locally()/goda_himalaya#bundle#mark_seen_locally()
" already use for exactly this reason (this runs from a debounce timer
" callback, by which point the list window may no longer be current,
" or even still be the window last active when schedule() was called).
" Mirrors goda_himalaya#envelope#current()/goda_himalaya#bundle#current()'s own
" guards (filetype, the header line) exactly, just read via getbufvar()
" instead of requiring currentness. Returns {} (nothing to preview) if
" {list_winid} is gone, is not actually a goda-himalaya-envelope/
" goda-himalaya-bundle window, or its cursor is on no row (the header,
" say) -- otherwise {ft, account, mailbox, envelope}. {account}/
" {mailbox} are resolved per filetype, NOT read off the envelope
" itself: a plain goda-himalaya-envelope row carries neither of its own (see
" autoload/goda_himalaya/read.vim's s:jump(), the same split for the same
" reason) -- only goda-himalaya-bundle's own merged-view rows do.
function! s:target_at(list_winid) abort
  if win_id2win(a:list_winid) ==# 0
    return {}
  endif
  let bufnr = winbufnr(a:list_winid)
  let ft = getbufvar(bufnr, '&filetype')
  if ft !=# 'goda-himalaya-envelope' && ft !=# 'goda-himalaya-bundle'
    return {}
  endif
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes', [])
  " Line 1 is the list's header (goda_himalaya#header#lines()).
  let idx = line('.', a:list_winid) - 1 - goda_himalaya#header#lines()
  let envelope = idx < 0 ? {} : get(envelopes, idx, {})
  if empty(envelope)
    return {}
  endif
  let account = ft ==# 'goda-himalaya-bundle' ? envelope.account : getbufvar(bufnr, 'himalaya_account')
  let mailbox = ft ==# 'goda-himalaya-bundle' ? envelope.mailbox : getbufvar(bufnr, 'himalaya_mailbox')
  return #{account: account, mailbox: mailbox, envelope: envelope}
endfunction

function! s:split_command() abort
  let dir = goda_himalaya#option('preview_split')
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

" Opens a fresh preview split (goda_himalaya#config()'s preview_split) for this list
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

" Debounces the preview fetch (reading a message shells out to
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
" fires. A message not cached yet is fetched in the background, the
" preview's header saying "loading..." meanwhile; an answer for an
" envelope the cursor has since left is dropped (b:himalaya_preview_request
" on the preview buffer).
function! s:render(list_winid, preview_winid) abort
  if win_id2win(a:list_winid) ==# 0 || win_id2win(a:preview_winid) ==# 0
    return
  endif
  let target = s:target_at(a:list_winid)
  let preview_bufnr = winbufnr(a:preview_winid)
  let request = getbufvar(preview_bufnr, 'himalaya_preview_request', 0) + 1
  call setbufvar(preview_bufnr, 'himalaya_preview_request', request)
  call s:end_job(preview_bufnr)
  if empty(target)
    call s:set_preview_lines(preview_bufnr, 'Preview', ['(nothing selected)'])
    return
  endif
  let tag = 'Preview  ' . goda_himalaya#account_label(target.account) . '/' . target.mailbox
  let list_bufnr = winbufnr(a:list_winid)
  let key = target.account . "\x01" . target.mailbox . "\x01" . target.envelope.id
  let cache = getbufvar(list_bufnr, 'himalaya_preview_cache', {})
  " A real Boolean, not the Number && yields: the Go side's markSeen is a
  " bool, and 0/1 arrive there as JSON numbers it refuses.
  let mark = goda_himalaya#option('preview_mark_seen')
        \ && index(target.envelope.flags, 'seen') < 0 ? v:true : v:false
  if has_key(cache, key)
    call s:show(a:preview_winid, tag, cache[key])
    if mark
      call s:mark_seen(list_bufnr, target)
    endif
    return
  endif
  call s:set_preview_lines(preview_bufnr, tag, [])
  call setbufvar(preview_bufnr, 'himalaya_preview_job',
        \ goda_himalaya#header#begin(preview_bufnr, 'loading...'))
  let preview_winid = a:preview_winid
  if !goda_himalaya#async('readable', [target.account, target.mailbox, target.envelope.id, mark],
        \ {msg, error -> s:loaded(preview_winid, preview_bufnr, request, list_bufnr, key, tag, msg, error,
        \   mark ? target : {})})
    call s:end_job(preview_bufnr)
    return
  endif
  " The full-text index may hold the message already: its copy is shown
  " meanwhile, the tag saying so, until the fetch above answers.
  call goda_himalaya#async('fulltextMessage', [target.account, target.mailbox, target.envelope.id],
        \ {msg, error -> s:indexed(preview_winid, preview_bufnr, request, tag, msg, error)})
endfunction

" What the header's tag gets after its usual text while the preview shows
" the index's copy of a message (s:indexed()), and after that once the
" fetch of the message has failed.
let s:index_mark = '  [index]'
let s:failed_mark = ' (fetch failed)'

" goda_himalaya#async()'s callback for the index's copy of the message the
" preview is fetching, v:null when the index does not hold it: shown, the
" tag saying so (s:index_mark), while the cursor is still on it and the
" fetch has not answered -- it is then kept for s:loaded() should the
" fetch fail -- or has failed already (b:himalaya_preview_failed).
" Never cached: only a fetched message is. Its text is what was indexed,
" which may be cut short, or plain text standing in for HTML.
function! s:indexed(preview_winid, preview_bufnr, request, tag, msg, error) abort
  if !empty(a:error) || type(a:msg) != v:t_dict || !bufexists(a:preview_bufnr)
        \ || getbufvar(a:preview_bufnr, 'himalaya_preview_request', -1) !=# a:request
    return
  endif
  let failed = getbufvar(a:preview_bufnr, 'himalaya_preview_failed', -1) ==# a:request
  if !failed && !getbufvar(a:preview_bufnr, 'himalaya_preview_job', 0)
    " The fetched message is up already.
    return
  endif
  let msg = copy(a:msg)
  if has_key(msg, 'bodySkipped') && remove(msg, 'bodySkipped')
    let msg.body = '(the index holds no body for this message)'
  endif
  if !failed
    call setbufvar(a:preview_bufnr, 'himalaya_preview_indexed', #{request: a:request, msg: msg})
  endif
  if s:still_shows(a:preview_winid, a:preview_bufnr)
    call s:show(a:preview_winid, a:tag . s:index_mark . (failed ? s:failed_mark : ''), msg)
  endif
endfunction

" Whether the preview window is still there, showing the preview buffer:
" an answer for it is only drawn then.
function! s:still_shows(preview_winid, preview_bufnr) abort
  return win_id2win(a:preview_winid) !=# 0 && winbufnr(a:preview_winid) ==# a:preview_bufnr
endfunction

function! s:end_job(bufnr) abort
  let job = getbufvar(a:bufnr, 'himalaya_preview_job', 0)
  if job
    call goda_himalaya#header#end(a:bufnr, job)
    call setbufvar(a:bufnr, 'himalaya_preview_job', 0)
  endif
endfunction

function! s:loaded(preview_winid, preview_bufnr, request, list_bufnr, key, tag, msg, error, marked) abort
  " Fetched with preview_mark_seen: the Go side has marked it seen on the
  " server, or -- answering from a body it already held -- is doing so in
  " the background (readRaw, main.go), so the list shows that too -- even
  " when the cursor has moved on since.
  if !empty(a:marked) && empty(a:error) && a:msg isnot v:null
    call s:mirror_seen(a:list_bufnr, a:marked)
  endif
  " The preview itself only says "failed to load", so the reason goes to
  " :messages -- even for an answer the cursor has since moved away from.
  if !empty(a:error)
    echomsg 'himalaya: preview failed to load: ' . a:error
  endif
  if !bufexists(a:preview_bufnr)
        \ || getbufvar(a:preview_bufnr, 'himalaya_preview_request', -1) !=# a:request
    return
  endif
  call s:end_job(a:preview_bufnr)
  let msg = empty(a:error) && a:msg isnot v:null ? a:msg : {}
  " Only a SUCCESSFUL fetch is worth caching: caching a failure would keep
  " showing it for {key}, even past a transient error, until the list
  " buffer itself is wiped.
  if !empty(msg) && bufexists(a:list_bufnr)
    let cache = getbufvar(a:list_bufnr, 'himalaya_preview_cache', {})
    let cache[a:key] = msg
    call setbufvar(a:list_bufnr, 'himalaya_preview_cache', cache)
  endif
  let tag = a:tag
  " The index's copy of this message, if s:indexed() has put it up: no
  " longer needed once this has drawn over it.
  let indexed = getbufvar(a:preview_bufnr, 'himalaya_preview_indexed', {})
  let copy_shown = get(indexed, 'request', -1) ==# a:request
  call setbufvar(a:preview_bufnr, 'himalaya_preview_indexed', {})
  if empty(msg) && copy_shown
    " A fetch that failed leaves the copy up.
    let msg = indexed.msg
    let tag .= s:index_mark . s:failed_mark
  elseif empty(msg)
    " The copy may still come: s:indexed() shows it then.
    call setbufvar(a:preview_bufnr, 'himalaya_preview_failed', a:request)
  endif
  if s:still_shows(a:preview_winid, a:preview_bufnr)
    " Drawn over the copy, the message stays where it was scrolled to: it
    " is the same text, give or take, and may be being read.
    call s:show(a:preview_winid, tag, msg, copy_shown)
  endif
endfunction

" Marks {target} (from s:target_at()) seen on the server in the
" background, for a message whose body the preview already had cached,
" then shows it seen in {list_bufnr}.
function! s:mark_seen(list_bufnr, target) abort
  let list_bufnr = a:list_bufnr
  let target = a:target
  call goda_himalaya#async('flag',
        \ [target.account, target.mailbox, v:true, ['seen'], [target.envelope.id]],
        \ {_, error -> s:marked_seen(list_bufnr, target, error)})
endfunction

function! s:marked_seen(list_bufnr, target, error) abort
  if !empty(a:error)
    echomsg 'himalaya: marking seen failed: ' . a:error
    return
  endif
  call s:mirror_seen(a:list_bufnr, a:target)
endfunction

" Shows {target}'s message seen in {list_bufnr}, wherever its row is now
" (rows may have moved since the preview asked).
function! s:mirror_seen(list_bufnr, target) abort
  if !bufexists(a:list_bufnr)
    return
  endif
  let bundle = getbufvar(a:list_bufnr, '&filetype') ==# 'goda-himalaya-bundle'
  let envelopes = getbufvar(a:list_bufnr, 'himalaya_envelopes', [])
  for idx in range(len(envelopes))
    let e = envelopes[idx]
    if e.id !=# a:target.envelope.id
          \ || (bundle && (e.account !=# a:target.account || e.mailbox !=# a:target.mailbox))
      continue
    endif
    if bundle
      call goda_himalaya#bundle#mark_seen_locally(a:list_bufnr, idx)
    else
      call goda_himalaya#envelope#mark_seen_locally(a:list_bufnr, idx)
    endif
  endfor
endfunction

" Draws {msg} (see autoload/goda_himalaya/message.vim; {} becomes a "failed
" to load" line) into the preview window, scrolled to its top, or, with
" {keep}, left scrolled where it is.
function! s:show(preview_winid, tag, msg, keep = v:false) abort
  let bufnr = winbufnr(a:preview_winid)
  let s:kept_view = #{topline: 1, lnum: 1}
  if a:keep
    call win_execute(a:preview_winid, 'call s:keep_view()')
  endif
  call setbufvar(bufnr, 'himalaya_header_tag', a:tag)
  call goda_himalaya#message#draw(bufnr, a:msg)
  call win_execute(a:preview_winid, 'call winrestview(s:kept_view)')
endfunction

" Notes where the current window is scrolled to, for s:show() to put it
" back there. Run via win_execute() against the preview window, as
" s:scroll_view() is: winsaveview() only ever acts on the current window.
function! s:keep_view() abort
  let view = winsaveview()
  let s:kept_view = #{topline: view.topline, lnum: view.lnum}
endfunction

" Replaces {bufnr}'s own content with its header, tagged {tag}, then
" {lines}, without needing it current.
function! s:set_preview_lines(bufnr, tag, lines) abort
  call setbufvar(a:bufnr, 'himalaya_header_tag', a:tag)
  call goda_himalaya#message#clear(a:bufnr)
  call goda_himalaya#header#replace(a:bufnr, a:lines)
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
