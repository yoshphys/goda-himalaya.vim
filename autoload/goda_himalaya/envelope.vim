" The envelope-list buffer: one buffer per (account, mailbox), filetype
" goda-himalaya-envelope. Defines no keymaps; bind the functions below to
" whatever keys you like in your own config.
"
" Envelopes are loaded a page (goda_himalaya#list()'s own pagination) at a
" time and appended to the buffer as the cursor nears the bottom (see
" goda_himalaya#envelope#maybe_load_more(),
" g:goda_himalaya#envelope_prefetch_margin) rather than all at once, so
" opening a large mailbox stays cheap. That fetch itself runs in the
" background (goda_himalaya#list_more(), so Vim does not block while it runs),
" a trailing animated placeholder (goda_himalaya#spinner#start_trailing())
" appended right after the last loaded row meanwhile; see
" goda_himalaya#envelope#_more_loaded() for how the answer, once it comes
" back, finds its way into this buffer.
"
" Buffer-local state:
"   b:himalaya_account    the account this buffer lists
"   b:himalaya_mailbox    the mailbox this buffer lists
"   b:himalaya_pages      List[List[envelope]]; page N+1 <-> this[N]
"   b:himalaya_has_more   whether a next, not yet loaded, page might exist
"   b:himalaya_envelopes  b:himalaya_pages flattened; line N+1 <-> this[N]
"   b:himalaya_search_active  b:himalaya_pages is actually a
"     goda_himalaya#envelope#show_results() search result, not real
"     pagination state; goda_himalaya#envelope#reload() checks this to
"     throw it away and start over instead of mistaking it for one
"   b:himalaya_search_query  the query goda_himalaya#search#submit() last ran
"     here, for goda_himalaya#envelope#refresh_current_page() to re-run via
"     s:refresh_search() instead of fetching a real "page 1" over it
"   b:himalaya_loading_more  guards against two concurrent load-mores
"   b:himalaya_load_more_request_id  bumped (goda_himalaya#envelope#
"     invalidate_inflight()) on every load-more, and by reload()/
"     refresh_current_page()/show_results()/show_results_bufnr()/
"     goda_himalaya#search#submit()/s:refresh_search(), every one of which
"     can otherwise race one already in flight, so a stale answer --
"     one a later such call has superseded, or one for a buffer
"     already gone -- can be told apart and discarded; see
"     goda_himalaya#envelope#_more_loaded()/goda_himalaya#search#_result_loaded().
"   b:himalaya_staged  {key: true}, the envelopes currently staged (see
"     goda_himalaya#envelope#stage_current()), keyed by s:staged_key() --
"     independent of what reload()/refresh_current_page()/load-more
"     currently have loaded (never reset by any of them, so staging
"     survives all three); cleared only by a successful *_staged()
"     action below (see goda_himalaya#envelope#clear_staged()) or by an
"     explicit, account-picker-driven switch to a different mailbox (see
"     goda-himalaya-account-picker's own s:open_and_close()) -- deliberately not
"     on every BufLeave, which would also fire just from opening a
"     message to read (the same window's own :edit), dropping staging
"     that was never actually abandoned.
"   b:himalaya_prefetched  {key: true}, every s:staged_key() this buffer
"     has already asked goda_himalaya#envelope#maybe_prefetch_body() to
"     warm (see its own doc comment) -- never reset (a message's own
"     raw body never goes stale the way its flags do), just grows by
"     however many distinct envelopes the cursor has actually passed
"     near over this buffer's own lifetime.

" Opens (or reuses) the envelope-list buffer for {account}/{mailbox},
" fetches its first page, and renders it with the cursor on its first
" line. Returns the buffer number.
function! goda_himalaya#envelope#open(account, mailbox) abort
  let name = printf('goda-himalaya://%s/%s', a:account, a:mailbox)
  " goda_himalaya#bufnr_exact(), not a plain bufnr(): this plugin's own
  " bufnames are built from account/mailbox names, one of which could
  " happen to be a substring of another already-open buffer's name
  " (e.g. a mailbox "INBOX" next to an already-open "INBOX.Sent", a
  " common Dovecot-style hierarchy) -- bufnr()'s own fallback to a
  " partial match (see :help bufname()) would otherwise silently reuse
  " that unrelated buffer instead of opening a fresh one.
  let bufnr = goda_himalaya#bufnr_exact(name)
  let fresh = bufnr ==# -1
  if fresh
    execute 'edit' fnameescape(name)
  else
    execute 'buffer' bufnr
  endif
  setlocal filetype=goda-himalaya-envelope
  let b:himalaya_account = a:account
  let b:himalaya_mailbox = a:mailbox
  if fresh || !exists('b:himalaya_pages')
    let b:himalaya_pages = []
    let b:himalaya_has_more = v:true
  endif
  call goda_himalaya#envelope#reload()
  if fresh
    call cursor(1, 1)
  endif
  return bufnr('%')
endfunction

" Invalidates any load-more/search already in flight for {bufnr} (see
" the file header's own b:himalaya_load_more_request_id): bumps it and
" clears b:himalaya_loading_more, so a request started before this
" point is told apart from (and discarded by) whichever of
" goda_himalaya#envelope#_more_loaded()/goda_himalaya#search#_result_loaded()
" eventually receives it -- were it to arrive after this instead, it
" would otherwise apply stale page/content data on top of whatever
" this already replaced it with, and leave b:himalaya_loading_more
" permanently (until that stale arrival) blocking the next one. Public
" (not s:): goda-himalaya-search's own submit() calls this on its TARGET
" envelope buffer, not its own, the same reason show_results_bufnr()
" below takes an explicit {bufnr} rather than assuming b:.
"
" Does NOT itself start a new request -- callers that bump this same
" counter to start one (s:refresh_search() below,
" goda_himalaya#envelope#maybe_load_more(), goda_himalaya#search#submit()) call
" this first, then read the bumped value back themselves as their own
" new request's token.requestId.
function! goda_himalaya#envelope#invalidate_inflight(bufnr) abort
  call setbufvar(a:bufnr, 'himalaya_load_more_request_id',
        \ getbufvar(a:bufnr, 'himalaya_load_more_request_id', 0) + 1)
  call setbufvar(a:bufnr, 'himalaya_loading_more', v:false)
endfunction

" Re-fetches (bypassing the Go-side cache) and re-renders the current
" goda-himalaya-envelope buffer, then restores the cursor onto the same
" envelope (by id) if it is still shown, else the closest line still in
" range. No-op outside one, or before the first page has ever loaded.
"
" Deliberately partial, to avoid disturbing whatever the cursor is
" currently on: with the cursor on the first (newest) page, only that
" page is re-fetched (the one place new mail would show up); otherwise
" only the pages newer than (above) the cursor's own page are, leaving the
" cursor's page and anything older untouched. goda_himalaya#envelope#
" refresh_current_page() is the one that re-fetches the cursor's own page,
" used after a mutating action on the envelope under it.
function! goda_himalaya#envelope#reload() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_account')
    return
  endif
  call goda_himalaya#envelope#invalidate_inflight(bufnr('%'))
  if get(b:, 'himalaya_search_active', v:false)
    " Leaving a goda_himalaya#envelope#show_results() view behind: its own
    " single pseudo-page is not real pagination state to resume (its
    " own has_more was forced false, having nothing to do with this
    " mailbox's actual page count), so start over exactly as a fresh
    " open would, re-deriving has_more from the real first page below.
    let b:himalaya_pages = []
  endif
  let b:himalaya_search_active = v:false
  if empty(b:himalaya_pages)
    let page1 = goda_himalaya#list(b:himalaya_account, b:himalaya_mailbox, 1, v:true)
    let b:himalaya_pages = [page1]
    let b:himalaya_has_more = empty(page1) ? v:false : v:true
    call s:render_all()
    return
  endif

  let current_id = get(goda_himalaya#envelope#current(), 'id', '')
  let cursor_page = s:page_at_line(line('.'))
  if cursor_page <= 1
    let b:himalaya_pages[0] = goda_himalaya#list(b:himalaya_account, b:himalaya_mailbox, 1, v:true)
  else
    for p in range(1, cursor_page - 1)
      let b:himalaya_pages[p - 1] = goda_himalaya#list(b:himalaya_account, b:himalaya_mailbox, p, v:true)
    endfor
  endif
  call s:render_all()
  call s:restore_cursor(current_id)
endfunction

" Re-fetches just the page the cursor is on (bypassing the cache) and
" re-renders, restoring the cursor by the same rule as
" goda_himalaya#envelope#reload(). For use right after a mutating action
" (flag/move/delete) on the envelope under the cursor, which that page's
" own copy needs to reflect immediately; reload() itself deliberately
" leaves this page alone.
function! goda_himalaya#envelope#refresh_current_page() abort
  if &filetype !=# 'goda-himalaya-envelope' || empty(b:himalaya_pages)
    return
  endif
  if get(b:, 'himalaya_search_active', v:false)
    " A goda_himalaya#envelope#show_results() view has no real "page" of its
    " own: s:page_at_line() always returns 1 for its single pseudo-page,
    " so fetching "page 1" literally, the way the rest of this function
    " does, would silently replace the search's own results with the
    " mailbox's real first page -- see s:refresh_search() instead.
    call s:refresh_search()
    return
  endif
  call goda_himalaya#envelope#invalidate_inflight(bufnr('%'))
  let current_id = get(goda_himalaya#envelope#current(), 'id', '')
  let page = s:page_at_line(line('.'))
  let b:himalaya_pages[page - 1] = goda_himalaya#list(b:himalaya_account, b:himalaya_mailbox, page, v:true)
  call s:render_all()
  call s:restore_cursor(current_id)
endfunction

" Re-runs this buffer's own last search (see goda_himalaya#search#submit(),
" which stashes b:himalaya_search_query here for exactly this) in the
" background, same as submit() itself does, so a mutating action
" (flag/move/delete) on a search result row refreshes the search
" instead of abandoning it. No-op (with a message) if that search
" itself could not even be started again.
function! s:refresh_search() abort
  let query = get(b:, 'himalaya_search_query', '')
  let account = b:himalaya_account
  let mailbox = b:himalaya_mailbox
  let bufnr = bufnr('%')
  call goda_himalaya#envelope#invalidate_inflight(bufnr)
  let request_id = b:himalaya_load_more_request_id
  call goda_himalaya#envelope#show_loading(printf('searching %s/%s...', account, mailbox))
  let token = #{bufnr: bufnr, requestId: request_id}
  if !goda_himalaya#search_async('goda_himalaya#search#_result_loaded', token, account, mailbox, query)
    echomsg 'himalaya: could not start the search'
    call goda_himalaya#spinner#fail(bufnr, 'himalaya', 'could not start the search')
  endif
endfunction

" Replaces this goda-himalaya-envelope buffer's own content outright with an
" animated "{frame} {label}" placeholder (see
" autoload/goda_himalaya/spinner.vim) -- for goda_himalaya#search#submit()
" (see goda-himalaya-search) to
" show while its own background search is in flight, a Query'd search
" having no bound on how long it takes against a slow backend.
" goda_himalaya#envelope#show_results()/reload()/refresh_current_page()
" (whichever ends up replacing this once it finishes) stops the
" animation itself by overwriting the buffer outright; call
" goda_himalaya#spinner#stop(bufnr('%')) directly if nothing else is going
" to. No-op outside a goda-himalaya-envelope buffer.
function! goda_himalaya#envelope#show_loading(label) abort
  if &filetype !=# 'goda-himalaya-envelope'
    return
  endif
  let b:himalaya_spinner_active = v:true
  call goda_himalaya#spinner#start(bufnr('%'), a:label)
endfunction

" Replaces this goda-himalaya-envelope buffer's own loaded pages with
" {envelopes} outright (one page, nothing more to load) and
" re-renders, cursor on the first line. For goda_himalaya#search#submit()
" (see goda-himalaya-search) to push search results into the buffer it was
" opened from, in place -- unlike goda_himalaya#envelope#reload(), the
" replacement here is handed in, not fetched by this function itself.
" No-op outside a goda-himalaya-envelope buffer.
function! goda_himalaya#envelope#show_results(envelopes) abort
  if &filetype !=# 'goda-himalaya-envelope'
    return
  endif
  let b:himalaya_pages = [a:envelopes]
  let b:himalaya_has_more = v:false
  " So goda_himalaya#envelope#reload() knows to throw this pseudo-page away
  " and start over, rather than mistake it for real pagination state,
  " the next time it runs (e.g. coming back to this same buffer later
  " through the account picker) -- without this, b:himalaya_has_more above
  " would otherwise stay stuck false forever, this buffer's own load
  " more never working again even long after the search is gone.
  let b:himalaya_search_active = v:true
  call goda_himalaya#envelope#invalidate_inflight(bufnr('%'))
  call s:render_all()
  call cursor(1, 1)
endfunction

" goda_himalaya#envelope#show_results()'s own bufnr-targeted equivalent, for
" goda_himalaya#search#_result_loaded() to apply a search result into a
" goda-himalaya-envelope buffer no window currently shows (see that
" function's own comment) rather than dropping it outright -- this
" needs no window to do correctly, the same reason goda_himalaya#envelope#
" _more_loaded() itself uses setbufvar()/appendbufline() rather than
" win_execute(). No-op if {bufnr} is no longer a real buffer.
function! goda_himalaya#envelope#show_results_bufnr(bufnr, envelopes) abort
  if !bufexists(a:bufnr)
    return
  endif
  call goda_himalaya#spinner#stop(a:bufnr)
  call goda_himalaya#spinner#stop_trailing(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_spinner_active', v:false)
  call setbufvar(a:bufnr, 'himalaya_pages', [a:envelopes])
  call setbufvar(a:bufnr, 'himalaya_has_more', v:false)
  call setbufvar(a:bufnr, 'himalaya_search_active', v:true)
  call goda_himalaya#envelope#invalidate_inflight(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_envelopes', a:envelopes)
  let lines = empty(a:envelopes) ? ['(no messages)']
        \ : map(copy(a:envelopes), {_, e -> s:render_line(a:bufnr, e)})
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent! call deletebufline(a:bufnr, 1, '$')
  call setbufline(a:bufnr, 1, lines)
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
  endfor
endfunction

" Starts (in the background, see goda_himalaya#list_more(); Vim does not
" block while it runs) a fetch of the next not-yet-loaded page once the
" cursor comes within g:goda_himalaya#envelope_prefetch_margin (default 5)
" lines of the end of what is loaded. No-op if there is no more, a
" fetch is already underway, or this is not a goda-himalaya-envelope buffer.
" Meant to be called on CursorMoved (see ftplugin/goda-himalaya-envelope.vim);
" this is buffer behaviour, not a keymap. See
" goda_himalaya#envelope#_more_loaded() for what happens once the fetch
" this starts comes back.
function! goda_himalaya#envelope#maybe_load_more() abort
  if &filetype !=# 'goda-himalaya-envelope' || !get(b:, 'himalaya_has_more', v:false)
        \ || get(b:, 'himalaya_loading_more', v:false)
        \ || get(b:, 'himalaya_spinner_active', v:false)
    " The last check: a full-buffer spinner (show_loading(), e.g. a
    " search in flight) or the frozen error message a failed fetch
    " left in its place is showing, not real envelope rows -- treating
    " line('$')/line('.') as if they still meant anything here would
    " start a load-more against content that is not what has_more/the
    " cursor actually describe, and bump b:himalaya_load_more_request_id
    " out from under whatever this buffer is actually waiting on.
    return
  endif
  if line('$') - line('.') > get(g:, 'goda_himalaya#envelope_prefetch_margin', 5)
    return
  endif
  call goda_himalaya#envelope#invalidate_inflight(bufnr('%'))
  let b:himalaya_loading_more = v:true
  let token = #{bufnr: bufnr('%'), requestId: b:himalaya_load_more_request_id}
  call goda_himalaya#spinner#start_trailing(bufnr('%'), 'loading more...')
  if !goda_himalaya#list_more('goda_himalaya#envelope#_more_loaded', token,
        \ b:himalaya_account, b:himalaya_mailbox, len(b:himalaya_pages) + 1)
    " Could not even start (e.g. the RPC call itself failed): the next
    " approach to the bottom should retry.
    let b:himalaya_loading_more = v:false
    call goda_himalaya#spinner#stop_trailing(bufnr('%'))
  endif
endfunction

" Starts warming the Go side's own message-body cache (see
" goda_himalaya#prefetch_read(), cache.go's own bodyCache), in the
" background, for every envelope within g:goda_himalaya#read_prefetch_radius
" (default 3) lines of the cursor not already warmed over this buffer's
" own lifetime (b:himalaya_prefetched) -- so that e.g. goda-himalaya-preview
" opening on one of them finds it already fetched rather than paying
" for the round trip right then. 0 (or less) disables this outright.
" Meant to be called on CursorMoved (see ftplugin/goda-himalaya-envelope.vim),
" same as maybe_load_more() above; this is buffer behaviour, not a
" keymap. Cheap and safe to call unconditionally: b:himalaya_prefetched
" means a call whose whole window is already warmed sends nothing at
" all, same guard style as maybe_load_more()'s own spinner check.
function! goda_himalaya#envelope#maybe_prefetch_body() abort
  if &filetype !=# 'goda-himalaya-envelope' || get(b:, 'himalaya_spinner_active', v:false)
    return
  endif
  let radius = get(g:, 'goda_himalaya#read_prefetch_radius', 3)
  if radius <= 0
    return
  endif
  let b:himalaya_prefetched = get(b:, 'himalaya_prefetched', {})
  let bufnr = bufnr('%')
  let items = []
  for lnum in range(max([1, line('.') - radius]), min([line('$'), line('.') + radius]))
    let envelope = get(b:himalaya_envelopes, lnum - 1, {})
    if empty(envelope)
      continue
    endif
    " s:staged_key(): account/mailbox/id, exactly the same composite
    " key bodyCache itself is keyed by (Go side) -- reused here purely
    " as a convenient, already-correct "uniquely identifies one
    " envelope in this buffer" key, nothing to do with staging itself.
    let key = s:staged_key(bufnr, envelope)
    if has_key(b:himalaya_prefetched, key)
      continue
    endif
    let b:himalaya_prefetched[key] = v:true
    call add(items, #{account: b:himalaya_account, mailbox: b:himalaya_mailbox, id: envelope.id})
  endfor
  if !empty(items)
    call goda_himalaya#prefetch_read(items)
  endif
endfunction

" goda_himalaya#list_more()'s callback, called back (via goda.vim's own
" Notify mechanism, so asynchronously, on its own timer tick) once the
" fetch goda_himalaya#envelope#maybe_load_more() started finishes. {token}
" is exactly what that call passed: {bufnr, requestId}. Discarded as
" stale (not applied) if {bufnr} is no longer a real buffer, or its
" b:himalaya_load_more_request_id has moved on (a later load-more, or a
" reload()/refresh_current_page(), superseded this one) by the time
" this runs.
"
" Appends in place via appendbufline()/setbufvar(), not win_execute():
" unlike a reload (which can reorder or replace everything already
" shown), this only ever adds a page after what is already there, which
" needs no window to be showing the buffer to do correctly -- it works
" the same whether one is or not.
function! goda_himalaya#envelope#_more_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr) || getbufvar(bufnr, 'himalaya_load_more_request_id', -1) !=# a:token.requestId
    return
  endif
  call goda_himalaya#spinner#stop_trailing(bufnr)
  call setbufvar(bufnr, 'himalaya_loading_more', v:false)
  if !empty(get(a:result, 'error', ''))
    echomsg 'himalaya: load more failed: ' . a:result.error
    return
  endif
  if empty(a:result.envelopes)
    call setbufvar(bufnr, 'himalaya_has_more', v:false)
    return
  endif
  let pages = getbufvar(bufnr, 'himalaya_pages')
  call add(pages, a:result.envelopes)
  call setbufvar(bufnr, 'himalaya_pages', pages)
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes')
  call extend(envelopes, a:result.envelopes)
  call setbufvar(bufnr, 'himalaya_envelopes', envelopes)
  call setbufvar(bufnr, '&modifiable', 1)
  call appendbufline(bufnr, '$', map(copy(a:result.envelopes), {_, e -> s:render_line(bufnr, e)}))
  call setbufvar(bufnr, '&modifiable', 0)
  call setbufvar(bufnr, '&modified', 0)
  for winid in win_findbuf(bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
  endfor
  call s:fire_envelopes_listed(bufnr)
endfunction

" Fires `User GodaHimalaya:EnvelopesListed` in {bufnr}'s own context, via
" win_execute() against every window currently showing it (there may be
" none, one, or several). goda_himalaya#envelope#_more_loaded() writes via
" setbufvar()/appendbufline() without ever making {bufnr} the current
" buffer, so a plain `doautocmd` there would fire against whatever
" buffer happens to be current instead -- usually not this one, and
" its own listeners (expected to read b:himalaya_account and friends)
" would then read the wrong buffer's state entirely. s:render_all()
" itself always runs already-current in its own buffer, so it calls
" s:doautocmd_envelopes_listed() directly instead of this.
function! s:fire_envelopes_listed(bufnr) abort
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:doautocmd_envelopes_listed()')
  endfor
endfunction

" Vim (unlike Neovim) prints "No matching autocommands" to the message
" history every time a `doautocmd` of an event with no listener runs;
" this guards that.
function! s:doautocmd_envelopes_listed() abort
  if exists('#User#GodaHimalaya:EnvelopesListed')
    doautocmd <nomodeline> User GodaHimalaya:EnvelopesListed
  endif
endfunction

" Re-applies goda_himalaya#flag_color()'s own highlight to the current
" buffer's own b:himalaya_envelopes -- a plain wrapper (no
" arguments, reading b: directly) so it can be called via win_execute()
" from a caller (goda_himalaya#envelope#show_results_bufnr()/_more_loaded()/
" mark_flag_locally()) that does not itself make {bufnr} current, the
" same technique goda_himalaya#mailbox#'s own _reload_loaded() uses to call
" s:render().
function! s:highlight_flags() abort
  call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
endfunction

" Renders b:himalaya_pages (flattened into b:himalaya_envelopes) into the
" current buffer from scratch.
function! s:render_all() abort
  " This is the one place real envelope rows actually get drawn
  " (reload()/refresh_current_page()/show_results() all funnel through
  " here): stopping any still-running goda_himalaya#envelope#show_loading()
  " spinner here, rather than separately wherever each of those might
  " otherwise need to, is the one place guaranteed to run whenever this
  " buffer's own text stops being a spinner and starts being real rows
  " again -- without it, that spinner's own timer, not itself aware
  " this just happened, would otherwise still be ticking and overwrite
  " these very rows with another frame shortly after.
  call goda_himalaya#spinner#stop(bufnr('%'))
  " Also stops a trailing (load-more) animation left running from
  " before: this is the one place real rows get drawn regardless of
  " which of reload()/refresh_current_page()/show_results() got here,
  " none of which otherwise stops it themselves, and its own remembered
  " line number is about to become meaningless the moment the lines
  " below replace the buffer's own content outright.
  call goda_himalaya#spinner#stop_trailing(bufnr('%'))
  let b:himalaya_spinner_active = v:false
  let b:himalaya_envelopes = []
  for page in b:himalaya_pages
    call extend(b:himalaya_envelopes, page)
  endfor
  let bufnr = bufnr('%')
  let lines = empty(b:himalaya_envelopes) ? ['(no messages)']
        \ : map(copy(b:himalaya_envelopes), {_, e -> s:render_line(bufnr, e)})
  setlocal modifiable
  silent %delete _
  call append(0, lines)
  silent $delete _
  setlocal nomodifiable
  let &l:modified = 0
  call s:highlight_flags()
  " A plain `User` autocmd, not a bespoke pub/sub: a listener reads this
  " buffer's own state (b:himalaya_account/_mailbox/_envelopes, all
  " already set above) rather than being handed a payload. Fired here
  " and from goda_himalaya#envelope#_more_loaded() (see
  " s:fire_envelopes_listed(), needed there instead of this direct
  " call since that one does not run with its own buffer current) --
  " goda_himalaya#envelope#show_results_bufnr()'s own no-window path fires
  " neither, having no window to fire a buffer-scoped listener against
  " in the first place.
  call s:doautocmd_envelopes_listed()
endfunction

" Which (1-based) loaded page line {lnum} falls in, clamped to the last
" loaded page if {lnum} is past everything currently rendered.
function! s:page_at_line(lnum) abort
  let offset = 0
  for i in range(len(b:himalaya_pages))
    let offset += len(b:himalaya_pages[i])
    if a:lnum <= offset
      return i + 1
    endif
  endfor
  return max([len(b:himalaya_pages), 1])
endfunction

" Puts the cursor back on the envelope {id} was on, or, if it is gone
" (e.g. moved/deleted from under it), the closest line still in range.
function! s:restore_cursor(id) abort
  if !empty(a:id)
    let ids = map(copy(b:himalaya_envelopes), 'v:val.id')
    let idx = index(ids, a:id)
    if idx >= 0
      call cursor(idx + 1, 1)
      return
    endif
  endif
  call cursor(min([line('.'), max([line('$'), 1])]), 1)
endfunction

" Moves the cursor to the next ({dir} +1) or previous ({dir} -1)
" envelope from the cursor's own position whose own 'seen' flag
" presence matches {seen} -- the shared implementation behind
" goda_himalaya#envelope#jump_unread()/jump_read(). No wrap, and simply does
" nothing (not even a message: reaching either end this way is an
" ordinary, expected stop when skimming through a list, not worth
" interrupting over) when there is no such envelope in that direction.
function! s:jump_by_seen(seen, dir) abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_envelopes')
        \ || get(b:, 'himalaya_spinner_active', v:false)
    return
  endif
  let idx = line('.') - 1 + a:dir
  while idx >= 0 && idx < len(b:himalaya_envelopes)
    if (index(b:himalaya_envelopes[idx].flags, 'seen') >= 0) ==# a:seen
      call cursor(idx + 1, 1)
      return
    endif
    let idx += a:dir
  endwhile
endfunction

" Moves the cursor to the next unread envelope ({dir} +1) or the
" previous one ({dir} -1). See s:jump_by_seen() for what happens when
" there is none.
function! goda_himalaya#envelope#jump_unread(dir) abort
  call s:jump_by_seen(v:false, a:dir)
endfunction

" goda_himalaya#envelope#jump_unread()'s read equivalent.
function! goda_himalaya#envelope#jump_read(dir) abort
  call s:jump_by_seen(v:true, a:dir)
endfunction

" The envelope under the cursor in a goda-himalaya-envelope buffer, or {} if
" none (e.g. the buffer is empty or outside this filetype) -- including
" while a goda_himalaya#envelope#show_loading() spinner (or the error
" message a failed fetch leaves in its place) is showing: the buffer's
" own text is not envelope rows during that window, so there is
" nothing real to return yet.
function! goda_himalaya#envelope#current() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_envelopes')
        \ || get(b:, 'himalaya_spinner_active', v:false)
    return {}
  endif
  return get(b:himalaya_envelopes, line('.') - 1, {})
endfunction

" Opens a read buffer for the envelope under the cursor and marks it
" seen, locally, in this buffer's own display right away -- not only
" server-side (goda_himalaya#open()'s own markSeen, default true, already
" does that): without this, its "N" mark would otherwise keep showing
" until some unrelated reload/refresh happened to re-fetch this page.
" Only if that server-side mark-seen actually succeeded though
" (b:himalaya_read_ok on the read buffer goda_himalaya#open() just
" opened/reused, see goda-himalaya-read's own doc comment) -- otherwise this
" would show "seen" for a message the server was never actually told
" about (a network error, a himalaya CLI failure, ...), which the next
" unrelated reload/refresh would then silently "fix" by marking it
" unseen again, looking like a regression rather than the correction it
" is. Also passes this buffer/row along as goda_himalaya#open()'s own
" {origin}, so goda_himalaya#read#next()/prev() can step to the neighboring
" envelope without coming back here. No-op if none.
function! goda_himalaya#envelope#open_current() abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  let bufnr = bufnr('%')
  let idx = line('.') - 1
  let read_bufnr = goda_himalaya#open(b:himalaya_account, b:himalaya_mailbox, envelope.id,
        \ #{bufnr: bufnr, idx: idx})
  if getbufvar(read_bufnr, 'himalaya_read_ok', v:false)
    call goda_himalaya#envelope#mark_seen_locally(bufnr, idx)
  endif
endfunction

" Flag names that can ever change what goda_himalaya#flag_color() returns
" (see its own doc comment) -- goda_himalaya#envelope#mark_flags_locally()
" below only re-highlights when one of these is actually among
" {add_flags}/{remove_flags}, there being no other way a flag change
" could affect color.
let s:color_relevant_flags = ['flagged', '$mailflagbit0', '$mailflagbit1', '$mailflagbit2']

" Adds {add_flags} and removes {remove_flags} on the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes, locally
" only (no server call -- the caller already made one; this just
" mirrors a known-successful result into the display), and re-renders
" just that one line (b:himalaya_pages shares the same Dict by
" reference, so this updates both at once). No-op if {idx} is out of
" range (e.g. the page changed in between), neither List actually
" changes anything, or {bufnr}'s own full-buffer placeholder (or the
" error message a failed fetch left in its place) is currently showing
" -- {idx} does not describe a real row then, and overwriting it would
" also fight that spinner's own next tick. Public (not s:) so
" goda_himalaya#read#flag() can call it too, for the same reason
" goda_himalaya#envelope#open_current() does -- see that function's own doc
" comment.
function! goda_himalaya#envelope#mark_flags_locally(bufnr, idx, add_flags, remove_flags) abort
  if getbufvar(a:bufnr, 'himalaya_spinner_active', v:false)
    return
  endif
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  if a:idx < 0 || a:idx >= len(envelopes)
    return
  endif
  let flags = envelopes[a:idx].flags
  let changed = v:false
  for f in a:add_flags
    if index(flags, f) < 0
      call add(flags, f)
      let changed = v:true
    endif
  endfor
  for f in a:remove_flags
    let i = index(flags, f)
    if i >= 0
      call remove(flags, i)
      let changed = v:true
    endif
  endfor
  if !changed
    return
  endif
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, a:idx + 1, s:render_line(a:bufnr, envelopes[a:idx]))
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
  " A "seen"/"answered" change -- by far the more frequent kind,
  " firing on every single message opened -- can never actually
  " change a color; skip re-highlighting the whole list of envelopes
  " for nothing.
  let touched = map(copy(a:add_flags) + copy(a:remove_flags), {_, f -> tolower(f)})
  if !empty(filter(touched, {_, f -> index(s:color_relevant_flags, f) >= 0}))
    for winid in win_findbuf(a:bufnr)
      call win_execute(winid, 'call s:highlight_flags()')
    endfor
  endif
endfunction

" goda_himalaya#envelope#mark_flags_locally()'s own single-flag case: most
" callers (every toggle, mark_seen_locally() below) only ever add or
" remove exactly one at a time, so this spares them a 1-element List
" literal on both sides.
function! goda_himalaya#envelope#mark_flag_locally(bufnr, idx, iana, add) abort
  call goda_himalaya#envelope#mark_flags_locally(a:bufnr, a:idx,
        \ a:add ? [a:iana] : [], a:add ? [] : [a:iana])
endfunction

" goda_himalaya#envelope#mark_flag_locally()'s own "seen" case: used far
" more often (every goda_himalaya#envelope#open_current()/
" goda_himalaya#read#next()/prev() that actually marked something seen
" server-side), so kept as its own name rather than making every such
" call site spell out the 'seen'/v:true arguments themselves.
function! goda_himalaya#envelope#mark_seen_locally(bufnr, idx) abort
  call goda_himalaya#envelope#mark_flag_locally(a:bufnr, a:idx, 'seen', v:true)
endfunction

" Toggles flag {iana} ('seen'|'flagged'|'answered'|'draft') on the
" envelope under the cursor, applying the change locally
" (mark_flag_locally(), no re-fetch) once the server call itself
" succeeds. No-op if none.
function! goda_himalaya#envelope#toggle_flag_current(iana) abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  let add = index(envelope.flags, a:iana) < 0 ? v:true : v:false
  if goda_himalaya#flag(b:himalaya_account, b:himalaya_mailbox, add, [a:iana], [envelope.id])
    call goda_himalaya#envelope#mark_flag_locally(bufnr('%'), line('.') - 1, a:iana, add)
  endif
endfunction

" {iana} on the staged set if it is non-empty (flag_staged() always
" ADDS -- a mixed staged set has no single current state to toggle
" against), else {iana} toggled on the envelope under the cursor
" (toggle_flag_current(), which does).
function! s:toggle_or_stage_flag(iana) abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#flag_staged(v:true, a:iana)
  else
    call goda_himalaya#envelope#toggle_flag_current(a:iana)
  endif
endfunction

function! goda_himalaya#envelope#toggle_seen() abort
  call s:toggle_or_stage_flag('seen')
endfunction

function! goda_himalaya#envelope#toggle_flagged() abort
  call s:toggle_or_stage_flag('flagged')
endfunction

" {line1}..{line2} (1-based, inclusive, e.g. line("'<")/line("'>") for a
" visual selection)'s own envelope ids, in order, skipping any line past
" the end of b:himalaya_envelopes (a stale selection outliving a reload
" that shrank the list contributes nothing past it rather than erroring).
" {line1} clamped to at least 1 first: get()'s own List indexing treats
" a negative one as counting from the end, so an unset line("'<") (0,
" e.g. no visual selection has ever been made in this buffer) would
" otherwise silently pick up the *last* envelope instead of none.
function! s:range_ids(line1, line2) abort
  let ids = []
  for lnum in range(max([a:line1, 1]), a:line2)
    let envelope = get(b:himalaya_envelopes, lnum - 1, {})
    if !empty(envelope)
      call add(ids, envelope.id)
    endif
  endfor
  return ids
endfunction

" goda_himalaya#envelope#refresh_current_page()'s own "just the cursor's
" page" scope is wrong for a *_range()/*_staged() action below: the ids
" it just acted on can span several already-loaded pages (a staged set
" built up while scrolling, or a visual selection crossing a page
" boundary), and refreshing only the cursor's own page would leave
" every other one showing rows that already moved/got deleted/changed
" flags elsewhere -- clicking one of those stale rows next would then
" hit himalaya with an id that may no longer mean what it did.
" Clearing b:himalaya_pages first and reloading re-derives everything
" (starting over at page 1, the same as a truly fresh open) rather
" than trying to patch each affected page individually.
"
" A goda_himalaya#envelope#show_results() view has no "page" of its own to
" clear and refetch that way at all -- goda_himalaya#envelope#reload()'s
" own unconditional abandon-the-search-for-the-real-mailbox fallback
" (see its own comment) exists for OTHER callers that genuinely want
" to leave search behind, not this one: a bulk action on search
" results should refresh that same search, the same as
" goda_himalaya#envelope#refresh_current_page() already does for a single
" row, not quietly replace it with the plain mailbox listing.
function! s:reload_after_bulk_action() abort
  if get(b:, 'himalaya_search_active', v:false)
    call s:refresh_search()
    return
  endif
  let b:himalaya_pages = []
  call goda_himalaya#envelope#reload()
endfunction

" goda_himalaya#envelope#toggle_flag_current()'s range equivalent, for a
" visual selection: adds ({add} true) or removes ({add} false) {iana}
" on every envelope in {line1}..{line2} with one goda_himalaya#flag() call,
" then applies the change locally to each one (mark_flag_locally(), no
" re-fetch). {add} is explicit here, unlike toggle_flag_current()'s own
" per-envelope inference from the cursor: a multi-row selection has no
" single "currently has it or not" of its own to toggle from. No-op if
" the range is empty.
function! goda_himalaya#envelope#flag_range(add, iana, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if empty(ids)
    return
  endif
  if goda_himalaya#flag(b:himalaya_account, b:himalaya_mailbox, a:add, [a:iana], ids)
    let bufnr = bufnr('%')
    for lnum in range(max([a:line1, 1]), a:line2)
      call goda_himalaya#envelope#mark_flag_locally(bufnr, lnum - 1, a:iana, a:add)
    endfor
  endif
endfunction

" Adds ({stage} true) or removes ({stage} false) the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes from its
" own b:himalaya_staged (see the file header), redrawing just that one
" line -- the same (bufnr, idx)-explicit, current-not-required style
" goda_himalaya#envelope#mark_flag_locally() uses, for the same reason:
" goda_himalaya#read#stage()/unstage() need to reach a specific envelope in
" its own origin list without that buffer necessarily being current.
" No-op if {idx} is out of range (in particular {idx} < 0: s:set_staged()
" below passes {lnum} - 1, and an unset Vim mark -- line("'<")/
" line("'>") read as 0 before any visual selection has ever been made
" in this buffer -- would otherwise become -1, which get()'s own List
" indexing treats as counting from the end, silently staging/unstaging
" the *last* envelope instead of doing nothing), or while a full-buffer
" placeholder (or the error message a failed fetch left in its place)
" is showing, the buffer's own text not being real envelope rows then.
" Re-renders {bufnr}'s own line {idx}+1 from {envelope} as it is right
" now -- the "toggle modifiable, setbufline, toggle back" dance every
" single-line local update here needs around s:render_line(), shared
" by goda_himalaya#envelope#stage_at() below and by
" goda_himalaya#envelope#copy_staged()'s own (nothing about {envelope}
" itself changes there, just its own staged marker).
function! s:redraw_line(bufnr, idx, envelope) abort
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, a:idx + 1, s:render_line(a:bufnr, a:envelope))
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

function! goda_himalaya#envelope#stage_at(bufnr, idx, stage) abort
  if a:idx < 0 || getbufvar(a:bufnr, 'himalaya_spinner_active', v:false)
    return
  endif
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  let envelope = get(envelopes, a:idx, {})
  if empty(envelope)
    return
  endif
  let staged = getbufvar(a:bufnr, 'himalaya_staged', {})
  let key = s:staged_key(a:bufnr, envelope)
  if a:stage
    let staged[key] = v:true
  elseif has_key(staged, key)
    call remove(staged, key)
  endif
  call setbufvar(a:bufnr, 'himalaya_staged', staged)
  call s:redraw_line(a:bufnr, a:idx, envelope)
endfunction

" goda_himalaya#envelope#stage_current()/unstage_current()/stage_range()/
" unstage_range()'s own cursor/range-based entry point: just
" goda_himalaya#envelope#stage_at() against this buffer itself.
function! s:set_staged(lnum, stage) abort
  call goda_himalaya#envelope#stage_at(bufnr('%'), a:lnum - 1, a:stage)
endfunction

" Stages the envelope under the cursor (see the file header for
" b:himalaya_staged): shown as '»' at the very left of its own line,
" and included in the next goda_himalaya#envelope#flag_staged()/
" move_staged()/copy_staged()/delete_staged(). No-op if none; already
" staged is a harmless no-op too.
function! goda_himalaya#envelope#stage_current() abort
  call s:set_staged(line('.'), v:true)
endfunction

" goda_himalaya#envelope#stage_current()'s inverse.
function! goda_himalaya#envelope#unstage_current() abort
  call s:set_staged(line('.'), v:false)
endfunction

" goda_himalaya#envelope#stage_current()'s range equivalent, for a visual
" selection ({line1}/{line2} as goda_himalaya#envelope#flag_range()'s own).
function! goda_himalaya#envelope#stage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:true)
  endfor
endfunction

" goda_himalaya#envelope#stage_range()'s inverse.
function! goda_himalaya#envelope#unstage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:false)
  endfor
endfunction

" goda_himalaya#envelope#stage_range()'s own visual-selection equivalent,
" reading line("'<")/line("'>") itself: meant for a visual-mode mapping
" using the traditional :<C-u>...<CR> idiom (<Cmd> does not update '<
" /'> or leave Visual mode the way entering command-line mode does, so
" these marks would otherwise still describe some earlier selection,
" not the one that was just made).
function! goda_himalaya#envelope#stage_visual_range() abort
  call goda_himalaya#envelope#stage_range(line("'<"), line("'>"))
endfunction

" goda_himalaya#envelope#stage_visual_range()'s inverse.
function! goda_himalaya#envelope#unstage_visual_range() abort
  call goda_himalaya#envelope#unstage_range(line("'<"), line("'>"))
endfunction

" Clears b:himalaya_staged without redrawing -- the internal half of
" goda_himalaya#envelope#clear_staged(), used by the *_staged() actions
" below right before they call refresh_current_page() (which redraws
" on its own), so clearing + acting never redraws twice.
function! s:clear_staged() abort
  let b:himalaya_staged = {}
endfunction

" Un-stages everything in this buffer and redraws so every '»' marker
" disappears, restoring the cursor onto the same envelope it was on
" (s:render_all() alone would otherwise leave it on the last line,
" %delete+append's own default landing spot, inviting an unwanted
" load-more on the very next CursorMoved). Called after a successful
" *_staged() action below, and from goda-himalaya-account-picker's own
" s:open_and_close() when switching to a genuinely different mailbox
" (not on every BufLeave: merely opening a message to read must not
" drop staging that was never actually abandoned -- see
" |goda-himalaya-account-picker|). Also exposed directly to abandon a staging
" mistake without acting on it. No-op if nothing is staged.
function! goda_himalaya#envelope#clear_staged() abort
  if &filetype !=# 'goda-himalaya-envelope' || empty(get(b:, 'himalaya_staged', {}))
    return
  endif
  let current_id = get(goda_himalaya#envelope#current(), 'id', '')
  call s:clear_staged()
  " Only the data, while a full-buffer placeholder is showing:
  " s:render_all() would otherwise prematurely clear
  " b:himalaya_spinner_active and overwrite the buffer with whatever
  " b:himalaya_pages currently holds (stale, the in-flight fetch not
  " being done yet), confusing that fetch's own completion handler
  " later -- see s:render_all()'s own comment on why it owns that
  " flag. Whatever eventually does render for real will show no staged
  " markers anyway, the dict already being empty.
  if !get(b:, 'himalaya_spinner_active', v:false)
    call s:render_all()
    call s:restore_cursor(current_id)
  endif
endfunction

" This buffer's own currently staged envelopes' ids, from whichever of
" b:himalaya_envelopes still match b:himalaya_staged's own keys -- a
" staged envelope no longer among what is currently loaded (e.g. it
" already moved out some other way) contributes nothing, rather than
" erroring.
function! s:staged_ids() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return []
  endif
  let bufnr = bufnr('%')
  let ids = []
  for envelope in b:himalaya_envelopes
    if has_key(staged, s:staged_key(bufnr, envelope))
      call add(ids, envelope.id)
    endif
  endfor
  return ids
endfunction

" goda_himalaya#envelope#toggle_flag_current()'s staged-set equivalent: one
" goda_himalaya#flag() call covering every currently staged envelope (see
" the file header), then clears the staged set and applies the change
" locally to each one (mark_flag_locally(), no re-fetch) -- clearing
" first means each one's own re-render already reflects no longer
" being staged, in the same pass that applies the flag change, rather
" than a second pass over everything. {add} is explicit, same reason
" as goda_himalaya#envelope#flag_range()'s own. No-op if nothing is staged.
function! goda_himalaya#envelope#flag_staged(add, iana) abort
  let ids = s:staged_ids()
  if empty(ids)
    return
  endif
  if goda_himalaya#flag(b:himalaya_account, b:himalaya_mailbox, a:add, [a:iana], ids)
    let bufnr = bufnr('%')
    let staged = b:himalaya_staged
    call s:clear_staged()
    for i in range(len(b:himalaya_envelopes))
      if has_key(staged, s:staged_key(bufnr, b:himalaya_envelopes[i]))
        call goda_himalaya#envelope#mark_flag_locally(bufnr, i, a:iana, a:add)
      endif
    endfor
  endif
endfunction

" Opens a compose buffer replying to the envelope under the cursor. No-op
" if none.
function! goda_himalaya#envelope#reply_current() abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call goda_himalaya#draft#reply(b:himalaya_account, b:himalaya_mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#envelope#reply_current()'s forward equivalent.
function! goda_himalaya#envelope#forward_current() abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call goda_himalaya#draft#forward(b:himalaya_account, b:himalaya_mailbox, envelope.id)
  endif
endfunction

" Saves the envelope under the cursor's own attachments ({attachment_ids},
" all of them when empty) to {dir} (himalaya's own configured
" downloads-dir when empty; prompting for one, if wanted, is the
" caller's own job -- see goda_himalaya#envelope#move_current()'s {to} for
" the same split). Reports how many were saved; "0 attachment(s)" is
" not treated as an error (a message with none at all is not a
" failure) and is still reported, same as any other count. No-op if
" none.
function! goda_himalaya#envelope#download_attachments_current(attachment_ids = [], dir = '') abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  let n = goda_himalaya#download_attachments(b:himalaya_account, b:himalaya_mailbox,
        \ envelope.id, a:attachment_ids, a:dir)
  if n < 0
    return
  endif
  echomsg printf('himalaya: saved %d attachment(s)%s', n,
        \ empty(a:dir) ? '' : ' to ' . a:dir)
endfunction

" goda_himalaya#envelope#download_attachments_current()'s own interactive
" entry point: prompts for {dir} via input() (blank keeps himalaya's
" own configured downloads-dir) once, then downloads the staged set's
" own attachments if it is non-empty, else the envelope under the
" cursor's -- the same staged-set-first dispatch
" goda_himalaya#envelope#move()/toggle_seen() use. The prompt itself
" happens only once either way, {dir} applying to every message
" downloaded.
function! goda_himalaya#envelope#download_attachments_prompt() abort
  let dir = input('Download attachments to (blank: himalaya default): ', '', 'dir')
  redraw | echo
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#download_attachments_staged(dir)
  else
    call goda_himalaya#envelope#download_attachments_current([], dir)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_current()'s staged-set
" equivalent: one goda_himalaya#download_attachments() call per staged
" envelope (unlike flag()/move()/copy(), this cannot batch into a
" single RPC call -- {attachment_ids} is inherently a single-message
" concept, so every staged message downloads all of its own), reports
" the combined total, and un-stages only the ones that actually
" succeeded (n >= 0; "0 attachment(s)" still counts as succeeding --
" see download_attachments_current()'s own doc comment) -- the same
" per-item tolerance goda_himalaya#mailbox#flag_staged() uses per
" group. No-op if nothing is staged.
function! goda_himalaya#envelope#download_attachments_staged(dir) abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return
  endif
  let bufnr = bufnr('%')
  let total = 0
  let ok_count = 0
  let failed = 0
  for i in range(len(b:himalaya_envelopes))
    let envelope = b:himalaya_envelopes[i]
    let key = s:staged_key(bufnr, envelope)
    if !has_key(staged, key)
      continue
    endif
    let n = goda_himalaya#download_attachments(b:himalaya_account, b:himalaya_mailbox,
          \ envelope.id, [], a:dir)
    if n < 0
      let failed += 1
      continue
    endif
    let total += n
    let ok_count += 1
    call remove(staged, key)
    call s:redraw_line(bufnr, i, envelope)
  endfor
  echomsg printf('himalaya: saved %d attachment(s) from %d message(s)%s%s', total, ok_count,
        \ empty(a:dir) ? '' : ' to ' . a:dir,
        \ failed > 0 ? printf(' (%d failed)', failed) : '')
endfunction

" Opens the envelope under the cursor's own text/html part in the
" system's own browser (goda_himalaya#open_in_browser()). No-op if
" none. Always exactly the envelope under the cursor, never the
" staged set -- see goda_himalaya#envelope#open_in_browser()'s own
" doc comment for that dispatch.
function! goda_himalaya#envelope#open_in_browser_current() abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call goda_himalaya#open_in_browser(b:himalaya_account, b:himalaya_mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#envelope#open_in_browser_current()'s staged-set
" equivalent: opens one browser tab per staged message that actually
" has an HTML part (goda_himalaya#open_in_browser() itself echoes
" "this message has no HTML part" and returns false for the rest,
" left staged -- same tolerance as download_attachments_staged()'s
" own n < 0). No-op if nothing is staged.
function! goda_himalaya#envelope#open_in_browser_staged() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return
  endif
  let bufnr = bufnr('%')
  let opened = 0
  for i in range(len(b:himalaya_envelopes))
    let envelope = b:himalaya_envelopes[i]
    let key = s:staged_key(bufnr, envelope)
    if !has_key(staged, key)
      continue
    endif
    if goda_himalaya#open_in_browser(b:himalaya_account, b:himalaya_mailbox, envelope.id)
      let opened += 1
      call remove(staged, key)
      call s:redraw_line(bufnr, i, envelope)
    endif
  endfor
  echomsg printf('himalaya: opened %d message(s) in the browser', opened)
endfunction

" Opens the staged set's own text/html parts in the browser if it is
" non-empty (open_in_browser_staged()), else the envelope under the
" cursor's (open_in_browser_current()) -- the same staged-set-first
" dispatch goda_himalaya#envelope#move()/toggle_seen() use.
function! goda_himalaya#envelope#open_in_browser() abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#open_in_browser_staged()
  else
    call goda_himalaya#envelope#open_in_browser_current()
  endif
endfunction

" Moves the envelope under the cursor (not this buffer/mailbox itself) to
" mailbox {to}, then refreshes its page. No-op if none.
function! goda_himalaya#envelope#move_current(to) abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#move(b:himalaya_account, b:himalaya_mailbox, a:to, [envelope.id])
    call goda_himalaya#envelope#refresh_current_page()
  endif
endfunction

" goda_himalaya#envelope#move_current()'s range equivalent -- see
" goda_himalaya#envelope#flag_range()'s own doc comment for {line1}/{line2}.
function! goda_himalaya#envelope#move_range(to, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if empty(ids)
    return
  endif
  if goda_himalaya#move(b:himalaya_account, b:himalaya_mailbox, a:to, ids)
    call s:reload_after_bulk_action()
  endif
endfunction

" goda_himalaya#envelope#move_current()'s staged-set equivalent -- see
" goda_himalaya#envelope#flag_staged()'s own doc comment.
function! goda_himalaya#envelope#move_staged(to) abort
  let ids = s:staged_ids()
  if empty(ids)
    return
  endif
  if goda_himalaya#move(b:himalaya_account, b:himalaya_mailbox, a:to, ids)
    call s:clear_staged()
    call s:reload_after_bulk_action()
  endif
endfunction

" Moves {to} the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#envelope#toggle_seen()/toggle_flagged() use. {to} itself
" (picking the destination mailbox) is always the caller's own job --
" see goda_himalaya#envelope#actions()'s own "Move" entry, which opens
" goda_himalaya#move#render() for it.
function! goda_himalaya#envelope#move(to) abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#move_staged(a:to)
  else
    call goda_himalaya#envelope#move_current(a:to)
  endif
endfunction

" Sets the envelope under the cursor to Apple Mail's own colored-flag
" {color} (see goda_himalaya#set_flag_color()), applying the same flag
" change locally (mark_flags_locally(), no re-fetch) once the server
" call itself succeeds. No-op if none.
function! goda_himalaya#envelope#set_flag_color_current(color) abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#set_flag_color(b:himalaya_account, b:himalaya_mailbox, [envelope.id], a:color)
    let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
    call goda_himalaya#envelope#mark_flags_locally(bufnr('%'), line('.') - 1, add_flags, remove_flags)
  endif
endfunction

" goda_himalaya#envelope#set_flag_color_current()'s staged-set equivalent --
" see goda_himalaya#envelope#flag_staged()'s own doc comment.
function! goda_himalaya#envelope#set_flag_color_staged(color) abort
  let ids = s:staged_ids()
  if empty(ids)
    return
  endif
  if goda_himalaya#set_flag_color(b:himalaya_account, b:himalaya_mailbox, ids, a:color)
    let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
    let bufnr = bufnr('%')
    let staged = b:himalaya_staged
    call s:clear_staged()
    for i in range(len(b:himalaya_envelopes))
      if has_key(staged, s:staged_key(bufnr, b:himalaya_envelopes[i]))
        call goda_himalaya#envelope#mark_flags_locally(bufnr, i, add_flags, remove_flags)
      endif
    endfor
  endif
endfunction

" Sets {color} on the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#envelope#move() itself uses. {color} is always the caller's
" own job to pick -- see goda_himalaya#envelope#actions()'s own "Set flag
" color" entry, which opens goda_himalaya#flagcolor#render() for it.
function! goda_himalaya#envelope#set_flag_color(color) abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#set_flag_color_staged(a:color)
  else
    call goda_himalaya#envelope#set_flag_color_current(a:color)
  endif
endfunction

" goda_himalaya#move()'s non-destructive equivalent, range version. Nothing
" about {to}'s own rows is shown here (this buffer is scoped to one
" (account, mailbox) other than {to}), and the source rows' own flags/
" presence never change from being copied -- so, unlike move_range(),
" there is nothing to re-render at all once goda_himalaya#copy() succeeds.
function! goda_himalaya#envelope#copy_range(to, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if empty(ids)
    return
  endif
  call goda_himalaya#copy(b:himalaya_account, b:himalaya_mailbox, a:to, ids)
endfunction

" goda_himalaya#envelope#move_staged()'s non-destructive equivalent. Same
" reasoning as copy_range() above for why there is nothing to re-apply
" to the copied rows themselves once goda_himalaya#copy() succeeds -- only
" the staged set itself needs clearing (and each affected line
" redrawn, s:redraw_line(), so its own '»' marker actually disappears).
function! goda_himalaya#envelope#copy_staged(to) abort
  let ids = s:staged_ids()
  if empty(ids)
    return
  endif
  if goda_himalaya#copy(b:himalaya_account, b:himalaya_mailbox, a:to, ids)
    let bufnr = bufnr('%')
    let staged = b:himalaya_staged
    call s:clear_staged()
    for i in range(len(b:himalaya_envelopes))
      if has_key(staged, s:staged_key(bufnr, b:himalaya_envelopes[i]))
        call s:redraw_line(bufnr, i, b:himalaya_envelopes[i])
      endif
    endfor
  endif
endfunction

" Deletes the envelope under the cursor, then refreshes its page. No-op
" if none.
function! goda_himalaya#envelope#delete_current() abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#delete(b:himalaya_account, b:himalaya_mailbox, [envelope.id])
    call goda_himalaya#envelope#refresh_current_page()
  endif
endfunction

" goda_himalaya#envelope#delete_current()'s range equivalent.
function! goda_himalaya#envelope#delete_range(line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if empty(ids)
    return
  endif
  if goda_himalaya#delete(b:himalaya_account, b:himalaya_mailbox, ids)
    call s:reload_after_bulk_action()
  endif
endfunction

" goda_himalaya#envelope#delete_current()'s staged-set equivalent.
function! goda_himalaya#envelope#delete_staged() abort
  let ids = s:staged_ids()
  if empty(ids)
    return
  endif
  if goda_himalaya#delete(b:himalaya_account, b:himalaya_mailbox, ids)
    call s:clear_staged()
    call s:reload_after_bulk_action()
  endif
endfunction

" Confirms (input(), "y"/anything else) then deletes the staged set if
" non-empty, else the envelope under the cursor -- the same
" staged-set-first dispatch goda_himalaya#envelope#toggle_seen()/move() use.
" No prompt at all, with nothing deleted, if there is neither a staged
" set nor anything under the cursor (e.g. an empty mailbox) -- nothing
" a "y" could delete either way.
function! goda_himalaya#envelope#delete() abort
  let n = len(goda_himalaya#envelope#staged_envelopes())
  if n > 0
    let ok = input(printf('Delete %d staged message(s)? (y/N) ', n)) ==? 'y'
    redraw | echo
    if ok
      call goda_himalaya#envelope#delete_staged()
    endif
    return
  endif
  if empty(goda_himalaya#envelope#current())
    return
  endif
  let ok = input('Delete this message? (y/N) ') ==? 'y'
  redraw | echo
  if ok
    call goda_himalaya#envelope#delete_current()
  endif
endfunction

" {envelope}'s own key into {bufnr}'s own b:himalaya_staged: an
" (account, mailbox, id) composite, the same shape goda_himalaya#mailbox#'s
" own equivalent uses -- kept the same here too for the two to stay
" directly comparable, even though a single goda-himalaya-envelope buffer
" only ever has one (account, mailbox) of its own. {account}/{mailbox}
" come from {bufnr}'s own b:himalaya_account/_mailbox, NOT
" {envelope}'s: unlike goda-himalaya-mailbox's own UnifiedEnvelope, a plain
" goda_himalaya#list()/list_more()/search_async() envelope (himalayacli.
" Envelope, Go side) carries no account/mailbox fields of its own at
" all -- referencing a:envelope.account here would be an immediate
" E716 on every single row, every single render.
function! s:staged_key(bufnr, envelope) abort
  return getbufvar(a:bufnr, 'himalaya_account') . "\x01"
        \ . getbufvar(a:bufnr, 'himalaya_mailbox') . "\x01" . a:envelope.id
endfunction

" Whether {envelope} is currently staged in {bufnr} -- explicit
" {bufnr}, never implicit b:, so this reads correctly from
" goda_himalaya#envelope#mark_seen_locally()/show_results_bufnr()'s own
" paths, which (for good reason -- see their own comments) write into a
" {bufnr} that is not necessarily the current buffer at the time.
function! s:is_staged(bufnr, envelope) abort
  return has_key(getbufvar(a:bufnr, 'himalaya_staged', {}), s:staged_key(a:bufnr, a:envelope))
endfunction

" This buffer's own currently staged envelopes, in buffer order -- for
" a caller that wants the envelopes themselves (e.g. an accurate
" staged count) without knowing s:staged_key()'s own format, or
" without counting a staged key whose own envelope is no longer among
" what is currently loaded. Mirrors
" goda_himalaya#mailbox#staged_envelopes().
function! goda_himalaya#envelope#staged_envelopes() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return []
  endif
  let bufnr = bufnr('%')
  return filter(copy(b:himalaya_envelopes), {_, e -> has_key(staged, s:staged_key(bufnr, e))})
endfunction

" Unstages the ENTIRE staged set if non-empty (via clear_staged(),
" which also restores the cursor), else unstages just the envelope
" under the cursor (unstage_current()) -- the same staged-set-first
" dispatch toggle_seen()/toggle_flagged()/move()/delete() use. Used by
" goda_himalaya#envelope#actions()'s own "Unstage" entry; the direct <<
" keymap stays unstage_current() alone (always just the cursor/
" selection, by design -- stage()/unstage() build up or prune the
" staged set one item at a time, there being no equivalent "add
" everything" for the >> side to be symmetric with).
function! goda_himalaya#envelope#unstage() abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#clear_staged()
  else
    call goda_himalaya#envelope#unstage_current()
  endif
endfunction

" Opens the finder (goda_himalaya#finder#open(),
" autoload/goda_himalaya/finder.vim) over this buffer's own currently loaded
" envelopes,
" normalized to carry this buffer's one account/mailbox first: the
" finder itself is account/mailbox-agnostic per row (it merges rows
" from however many buffers/sources call it), but a plain
" goda_himalaya#list() envelope -- what b:himalaya_envelopes holds here
" -- carries neither of its own.
function! goda_himalaya#envelope#open_finder() abort
  call goda_himalaya#finder#open(map(copy(b:himalaya_envelopes),
        \ {_, e -> extend(copy(e), #{account: b:himalaya_account, mailbox: b:himalaya_mailbox})}))
endfunction

" Starts (or no-ops if already running) a background full-text
" indexing pass of this buffer's own mailbox, echoing which happened
" (see goda_himalaya#fulltext_index_message()).
function! goda_himalaya#envelope#fulltext_index() abort
  echomsg goda_himalaya#fulltext_index_message(b:himalaya_account, b:himalaya_mailbox)
endfunction

" This buffer's own mailbox's current full-text indexing progress,
" echoed (see goda_himalaya#fulltext_status_message()).
function! goda_himalaya#envelope#fulltext_status() abort
  echomsg goda_himalaya#fulltext_status_message(b:himalaya_account, b:himalaya_mailbox)
endfunction

" This buffer's own action menu (see autoload/goda_himalaya/action.vim) -- bind
" a key to render this into a goda_himalaya#action#render()-wrapped window
" yourself; this plugin opens no window of its own for it, same as every other
" picker. Lists every item-targeted (or, for "Refresh"/"Index full-text"/"Index
" status", list-targeted) action this file's own functions already provide, for
" discoverability -- not new behavior of its own; deliberately excludes pure
" navigation (jump_unread()/jump_read(),
" reload()/fulltext_index()/fulltext_status() covering the list-level actions
" worth including), and deliberately carries no keymap hint of its own in any
" label: the actual keys are the user's own config's choice to make, and a
" hardcoded one here could silently go stale against whatever the user
" actually bound. "Move"'s own entry is a Chain (see action.vim's own
" doc comment), not an Action: goda_himalaya#move#render() takes over this
" same already-open action window in place for its own target picker,
" rather than this needing a window of its own.
"
" goda_himalaya#envelope#actions() itself, note, ALSO never runs with this
" buffer current: {anchor -> goda_himalaya#action#render(goda_himalaya#envelope#
" actions(), anchor)} (bound to a key in the user's own config) is
" only CALLED once the action window already exists and is already
" focused -- so this function's own body, and every
" closure it returns, must reach this buffer's own state explicitly
" (getbufvar(), never a bare b:) wherever it is needed at all. The
" plain {-> goda_himalaya#envelope#...()} Actions below still look
" cursor/b:-based internally, and that is fine: select() itself
" returns to the anchor window (making it current again) BEFORE
" calling an Action, just never before calling a Chain -- see
" action.vim's own doc comment for exactly that distinction. Move's
" own Chain is the one place here that actually needs this buffer's
" own account/mailbox while still being the OTHER (action) buffer, so
" it resolves them via getbufvar(winbufnr(anchor), ...) using the
" anchor window id Chain itself is handed at call time, not a b:
" reference of its own.
function! goda_himalaya#envelope#actions() abort
  return [
        \ #{label: 'Open', Action: {-> goda_himalaya#envelope#open_current()}},
        \ #{label: 'Refresh (fetch new mail)', Action: {-> goda_himalaya#envelope#reload()}},
        \ #{label: 'Index full-text', Action: {-> goda_himalaya#envelope#fulltext_index()}},
        \ #{label: 'Index status', Action: {-> goda_himalaya#envelope#fulltext_status()}},
        \ #{label: 'Reply', Action: {-> goda_himalaya#envelope#reply_current()}},
        \ #{label: 'Forward', Action: {-> goda_himalaya#envelope#forward_current()}},
        \ #{label: 'Toggle seen', Action: {-> goda_himalaya#envelope#toggle_seen()}},
        \ #{label: 'Mark unseen (staged)', Action: {-> goda_himalaya#envelope#flag_staged(v:false, 'seen')}},
        \ #{label: 'Toggle flagged', Action: {-> goda_himalaya#envelope#toggle_flagged()}},
        \ #{label: 'Mark unflagged (staged)', Action: {-> goda_himalaya#envelope#flag_staged(v:false, 'flagged')}},
        \ #{label: 'Stage', Action: {-> goda_himalaya#envelope#stage_current()}},
        \ #{label: 'Unstage', Action: {-> goda_himalaya#envelope#unstage()}},
        \ #{label: 'Move', Chain: {anchor -> goda_himalaya#move#render(
        \   getbufvar(winbufnr(anchor), 'himalaya_account'),
        \   getbufvar(winbufnr(anchor), 'himalaya_mailbox'),
        \   {to -> goda_himalaya#envelope#move(to)}, anchor)}},
        \ #{label: 'Set flag color', Chain: {anchor -> goda_himalaya#flagcolor#render(
        \   {color -> goda_himalaya#envelope#set_flag_color(color)}, anchor)}},
        \ #{label: 'Delete', Action: {-> goda_himalaya#envelope#delete()}},
        \ #{label: 'Download attachments', Action: {-> goda_himalaya#envelope#download_attachments_prompt()}},
        \ #{label: 'Open in browser', Action: {-> goda_himalaya#envelope#open_in_browser()}},
        \ ]
endfunction

" Layout only: which fields the Go side gives, and their meaning (e.g.
" {sender}), is not decided here. The message id itself is left out: a
" person has no use for it, and (being variable-width) it threw off the
" columns after it. The leading 1-character staged column ('»' or ' ',
" see s:is_staged()) and the 3-character {marks} column (one each for
" seen/flagged/answered, blank where absent) butt directly against each
" other, no separating space, acting as one combined 4-character status
" prefix; both are sized to exactly that, not the wider gap the other
" columns get. %S pads/truncates by display cells, so wide (e.g. CJK)
" names keep the columns aligned. The sender column's own width is
" goda_himalaya#sender_width() (default 24, see goda_himalaya#config()), built
" into the format string itself since printf() has no dynamic-width
" placeholder of its own (unlike C's "%*d").
function! s:render_line(bufnr, envelope) abort
  let flags = a:envelope.flags
  let marks = (index(flags, 'seen') < 0 ? 'N' : ' ')
        \ . (index(flags, 'flagged') < 0 ? ' ' : '!')
        \ . (index(flags, 'answered') < 0 ? ' ' : 'R')
  let staged = s:is_staged(a:bufnr, a:envelope) ? '»' : ' '
  let w = goda_himalaya#sender_width()
  let fmt = printf('%%s%%-3S %%-16S  %%-%d.%dS  %%s', w, w)
  return printf(fmt,
        \ staged, marks, a:envelope.date[:15], a:envelope.sender, a:envelope.subject)
endfunction
