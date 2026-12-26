" A bundle view: one or more (account, mailbox, query)
" sources merged into a single list, newest first, filetype
" goda-himalaya-bundle. This plugin predefines none of its own -- every
" account's inbox merged into one, a particular sender's recent mail,
" everything with a given flag, a mailing list's own subject prefix,
" several mailboxes' worth of something at once, all of these are
" equally just a named entry in goda_himalaya#bundle_registry(), set
" in the user's own config, not this plugin: none exists unless
" configured. A single real account's own mailbox is a
" separate concept, goda_himalaya#accounts_registry() (see goda-himalaya-account-picker
" for how one of those expands into that account's own real mailboxes).
" One buffer per name, filetype goda-himalaya-bundle, bufname
" goda-himalaya://bundle/{name}. Each row carries its own {account}/
" {mailbox}, since rows may come from different sources; there is no
" single buffer-wide account/mailbox the way goda-himalaya-envelope has.
" Defines no keymaps; bind the functions below to whatever keys you
" like.
"
" goda_himalaya#bundle_registry(), set via goda_himalaya#config()'s own
" "bundles" (see autoload/goda_himalaya.vim), is {name: {display_name,
" sources: [{account, mailbox, query}], pages, default_action, page_size}}.
" {sources}' own {mailbox}/{query} are goda_himalaya#bundle_more()'s
" own source shape, and are always written explicitly (e.g. {mailbox:
" 'INBOX'} for "that account's own inbox"; there is no automatic
" resolution of an empty {mailbox} here) -- {query}, when given, is
" himalaya's own query language verbatim (`himalaya envelope search
" --help`), not anything this plugin adds on top of it -- e.g. a
" mailing list's own subject prefix is just a plain substring match
" ("subject [ml-np:" hits any subject containing it, not only ones
" starting with it: himalaya's own query language has no anchoring).
" {pages} (default 1) and {page_size} (default 0: see mergeSources'
" own defaultMailboxPageSize, Go side) together name a single target,
" {pages}*{page_size}: how many envelopes, newest first across EVERY
" one of {sources} combined, this merged view holds -- not a per-
" source count (a source whose own account is quiet could rightly
" contribute far fewer than this, or none at all, while a busy one
" contributes most of it). The Go side guarantees the result is
" correct down to that many, never merely "the top N independently
" sampled from each source" (see goda_himalaya#bundle_more()'s own
" doc comment for exactly what that means and why it matters).
" {default_action} (default none, see goda-himalaya-account-picker) is
" what the account picker runs instead of its own default of opening this
" entry's merged view, when selected there.
"
" Opening, refreshing, fetching new mail and loading more are all
" asynchronous: a Query'd source's own search can run as long as a slow
" backend's own IMAP SEARCH takes (minutes, not merely seconds, against
" some real servers), so none of them ever blocks waiting for it. Line 1
" is the header (autoload/goda_himalaya/header.vim), which says what is
" running ("loading...", "refreshing...", "fetching new mail...",
" "loading more...", or an action's own label) while it runs; the rows
" already drawn stay on screen and usable meanwhile, and are replaced only
" when the answer lands. Rows start at line 2 (s:lnum()/s:idx()).
"
" goda_himalaya#config()'s bundle_load_more_lines: how close (in lines) the cursor
" must get to the last loaded row before more is fetched automatically
" (default 5).
"
" Buffer-local state: b:himalaya_bundle_name, b:himalaya_bundle_sources
" (resolved from goda_himalaya#bundle_registry() at open time, each
" source additionally tagged with its own fetch granularity and its
" own call_timeout by s:resolve_sources(); a later goda_himalaya#config()
" call needs a fresh open to take effect), b:himalaya_bundle_page_size (that entry's own
" "page_size" above, likewise resolved only at open time),
" b:himalaya_page_count (how many {page_size}-sized pages of the WHOLE
" merged view are currently targeted; grows as more loads),
" b:himalaya_envelopes (row N <-> line N+2, see s:lnum()),
" b:himalaya_bundle_loaded (a load has landed at least once, so an empty
" list means "(no messages)" rather than "not loaded yet"),
" b:himalaya_bundle_loading (a list request -- open, refresh, fetch of
" new mail, or load-more -- is in flight; load-more itself checks this,
" so only one ever runs at a time), b:himalaya_bundle_loading_more (that
" request is specifically a LOAD-MORE, the only one that counts a page in
" advance, so the one whose page has to be handed back when something
" supersedes it), b:himalaya_bundle_list_job (the header status of that
" request), b:himalaya_bundle_exhausted (the most recent open/refresh/
" load-more's own mergeSources() result (Go side) already proved every
" source has nothing more to give -- see goda_himalaya#bundle_more()'s
" own doc comment on {exhausted} -- so there is no point even trying
" another load-more until the next refresh; a refresh clears it while it
" runs), b:himalaya_bundle_complete (the same answer, but kept as it is
" until rows are actually replaced again: whether the rows shown are
" everything the sources have), b:himalaya_bundle_missing ({index:
" floor}, every source -- by index into b:himalaya_bundle_sources -- that
" errored in that same most recent merge, so its rows are missing or cut
" short; its floor is the newest {at} the view held of it, -1 for "it had
" none at all", 0 for "unknown": see s:note_missing() and s:arrivals()),
" b:himalaya_bundle_stalled (the names, "{account}/{mailbox}", of the
" sources that failed in the answer that last paused load-more: nothing
" more can load until one of them answers again, or the load-more itself
" failed -- see s:note_stall()), b:himalaya_bundle_stall_retry_at (the
" time, as goda_himalaya#backoff#now() tells it, before which no
" load-more starts; 0 while load-more is not paused),
" b:himalaya_bundle_stall_delay (how many seconds that pause was, 0 for
" none yet: the next one is twice as long), b:himalaya_bundle_stall_error
" (the load-more error said last, so that it is said once),
" b:himalaya_bundle_request_id
" (bumped on every list request of any kind, so a stale answer -- one a
" later request has superseded, or one for a buffer already gone -- can be
" told apart and discarded), b:himalaya_bundle_gone (s:staged_key()s of
" rows moved or deleted from here while a list request was in flight, kept
" out of whatever it brings back: it may have read the mailbox before the
" move landed).
" b:himalaya_staged: {key: true}, the envelopes currently staged (see
" goda_himalaya#bundle#stage_current()), keyed by s:staged_key() (account,
" mailbox, id) -- independent of what fetch_new_mail()/refresh_all()/
" load-more currently have loaded (never reset by any of them); an
" action on the staged set un-stages the rows it acted on once it has
" succeeded, and an explicit, account-picker-driven switch to a different
" mailbox clears it (see goda-himalaya-account-picker's own
" s:open_and_close()) -- deliberately not every BufLeave, which would also
" fire just from opening a message to read (the same window's own :edit),
" dropping staging that was never actually abandoned.
" b:himalaya_prefetched: {key: true} too (same s:staged_key()), every
" envelope s:maybe_prefetch_body() has already asked
" goda_himalaya#prefetch_read() to warm -- never reset (a message's own
" raw body never goes stale the way its flags do), just grows by
" however many distinct envelopes the cursor has actually passed near
" over this buffer's own lifetime.

" Resolves {name} against goda_himalaya#bundle_registry(), throwing
" if there is no such entry.
function! s:lookup(name) abort
  let spec = goda_himalaya#bundle_spec(a:name)
  if empty(spec)
    throw printf('himalaya: no bundles registered as %s (see goda_himalaya#bundle_registry())', a:name)
  endif
  return spec
endfunction

" {sources} (a bundle spec's own "sources"), each tagged with
" its own fetch granularity, resolved once here (same time as
" b:himalaya_bundle_sources itself -- see the file header: a later
" goda_himalaya#config() call needs a fresh open to take effect): that
" source's own account's own goda_himalaya#account_page_size(), so a
" source agrees with that account's own envelope-list buffer on how
" many a single fetch holds (and so on the Go side's own cache key, see
" cache.go's cacheKey -- they legitimately share cached pages). This is
" NOT how many of that source's own envelopes end up displayed -- see
" the bundles spec's own "page_size" (b:himalaya_bundle_page_size
" below) for that; the two are unrelated (see mergeSources' own doc
" comment, Go side).
"
" Each is tagged the same way with call_timeout, its account's own
" goda_himalaya#account_call_timeout(): how many seconds each himalaya
" process run for that source may take before the source is given up on
" for the fetch (see sourceBound, Go side).
function! s:resolve_sources(sources) abort
  return map(copy(a:sources), {_, src -> extend(copy(src), #{
        \ page_size: goda_himalaya#account_page_size(src.account),
        \ call_timeout: goda_himalaya#account_call_timeout(src.account)
        \ })})
endfunction

" Opens (or reuses) the mailbox buffer named {name} (a key of
" goda_himalaya#bundle_registry()) and starts loading its first
" {pages} pages worth of its own page_size in the background (the entry's
" own "pages", default 1, unless {pages} overrides it -- see the file header
" for what {pages}*page_size actually targets): a fresh buffer shows only
" its header, busy, until the rows land. An already-open buffer is
" refreshed (goda_himalaya#bundle#refresh_all()), back to {pages} pages if
" given, else to as many as it was first opened with.
function! goda_himalaya#bundle#open(name, pages = 0) abort
  let spec = s:lookup(a:name)
  let bufname = printf('goda-himalaya://bundle/%s', a:name)
  " goda_himalaya#bufnr_exact(), not a plain bufnr(): this plugin's own
  " bufnames are built from user data (a registry name here), one of
  " which could happen to be a substring of another already-open
  " buffer's name (e.g. two registry entries "ml" and "ml-np") --
  " bufnr()'s own fallback to a partial match (see :help bufname())
  " would otherwise silently reuse that unrelated buffer instead of
  " opening a fresh one.
  let bufnr = goda_himalaya#bufnr_exact(bufname)
  let fresh = bufnr ==# -1
  if fresh
    execute 'edit' fnameescape(bufname)
  else
    execute 'buffer' bufnr
  endif
  setlocal filetype=goda-himalaya-bundle
  if fresh || !exists('b:himalaya_page_count')
    let b:himalaya_bundle_name = a:name
    let b:himalaya_bundle_sources = s:resolve_sources(get(spec, 'sources', []))
    let b:himalaya_bundle_page_size = get(spec, 'page_size', 0)
    let b:himalaya_bundle_pages = a:pages > 0 ? a:pages : get(spec, 'pages', 1)
    let b:himalaya_page_count = b:himalaya_bundle_pages
    let b:himalaya_bundle_loading = v:false
    let b:himalaya_bundle_loading_more = v:false
    let b:himalaya_bundle_exhausted = v:false
    let b:himalaya_bundle_missing = {}
    let b:himalaya_bundle_stalled = []
    let b:himalaya_bundle_stall_delay = 0
    let b:himalaya_bundle_stall_retry_at = 0
    let b:himalaya_bundle_stall_error = ''
    let b:himalaya_bundle_complete = v:false
    let b:himalaya_bundle_loaded = v:false
    let b:himalaya_bundle_request_id = 0
    let b:himalaya_envelopes = []
    augroup himalaya_bundle_load_more
      autocmd! * <buffer>
      autocmd CursorMoved <buffer> call s:maybe_load_more()
      " Updates an open preview pane to match the cursor (see
      " goda_himalaya#preview#schedule()); a no-op while none is open.
      autocmd CursorMoved <buffer> call goda_himalaya#preview#schedule()
      " Warms the message-body cache for whatever is nearby (see
      " s:maybe_prefetch_body()); a no-op once
      " goda_himalaya#config()'s read_prefetch_radius is 0 or below, or everything
      " currently nearby is already warmed.
      autocmd CursorMoved <buffer> call s:maybe_prefetch_body()
      " Closes this buffer's own attached preview pane (if any) once
      " it is genuinely gone -- bufhidden=hide means merely switching
      " away, or opening a different list view elsewhere, leaves this
      " buffer (and so its own preview) alone; only an explicit
      " :bwipeout/:bdelete should take it down too. goda-himalaya-bundle
      " never has a search form attached (see
      " autoload/goda_himalaya/search.vim's own file header: it is
      " envelope-only), so there is nothing else to close here.
      autocmd BufWipeout,BufDelete <buffer> call goda_himalaya#preview#close_for(str2nr(expand('<abuf>')))
    augroup END
  elseif a:pages > 0
    let b:himalaya_bundle_pages = a:pages
  endif
  if fresh || line('$') < s:first_lnum() || !goda_himalaya#header#shows(bufnr('%'), s:tag(bufnr('%')))
    call s:draw(bufnr('%'))
  endif
  call goda_himalaya#bundle#refresh_all()
  call goda_himalaya#auto#ensure()
  " The sender column shows recipients for rows of a sent or drafts
  " mailbox, which takes each source account's mailbox roles; redrawn as
  " each account's become known.
  let bufnr = bufnr('%')
  for account in uniq(sort(map(copy(b:himalaya_bundle_sources), 'v:val.account')))
    call goda_himalaya#load_mailbox_roles(account, {-> s:redraw_rows(bufnr)})
  endfor
  if fresh
    call cursor(s:first_lnum(), 1)
  endif
  return bufnr('%')
endfunction

" The line row {idx} (0-based) of b:himalaya_envelopes is drawn on, and
" the inverse. Line 1 is the header (autoload/goda_himalaya/header.vim);
" goda_himalaya#header#lines() is the one place that offset lives.
function! s:lnum(idx) abort
  return a:idx + 1 + goda_himalaya#header#lines()
endfunction

function! s:idx(lnum) abort
  return a:lnum - 1 - goda_himalaya#header#lines()
endfunction

" The first line a row can be on.
function! s:first_lnum() abort
  return 1 + goda_himalaya#header#lines()
endfunction

" What {bufnr}'s header says: the bundle's own display_name, or
" its registry name when it has none.
function! s:tag(bufnr) abort
  let name = getbufvar(a:bufnr, 'himalaya_bundle_name', '')
  return get(goda_himalaya#bundle_spec(name), 'display_name', name)
endfunction

" Starts a new list request for {bufnr}, superseding any in flight (whose
" answer is then discarded, see s:current_request()), with {label} in its
" header while it runs. Returns the request's id.
function! s:begin_list_request(bufnr, label) abort
  call s:end_list_request(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_bundle_request_id',
        \ getbufvar(a:bufnr, 'himalaya_bundle_request_id', 0) + 1)
  call setbufvar(a:bufnr, 'himalaya_bundle_loading', v:true)
  call setbufvar(a:bufnr, 'himalaya_bundle_list_job', goda_himalaya#header#begin(a:bufnr, a:label))
  " Removals made from here on may not be reflected in what this request
  " brings back (see s:remove_locally()).
  call setbufvar(a:bufnr, 'himalaya_bundle_gone', {})
  return getbufvar(a:bufnr, 'himalaya_bundle_request_id')
endfunction

" Discards whatever list request {bufnr} has in flight: its answer, should
" one still come, is dropped (s:current_request()), and its header status
" ends. For goda_himalaya#auto's watchdog, giving up on a fetch that never
" answered.
function! goda_himalaya#bundle#invalidate_inflight(bufnr) abort
  call s:give_back_load_more(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_bundle_request_id',
        \ getbufvar(a:bufnr, 'himalaya_bundle_request_id', 0) + 1)
  call s:end_list_request(a:bufnr)
endfunction

" The id of {bufnr}'s latest list request (see s:current_request()).
function! goda_himalaya#bundle#request_id(bufnr) abort
  return getbufvar(a:bufnr, 'himalaya_bundle_request_id', 0)
endfunction

" Marks {bufnr}'s list request as over and ends its header status.
function! s:end_list_request(bufnr) abort
  let job = getbufvar(a:bufnr, 'himalaya_bundle_list_job', 0)
  if job
    call goda_himalaya#header#end(a:bufnr, job)
    call setbufvar(a:bufnr, 'himalaya_bundle_list_job', 0)
  endif
  call setbufvar(a:bufnr, 'himalaya_bundle_loading', v:false)
  call setbufvar(a:bufnr, 'himalaya_bundle_loading_more', v:false)
endfunction

" Hands back the page a load-more in flight for {bufnr} counted in advance
" (s:maybe_load_more() increments b:himalaya_page_count before asking), for
" a caller about to discard that load-more: left there, it would put this
" view's own fetch depth one page ahead of what it actually holds, and the
" next load-more would ask for the page after the one nobody ever got.
function! s:give_back_load_more(bufnr) abort
  if getbufvar(a:bufnr, 'himalaya_bundle_loading_more', v:false)
    call setbufvar(a:bufnr, 'himalaya_page_count',
          \ max([1, getbufvar(a:bufnr, 'himalaya_page_count', 1) - 1]))
    call setbufvar(a:bufnr, 'himalaya_bundle_loading_more', v:false)
  endif
endfunction

" Takes in what {result}, the answer to an open, a refresh or a
" load-more (goda_himalaya#bundle_more()), says about loading more, and
" returns whether load-more is paused after it.
"
" It is paused when the answer is an error (every source failed, or no
" answer came in time) or is {stalled}: only sources that failed could
" give more, so asking again brings in nothing until one of them answers.
" The pause lasts goda_himalaya#backoff#next() seconds, longer with every
" such answer in a row; s:maybe_load_more() starts nothing before it is
" over, and the first load-more after it is the retry. Any other answer
" lifts the pause.
"
" Either way the header's note names the sources that failed in {result}
" ("unreachable: work/INBOX"), paused or not: their rows are missing from
" the view, which nothing else on screen says. An error naming none (no
" answer came in time) says nothing about which sources can be reached:
" the note stays as it is, and so do the names kept for the pause.
function! s:note_stall(bufnr, result) abort
  let names = get(a:result, 'failedNames', [])
  if type(names) != v:t_list
    let names = []
  endif
  let failed = !empty(get(a:result, 'error', ''))
  if !failed && !get(a:result, 'stalled', v:false)
    call s:clear_stall(a:bufnr)
    call s:note_unreachable(a:bufnr, names)
    return v:false
  endif
  let delay = goda_himalaya#backoff#next(getbufvar(a:bufnr, 'himalaya_bundle_stall_delay', 0))
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_delay', delay)
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_retry_at', goda_himalaya#backoff#now() + delay)
  if !failed || !empty(names)
    call setbufvar(a:bufnr, 'himalaya_bundle_stalled', copy(names))
    call s:note_unreachable(a:bufnr, names)
  endif
  return v:true
endfunction

" Lifts {bufnr}'s pause on load-more (s:note_stall()), and forgets how
" long it had grown and the error said for it.
function! s:clear_stall(bufnr) abort
  call setbufvar(a:bufnr, 'himalaya_bundle_stalled', [])
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_delay', 0)
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_retry_at', 0)
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_error', '')
endfunction

" Whether {bufnr}'s load-more is paused right now (s:note_stall()): false
" again once the pause has run out, so that the next load-more retries.
function! s:stall_holds(bufnr) abort
  let retry_at = getbufvar(a:bufnr, 'himalaya_bundle_stall_retry_at', 0)
  return retry_at > 0 && goda_himalaya#backoff#now() < retry_at
endfunction

" Says in {bufnr}'s header which sources could not be reached, {names}
" ("{account}/{mailbox}" each), or takes that away when there is none.
function! s:note_unreachable(bufnr, names) abort
  call goda_himalaya#header#note(a:bufnr,
        \ empty(a:names) ? '' : 'unreachable: ' . join(a:names, ', '))
endfunction

" Whether the answer to request {request_id} of {bufnr} is still wanted.
function! s:current_request(bufnr, request_id) abort
  return bufexists(a:bufnr)
        \ && getbufvar(a:bufnr, 'himalaya_bundle_request_id', -1) ==# a:request_id
endfunction

" {rows} without the ones moved or deleted from here while the request
" that fetched them was in flight (see s:remove_locally()).
function! s:without_gone(bufnr, rows) abort
  let gone = getbufvar(a:bufnr, 'himalaya_bundle_gone', {})
  return empty(gone) ? a:rows : filter(copy(a:rows), '!has_key(gone, s:staged_key(v:val))')
endfunction

" Re-fetches (bypassing the cache) the view's first pages -- as many as it
" was opened with, however far load-more had grown it, so a view left open
" for days costs no more to refresh than a new one; load-more fills the
" rest back in as the cursor nears the end -- in the background,
" returning immediately: a Query'd source's own search can run
" as long as a slow backend's own IMAP SEARCH takes, so this never blocks
" waiting for it (see the file header). The rows already drawn stay until
" the answer replaces them, every window's cursor then going back onto the
" envelope it was on (by account, mailbox and id) if that is still there.
" Also clears "exhausted" (see the file header): a refresh may well turn up
" more than there was, even at the same page count, if new mail arrived.
" Its answer decides anew whether load-more is paused (s:note_stall()), so
" this is also how to retry a source that could not be reached without
" waiting the pause out.
function! goda_himalaya#bundle#refresh_all() abort
  if &filetype !=# 'goda-himalaya-bundle'
    return
  endif
  call s:refresh_all(bufnr('%'))
endfunction

" goda_himalaya#bundle#refresh_all() for {bufnr}, which needs neither to
" be current nor to be in a window. With {reset} false it keeps the page
" count the view has grown to instead: for recovering from a fetch of new
" mail that could not be merged, where shrinking the view would throw the
" cursor off whatever the user had scrolled to. {auto}: started by (or on
" behalf of) an automatic fetch, see goda_himalaya#bundle#fetch_new_mail_for().
" {fetching}: standing in for a fetch of new mail that could not bound
" what arrived, so what the refresh brings in above the rows already held
" is new mail, shown and announced as such (s:announce_arrivals()).
function! s:refresh_all(bufnr, reset = v:true, auto = v:false, fetching = v:false) abort
  call goda_himalaya#auto#stamp(a:bufnr)
  let loaded = getbufvar(a:bufnr, 'himalaya_bundle_loaded', v:false)
  let label = a:auto ? 'checking mail...' : loaded ? 'refreshing...' : 'loading...'
  let request_id = s:begin_list_request(a:bufnr, label)
  if a:reset
    call setbufvar(a:bufnr, 'himalaya_page_count',
          \ getbufvar(a:bufnr, 'himalaya_bundle_pages', 1))
  endif
  if !a:auto
    " Asked for by hand: should load-more be paused again after it
    " (s:note_stall()), the pause starts over from the shortest.
    call setbufvar(a:bufnr, 'himalaya_bundle_stall_delay', 0)
  endif
  " {complete}: whether the view this replaces holds all its sources have
  " (s:note_missing(), s:arrivals()).
  let token = #{bufnr: a:bufnr, requestId: request_id, auto: a:auto, fetching: a:fetching,
        \ complete: getbufvar(a:bufnr, 'himalaya_bundle_complete', v:false)}
  call setbufvar(a:bufnr, 'himalaya_bundle_exhausted', v:false)
  if !goda_himalaya#bundle_more('goda_himalaya#bundle#_reload_loaded', token,
        \ getbufvar(a:bufnr, 'himalaya_bundle_sources'),
        \ getbufvar(a:bufnr, 'himalaya_page_count'), v:true,
        \ getbufvar(a:bufnr, 'himalaya_bundle_page_size'),
        \ a:auto ? goda_himalaya#auto#timeout() : 0)
    call s:end_list_request(a:bufnr)
    call s:report(token, 'himalaya: could not start the request', v:true)
  endif
endfunction

" Says {msg} about the list request {token} belongs to: always for one the
" user asked for, and for an automatic one (see
" goda_himalaya#bundle#fetch_new_mail_for()) only when it is an {error}.
function! s:report(token, msg, error = v:false) abort
  if !get(a:token, 'auto', v:false)
    echomsg a:msg
  elseif a:error
    call goda_himalaya#auto#report_error(a:token.bufnr, a:msg)
  endif
endfunction

" Ends the automatic list request {token} belongs to (a no-op for any
" other): an error-free end clears the last error reported, and every
" window on its buffer gets the load-more that could not start while the
" request ran (load-more is CursorMoved-driven, so nothing else would
" start it before the cursor moves).
function! s:auto_settled(token, ok) abort
  if !get(a:token, 'auto', v:false) || !bufexists(a:token.bufnr)
    return
  endif
  if a:ok
    call goda_himalaya#auto#succeeded(a:token.bufnr)
  endif
  for winid in win_findbuf(a:token.bufnr)
    call win_execute(winid, 'call s:maybe_load_more()')
  endfor
endfunction


" How many of each source's own newest held ids goda_himalaya#bundle#
" fetch_new_mail() sends along as its boundary. More than one so that rows
" another client deleted do not cost the walk its boundary; a page's worth
" is plenty, since anything past that means the arrivals are not boundable
" from here anyway.
const s:held_ids_per_source = 25

" Every source's own newest held ids, as a List PARALLEL TO
" b:himalaya_bundle_sources: entry i is source i's own ids, newest first.
" By index, not by (account, mailbox): two sources may share a mailbox (a
" plain listing and a query over it, say) and must not share a boundary.
" Every row carries the index it came from (UnifiedEnvelope.Source).
function! s:held_ids(bufnr) abort
  let held = map(range(len(getbufvar(a:bufnr, 'himalaya_bundle_sources', []))), '[]')
  for envelope in getbufvar(a:bufnr, 'himalaya_envelopes', [])
    let i = get(envelope, 'source', -1)
    if i < 0 || i >= len(held) || len(held[i]) >= s:held_ids_per_source
      continue
    endif
    call add(held[i], envelope.id)
  endfor
  return held
endfunction

" {new} merged into {old}, both already newest-first, by date.
"
" NOT a plain prepend any more: a query source is re-evaluated over this
" view's own range rather than walked (see goda_himalaya#bundle_new()),
" so a message that newly matches one comes back with whatever Date: it has
" always had -- which may belong anywhere in the list, not on top of it.
"
" Ordered the way the Go side orders a merge (byDateDesc): date descending,
" ties broken by account, then mailbox, then id, so a row lands in the same
" place here as it would after a refresh. A row whose date does not parse
" carries {at} 0 and sorts last, as a zero time does there.
function! s:merge_by_date(new, old) abort
  if empty(a:new)
    return a:old
  endif
  let out = []
  let i = 0
  let j = 0
  while i < len(a:new) && j < len(a:old)
    if s:newer(a:new[i], a:old[j])
      call add(out, a:new[i])
      let i += 1
    else
      call add(out, a:old[j])
      let j += 1
    endif
  endwhile
  return out + a:new[i :] + a:old[j :]
endfunction

" Whether {a} sorts before {b} in a newest-first merge.
function! s:newer(a, b) abort
  let at_a = get(a:a, 'at', 0)
  let at_b = get(a:b, 'at', 0)
  if at_a != at_b
    return at_a > at_b
  endif
  if a:a.account !=# a:b.account
    return a:a.account <# a:b.account
  endif
  if a:a.mailbox !=# a:b.mailbox
    return a:a.mailbox <# a:b.mailbox
  endif
  return a:a.id <# a:b.id
endfunction

" Fetches whatever arrived above what this view already holds, per source,
" in the background, and merges it in by date (s:merge_by_date(), not a
" plain prepend: a re-evaluated query source can answer with rows
" belonging anywhere in the list) -- leaving every row already merged
" where it is and every window's cursor on the envelope it was on. The
" cheap half of refreshing: goda_himalaya#bundle#refresh_all() re-merges
" the view's first pages across every source, whereas this reads
" only as far down each source as its own boundary (see
" goda_himalaya#bundle_new()).
"
" Falls back to refresh_all() when any source's boundary could not be
" found, or when nothing is held yet -- in either case there is nothing
" to merge onto. In the first case what the re-merge brings in is still
" announced as new mail (goda_himalaya#bundle#_reload_loaded()).
function! goda_himalaya#bundle#fetch_new_mail() abort
  if &filetype !=# 'goda-himalaya-bundle'
    return
  endif
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr('%'))
endfunction

" goda_himalaya#bundle#fetch_new_mail() for {bufnr}, which needs neither
" to be current nor to be in a window.
"
" {opts}.auto set means the fetch was started by the automatic fetch
" (autoload/goda_himalaya/auto.vim): its header says "checking mail...",
" it reports nothing but an error that differs from the last one (see
" goda_himalaya#auto#report_error()), and once it is over every window on
" {bufnr} gets the load-more the fetch held off.
function! goda_himalaya#bundle#fetch_new_mail_for(bufnr, opts = {}) abort
  if !bufexists(a:bufnr) || getbufvar(a:bufnr, '&filetype') !=# 'goda-himalaya-bundle'
    return
  endif
  let auto = get(a:opts, 'auto', v:false)
  let bufnr = a:bufnr
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes', [])
  if empty(envelopes)
    " Nothing to bound against: refreshed instead. Once the view has
    " loaded, what that brings into it is new mail (s:arrivals()).
    call s:refresh_all(bufnr, v:true, auto,
          \ getbufvar(bufnr, 'himalaya_bundle_loaded', v:false))
    return
  endif
  " A load-more in flight is about to be superseded and its answer
  " discarded, so its page goes back.
  call s:give_back_load_more(bufnr)
  " Whether this view holds everything its sources have: only then can a
  " source contributing no rows at all be bounded (see
  " goda_himalaya#bundle_new()).
  " b:himalaya_bundle_complete rather than _exhausted, which a refresh
  " clears while it runs and does not put back if its answer is never
  " applied.
  let complete = getbufvar(bufnr, 'himalaya_bundle_complete', v:false)
  " The oldest DATED row on screen dates the bottom of this view, which is
  " how far down a query source has to be re-evaluated (see
  " goda_himalaya#bundle_new()). Not simply the last row: one whose
  " own date is missing or unparseable carries {at} 0 and sorts last of all,
  " and taking its empty date as the bound would leave every query source
  " unbounded and send every fetch into a full refresh.
  let since = ''
  let floor_at = 0
  for envelope in reverse(copy(envelopes))
    if get(envelope, 'at', 0) > 0
      let since = get(envelope, 'date', '')
      let floor_at = envelope.at
      break
    endif
  endfor
  let held = s:held_ids(bufnr)
  call goda_himalaya#auto#stamp(bufnr)
  " {complete}/{floorAt} travel so the callback can drop what the bound's own
  " slack let through (see goda_himalaya#bundle#_new_loaded()).
  let token = #{bufnr: bufnr, complete: complete, floorAt: floor_at, auto: auto,
        \ requestId: s:begin_list_request(bufnr,
        \   auto ? 'checking mail...' : 'fetching new mail...')}
  if !goda_himalaya#bundle_new('goda_himalaya#bundle#_new_loaded', token,
        \ getbufvar(bufnr, 'himalaya_bundle_sources'), held, complete, since,
        \ max([1, goda_himalaya#option('fetch_new_mail_max_pages')]),
        \ auto ? goda_himalaya#auto#timeout() : 0)
    call s:end_list_request(bufnr)
    call s:report(token, 'himalaya: could not start the request', v:true)
  endif
endfunction

" goda_himalaya#bundle_new()'s own callback for the above.
function! goda_himalaya#bundle#_new_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !s:current_request(bufnr, a:token.requestId)
    return
  endif
  call s:end_list_request(bufnr)
  if !empty(get(a:result, 'error', ''))
    " The rows stay: nothing was merged in, so what is drawn is still
    " exactly this view's own list.
    call s:report(a:token, 'himalaya: fetch new mail failed: ' . a:result.error, v:true)
    call s:auto_settled(a:token, v:false)
    return
  endif
  let failed = get(a:result, 'failed', [])
  if !empty(get(a:result, 'unbounded', []))
    " At least one source could not say where its arrivals stop, so
    " merging what did come back would leave a gap under it. Re-merge
    " everything instead -- once, by bufnr, however many windows show it.
    " A source that failed here is left for the re-merge to report, so
    " that it is said once. Should the re-merge's answer be put off or
    " superseded, whatever runs next reports it instead.
    call s:report(a:token, 'himalaya: cannot bound what arrived; refreshing all of it')
    call s:refresh_all(bufnr, v:false, get(a:token, 'auto', v:false), v:true)
    return
  endif
  " A source that errored outright rather than answering. Its own rows
  " stay (they are still this view's own), and its boundary has not
  " moved, so the next fetch picks its arrivals up -- but saying nothing
  " at all would read as "no new mail" for it. Said with the count when
  " by hand (s:announce_arrivals()), on its own when automatic.
  let unreachable = empty(failed) ? '' : 'could not reach ' . join(failed, ', ')
  if !empty(unreachable) && get(a:token, 'auto', v:false)
    call s:report(a:token, 'himalaya: ' . unreachable, v:true)
  endif
  " Every source answered, so whatever paused load-more (s:note_stall())
  " is over; the load-more s:auto_settled() starts below, or the cursor's
  " next move, brings back the rows that source was missing. With some
  " still failing the pause stays as it is, and the header names them.
  if empty(failed)
    call s:clear_stall(bufnr)
  endif
  call s:note_unreachable(bufnr, failed)
  if get(a:token, 'auto', v:false) && goda_himalaya#auto#user_busy(bufnr)
    call goda_himalaya#auto#put_off(bufnr)
    return
  endif
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes')
  let arrived = s:without_gone(bufnr, get(a:result, 'envelopes', []))
  " Deduplicated against what is held, for the same reason the envelope
  " list does it: a boundary row another client removed can let a row
  " already held come back as an arrival.
  let seen = {}
  for envelope in envelopes
    let seen[s:staged_key(envelope)] = v:true
  endfor
  " A query source bounded against a truncated view is asked for two days
  " more than the view covers, because `after` reads the Date: header's own
  " calendar day and a sender's offset can put a genuinely newer message on
  " an earlier one (see boundedQuery, merge.go). What that slack lets
  " through is older than this view's last row and belongs BELOW it, not in
  " it: keeping it would show one source's rows over a stretch the others
  " contribute nothing to. A row with no usable date ({at} 0) is never
  " dropped -- there is nothing to compare it against.
  let floor_at = get(a:token, 'floorAt', 0)
  let bounded = !get(a:token, 'complete', v:false) && floor_at > 0
  let merged = []
  for envelope in arrived
    if has_key(seen, s:staged_key(envelope))
      continue
    endif
    if bounded && get(envelope, 'at', 0) > 0 && envelope.at < floor_at
      continue
    endif
    let seen[s:staged_key(envelope)] = v:true
    call add(merged, envelope)
  endfor
  call s:replace_rows(bufnr, s:merge_by_date(merged, envelopes))
  call s:announce_arrivals(a:token, merged, unreachable)
  call s:auto_settled(a:token, empty(failed))
endfunction

" Shows and announces {arrived}, the new mail a fetch has just put into
" the list request {token} belongs to: every window showing it scrolls up
" so what arrived is in view, the cursor on the envelope it was on
" (goda_himalaya#show_newest()); the arrivals are read ahead; and the
" count is reported, `User GodaHimalaya:NewMail` firing for them.
"
" {arrived} is v:null when what arrived cannot be told (s:arrivals()):
" nothing is scrolled or announced, and only that much is said.
"
" {unreachable}, when not empty, goes in front of the count on the same
" line ("could not reach x; 2 new"), so a fetch by hand says one line.
function! s:announce_arrivals(token, arrived, unreachable = '') abort
  let bufnr = a:token.bufnr
  let prefix = 'himalaya: ' . (empty(a:unreachable) || get(a:token, 'auto', v:false)
        \ ? '' : a:unreachable . '; ')
  if type(a:arrived) != v:t_list
    call s:report(a:token, prefix . 'refreshed; cannot tell what is new')
    return
  endif
  if !empty(a:arrived)
    for winid in win_findbuf(bufnr)
      call win_execute(winid, 'call goda_himalaya#show_newest()')
    endfor
    call s:prefetch_arrivals(bufnr, a:arrived)
  endif
  call s:report(a:token, prefix . (empty(a:arrived) ? 'no new mail'
        \ : printf('%d new', len(a:arrived))))
  if !empty(a:arrived)
    call goda_himalaya#_fire_new_mail(bufnr, a:arrived, get(a:token, 'auto', v:false))
  endif
endfunction

" The rows of {after} that are not in {before} and sit above the last
" dated row of {before} still in it: what a refresh standing in for a
" fetch of new mail brought in. Rows below that are where the view's
" bottom moved, not arrivals; a row with no usable date sorts last of
" all, so it marks no bottom (only when no dated row is left does the
" last row held at all). A row in the same second as that bottom row,
" put above it only by the tie-break (account, mailbox, id), is taken
" for new too: rare enough to leave.
"
" A source {missing} names (b:himalaya_bundle_missing as it was before
" this merge) failed when {before} was merged, so its rows are missing or
" cut short there and coming back now: of its rows only those newer than
" the newest the view held of it -- before it failed, or in {before} --
" are taken for new: all of them when it is known to have had none (-1),
" and none when that is unknown and it never held a dated row (0).
"
" With {before} empty -- a view that had loaded and held nothing -- every
" row of {after} is new, but for those same rows of a missing source,
" when that view was {complete}; when it was not, what it lacked may be
" what is coming in now (its rows moved or deleted, the rest of the
" mailbox not loaded yet), and v:null says nothing can be told.
" Otherwise v:null, not [], when no row of {before} is left in a
" non-empty {after}, or only rows with no usable date, which mark no
" bottom: then nothing can be told apart.
function! s:arrivals(before, after, missing, complete) abort
  if empty(a:after)
    return []
  endif
  let held = {}
  for envelope in a:before
    let held[s:staged_key(envelope)] = v:true
  endfor
  " Each missing source's own newest {at} held, 0 for none.
  let skip = s:newest_held(a:before, a:missing)
  if empty(a:before)
    if !a:complete
      return v:null
    endif
    " A loaded view that held nothing, and all there was: all of it arrived.
    return filter(copy(a:after), {_, e -> s:new_from_source(skip, e)})
  endif
  let last = -1
  let last_dated = -1
  for i in range(len(a:after))
    if has_key(held, s:staged_key(a:after[i]))
      let last = i
      if get(a:after[i], 'at', 0) > 0
        let last_dated = i
      endif
    endif
  endfor
  if last_dated < 0
    return v:null
  endif
  return filter(a:after[0 : last_dated], {_, e -> !has_key(held, s:staged_key(e))
        \ && s:new_from_source(skip, e)})
endfunction

" Whether {envelope}'s source lets it be new: one not in {floor} (see
" s:arrivals()) always does; one in it, only when newer than its own
" entry there, or at all when that is -1, and never when it is 0.
function! s:new_from_source(floor, envelope) abort
  let i = get(a:envelope, 'source', -1)
  if !has_key(a:floor, i) || a:floor[i] < 0
    return v:true
  endif
  return a:floor[i] > 0 && get(a:envelope, 'at', 0) > a:floor[i]
endfunction

" {floor} ({index: at}) with each entry raised to the newest {at} of that
" source's own dated rows in {rows}: a copy, {floor} itself left alone.
function! s:newest_held(rows, floor) abort
  let newest = copy(a:floor)
  for envelope in a:rows
    let i = get(envelope, 'source', -1)
    " Dated rows only: an undated one says nothing about what is newer,
    " and would turn -1 ("it had none at all") into 0 ("unknown").
    if has_key(newest, i) && get(envelope, 'at', 0) > 0
      let newest[i] = max([newest[i], envelope.at])
    endif
  endfor
  return newest
endfunction

" Records in {bufnr}'s own b:himalaya_bundle_missing the sources {failed}
" (indices) of the merge that is about to replace {before}, its rows:
" each with the newest {at} the view held of it, from {before} or from
" when it was already missing, so that its rows coming back can still be
" told from its mail arriving (s:arrivals()). A source newly failing
" starts from what the merge {before} came from says of it, and is then
" raised to its own newest dated row in {before}, if it has one: that
" merge answered for it with nothing above the view's bottom, so the
" view's last dated row is as new as any it has; or, when that view was
" {complete} (held all its sources have), -1, all it holds being in
" {before}; or, with no dated row in {before} at all, 0 (unknown).
" Returns what was recorded before.
function! s:note_missing(bufnr, before, failed, complete) abort
  let old = getbufvar(a:bufnr, 'himalaya_bundle_missing', {})
  if type(old) != v:t_dict
    let old = {}
  endif
  let bottom = 0
  for envelope in reverse(copy(a:before))
    if get(envelope, 'at', 0) > 0
      let bottom = envelope.at
      break
    endif
  endfor
  let missing = {}
  for i in a:failed
    let missing[i] = has_key(old, i) ? old[i] : a:complete ? -1 : bottom
  endfor
  call setbufvar(a:bufnr, 'himalaya_bundle_missing', s:newest_held(a:before, missing))
  return old
endfunction

" goda_himalaya#bundle_more()'s own callback for goda_himalaya#bundle#
" refresh_all()'s own fetch (open included). {token} is exactly what that
" call passed: {bufnr, requestId, auto, fetching, complete}. Discarded as stale (not
" applied) if a later list request has superseded it.
function! goda_himalaya#bundle#_reload_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !s:current_request(bufnr, a:token.requestId)
    return
  endif
  call s:end_list_request(bufnr)
  if !empty(get(a:result, 'error', ''))
    " The rows already drawn stay; only a later refresh can move them on.
    call s:report(a:token, 'himalaya: load failed: ' . a:result.error, v:true)
    " Before s:auto_settled(), whose load-more would otherwise go straight
    " back to the sources that have just failed.
    call s:note_stall(bufnr, a:result)
    call s:auto_settled(a:token, v:false)
    return
  endif
  if get(a:token, 'auto', v:false) && goda_himalaya#auto#user_busy(bufnr)
    call goda_himalaya#auto#put_off(bufnr)
    return
  endif
  " See goda_himalaya#bundle_more()'s own doc comment for
  " {exhausted}: skips s:maybe_load_more() ever starting one for a merged
  " view already known to have nothing more -- the common case for a small
  " merged view (e.g. a handful of unseen messages).
  call setbufvar(bufnr, 'himalaya_bundle_exhausted', get(a:result, 'exhausted', v:false))
  call setbufvar(bufnr, 'himalaya_bundle_loaded', v:true)
  " A view that only a failed source could add to never starts a
  " load-more at all, the one s:auto_settled() offers below included.
  call s:note_stall(bufnr, a:result)
  let failed = get(a:result, 'failed', [])
  let before = getbufvar(bufnr, 'himalaya_envelopes', [])
  let missing = s:note_missing(bufnr, before, failed, get(a:token, 'complete', v:false))
  let after = s:without_gone(bufnr, a:result.envelopes)
  call setbufvar(bufnr, 'himalaya_bundle_complete', get(a:result, 'exhausted', v:false))
  call s:replace_rows(bufnr, after)
  " Said for the same reason goda_himalaya#bundle#_new_loaded() says it,
  " and spelled the same: silence would read as "no new mail" for those
  " sources, or as their rows being gone. A fetch by hand says it with
  " the count, on one line.
  let unreachable = empty(failed) ? ''
        \ : 'could not reach ' . join(get(a:result, 'failedNames', []), ', ')
  let fetching = get(a:token, 'fetching', v:false)
  if !empty(unreachable) && (!fetching || get(a:token, 'auto', v:false))
    call s:report(a:token, 'himalaya: ' . unreachable, v:true)
  endif
  if fetching
    " Nothing left, some source failing: that is not "no new mail".
    call s:announce_arrivals(a:token, empty(after) && !empty(failed)
          \ ? v:null : s:arrivals(before, after, missing, get(a:token, 'complete', v:false)),
          \ unreachable)
  endif
  call s:auto_settled(a:token, empty(failed))
endfunction

" Draws {bufnr} from scratch: its header, then b:himalaya_envelopes, one
" row per line -- or "(no messages)" once a load has found nothing, and
" nothing at all before the first one has landed. Needs no window; every
" window that shows it gets its flag colours, and
" `User GodaHimalaya:EnvelopesListed` fires in each.
function! s:draw(bufnr) abort
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  if !empty(envelopes)
    let lines = map(copy(envelopes), {_, e -> s:render_line(a:bufnr, e)})
  else
    let lines = getbufvar(a:bufnr, 'himalaya_bundle_loaded', v:false) ? ['(no messages)'] : []
  endif
  call setbufvar(a:bufnr, 'himalaya_header_tag', s:tag(a:bufnr))
  call goda_himalaya#header#replace(a:bufnr, lines)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
    " A plain `User` autocmd, not a bespoke pub/sub: a listener reads this
    " buffer's own state rather than being handed a payload, so it fires in
    " each window showing it, never against whatever buffer is current.
    call win_execute(winid, 'call s:doautocmd_envelopes_listed()')
  endfor
endfunction

" Vim (unlike Neovim) prints "No matching autocommands" to the message
" history on every doautocmd of an event with no listener; this guards
" that.
function! s:doautocmd_envelopes_listed() abort
  if exists('#User#GodaHimalaya:EnvelopesListed')
    doautocmd <nomodeline> User GodaHimalaya:EnvelopesListed
  endif
endfunction

" Replaces {bufnr}'s rows with {envelopes} and redraws it, every window
" showing it keeping its cursor on the envelope it was on (by account,
" mailbox and id: ids are only unique within one mailbox, and this view
" may merge several) -- read from each window before the swap, since the
" rows the cursors' line numbers index change with it.
function! s:replace_rows(bufnr, envelopes) abort
  let wins = win_findbuf(a:bufnr)
  let keys = map(copy(wins), {_, w -> s:key_at(a:bufnr, getcurpos(w)[1])})
  let rows = map(copy(wins), {_, w -> getcurpos(w)[1] - getwininfo(w)[0].topline})
  call setbufvar(a:bufnr, 'himalaya_envelopes', a:envelopes)
  call s:draw(a:bufnr)
  for i in range(len(wins))
    call win_execute(wins[i], 'call s:restore_cursor(' . string(keys[i]) . ')')
    call win_execute(wins[i], 'call goda_himalaya#keep_screen_row(' . rows[i] . ')')
  endfor
endfunction

" Redraws {bufnr}'s rows as they are, every window's cursor staying on its
" envelope: for a change in how rows render, not in which rows there are.
" No-op once the buffer is gone or before anything has loaded.
function! s:redraw_rows(bufnr) abort
  if !bufexists(a:bufnr) || empty(getbufvar(a:bufnr, 'himalaya_envelopes', []))
    return
  endif
  call s:replace_rows(a:bufnr, getbufvar(a:bufnr, 'himalaya_envelopes'))
endfunction

" The s:staged_key() of the row {bufnr} draws on line {lnum}, or ''.
function! s:key_at(bufnr, lnum) abort
  let idx = s:idx(a:lnum)
  let envelope = idx < 0 ? {} : get(getbufvar(a:bufnr, 'himalaya_envelopes', []), idx, {})
  return empty(envelope) ? '' : s:staged_key(envelope)
endfunction

" Puts the cursor on the row whose s:staged_key() is {key}, or, if it is
" gone, the closest line still in range.
function! s:restore_cursor(key) abort
  if !empty(a:key)
    for i in range(len(b:himalaya_envelopes))
      if s:staged_key(b:himalaya_envelopes[i]) ==# a:key
        call cursor(s:lnum(i), 1)
        return
      endif
    endfor
  endif
  call s:clamp_cursor()
endfunction

" Keeps the cursor off the header and inside the buffer.
function! s:clamp_cursor() abort
  call cursor(max([min([line('.'), line('$')]), min([s:first_lnum(), line('$')])]), 1)
endfunction

" Bound to CursorMoved on every mailbox buffer (see goda_himalaya#bundle#
" open()). Once the cursor is within goda_himalaya#config()'s bundle_load_more_lines
" (default 5) rows of the last loaded one, starts (asynchronously, see
" goda_himalaya#bundle_more()) a fetch of one more page per source,
" saying "loading more..." in the header meanwhile, so scrolling past what
" is loaded so far reveals older mail instead of just running out.
" No-ops before the first load has landed, while any list request is
" already in flight, or once b:himalaya_bundle_exhausted is known true --
" until the next goda_himalaya#bundle#refresh_all(). Also while load-more
" is paused (s:note_stall()): the last answer said only a source that
" failed could give more, or was itself an error, and the cursor of a
" short view is always this close to its last row.
"
" The fetch is bounded like an automatic one (goda_himalaya#auto#timeout()):
" nobody is waiting on it, and one that never answered would leave the
" view "loading more..." for good, which also keeps the automatic fetch
" off it (goda_himalaya#header#busy()).
function! s:maybe_load_more() abort
  if b:himalaya_bundle_loading || b:himalaya_bundle_exhausted
        \ || !get(b:, 'himalaya_bundle_loaded', v:false)
        \ || s:stall_holds(bufnr('%'))
    return
  endif
  let threshold = goda_himalaya#option('bundle_load_more_lines')
  if line('.') < line('$') - threshold
    return
  endif
  let bufnr = bufnr('%')
  let token = #{bufnr: bufnr, requestId: s:begin_list_request(bufnr, 'loading more...')}
  let b:himalaya_bundle_loading_more = v:true
  let b:himalaya_page_count += 1
  if !goda_himalaya#bundle_more('goda_himalaya#bundle#_more_loaded', token,
        \ b:himalaya_bundle_sources, b:himalaya_page_count, v:false, b:himalaya_bundle_page_size,
        \ goda_himalaya#auto#timeout())
    " Could not even start (e.g. the RPC call itself failed): undo the
    " bookkeeping above so the next approach to the bottom retries.
    call s:give_back_load_more(bufnr)
    call s:end_list_request(bufnr)
  endif
endfunction

" See autoload/goda_himalaya/envelope.vim's own
" goda_himalaya#envelope#maybe_prefetch_body() for the full doc comment;
" identical here except for how each row's own account/mailbox is found
" (this buffer's rows carry their own).
function! s:maybe_prefetch_body() abort
  let radius = goda_himalaya#option('read_prefetch_radius')
  if radius <= 0 || !exists('b:himalaya_envelopes')
    return
  endif
  let b:himalaya_prefetched = get(b:, 'himalaya_prefetched', {})
  let items = []
  for lnum in range(max([s:first_lnum(), line('.') - radius]), min([line('$'), line('.') + radius]))
    let envelope = get(b:himalaya_envelopes, s:idx(lnum), {})
    if empty(envelope)
      continue
    endif
    let key = s:staged_key(envelope)
    if has_key(b:himalaya_prefetched, key)
      continue
    endif
    let b:himalaya_prefetched[key] = v:true
    call add(items, #{account: envelope.account, mailbox: envelope.mailbox, id: envelope.id})
  endfor
  if !empty(items)
    call goda_himalaya#prefetch_read(items)
  endif
endfunction

" See autoload/goda_himalaya/envelope.vim's own s:prefetch_arrivals();
" the same here. {arrived} is newest first already, as s:merge_by_date()
" needs it to be.
function! s:prefetch_arrivals(bufnr, arrived) abort
  let radius = goda_himalaya#option('read_prefetch_radius')
  if radius <= 0
    return
  endif
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:maybe_prefetch_body()')
  endfor
  let prefetched = getbufvar(a:bufnr, 'himalaya_prefetched', {})
  call setbufvar(a:bufnr, 'himalaya_prefetched', prefetched)
  let items = []
  for envelope in a:arrived[: 2 * radius]
    let key = s:staged_key(envelope)
    if !has_key(prefetched, key)
      let prefetched[key] = v:true
      call add(items, #{account: envelope.account, mailbox: envelope.mailbox, id: envelope.id})
    endif
  endfor
  if !empty(items)
    call goda_himalaya#prefetch_read(items)
  endif
endfunction

" goda_himalaya#bundle_more()'s callback for the load-more
" s:maybe_load_more() started. {token} is exactly what that call passed:
" {bufnr, requestId}. Discarded as stale (not applied) if a later list
" request has superseded it. The answer is the whole re-merged view, which
" replaces the rows (by bufnr, so whether or not a window shows it).
"
" An answer that got no further pauses load-more (s:note_stall()) and
" hands back the page s:maybe_load_more() counted for it, so that the
" retries of a long outage do not leave the view's fetch depth pages
" ahead of what it holds: an error always, and a stalled answer unless it
" still added rows (the healthy sources' last ones), which that page then
" paid for. An error is said once, not again for every retry that fails
" the same way.
function! goda_himalaya#bundle#_more_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !s:current_request(bufnr, a:token.requestId)
    return
  endif
  let error = get(a:result, 'error', '')
  if !empty(error)
    " Before s:end_list_request(), which forgets that this was a
    " load-more with a page to hand back.
    call s:give_back_load_more(bufnr)
    call s:end_list_request(bufnr)
    let said = getbufvar(bufnr, 'himalaya_bundle_stall_error', '')
    call s:note_stall(bufnr, a:result)
    if said !=# error
      call setbufvar(bufnr, 'himalaya_bundle_stall_error', error)
      echomsg 'himalaya: load more failed: ' . error
    endif
    return
  endif
  let before = getbufvar(bufnr, 'himalaya_envelopes', [])
  let after = s:without_gone(bufnr, a:result.envelopes)
  let stalled = s:note_stall(bufnr, a:result)
  if stalled && len(after) <= len(before)
    call s:give_back_load_more(bufnr)
  endif
  call s:end_list_request(bufnr)
  " See goda_himalaya#bundle_more()'s own doc comment for
  " {exhausted}: the Go side's own authoritative answer for "every
  " source has nothing more".
  call setbufvar(bufnr, 'himalaya_bundle_exhausted', get(a:result, 'exhausted', v:false))
  " Never complete: a view that held all its sources have loads no more.
  call s:note_missing(bufnr, before, get(a:result, 'failed', []), v:false)
  call setbufvar(bufnr, 'himalaya_bundle_complete', get(a:result, 'exhausted', v:false))
  call s:replace_rows(bufnr, after)
endfunction

" goda_himalaya#envelope#jump_unread()/jump_read()'s goda-himalaya-bundle
" equivalent -- see goda_himalaya#envelope#jump_unread()'s own doc comment
" (s:jump_by_seen() there) for what happens at either end.
function! s:jump_by_seen(seen, dir) abort
  if &filetype !=# 'goda-himalaya-bundle' || !exists('b:himalaya_envelopes')
    return
  endif
  let idx = s:idx(line('.')) + a:dir
  if idx < 0 && a:dir > 0
    " From the header, the next one down starts at the first row.
    let idx = 0
  endif
  while idx >= 0 && idx < len(b:himalaya_envelopes)
    if (index(b:himalaya_envelopes[idx].flags, 'seen') >= 0) ==# a:seen
      call cursor(s:lnum(idx), 1)
      return
    endif
    let idx += a:dir
  endwhile
endfunction

function! goda_himalaya#bundle#jump_unread(dir) abort
  call s:jump_by_seen(v:false, a:dir)
endfunction

function! goda_himalaya#bundle#jump_read(dir) abort
  call s:jump_by_seen(v:true, a:dir)
endfunction

" The envelope under the cursor (with its own {account}/{mailbox}), or
" {} if none (the cursor on the header, an empty view, or outside this
" filetype).
function! goda_himalaya#bundle#current() abort
  if &filetype !=# 'goda-himalaya-bundle' || !exists('b:himalaya_envelopes')
    return {}
  endif
  let idx = s:idx(line('.'))
  return idx < 0 ? {} : get(b:himalaya_envelopes, idx, {})
endfunction

" Opens a read buffer for the envelope under the cursor, passing this
" buffer and row along as goda_himalaya#open()'s own {origin}: the read
" buffer marks the row seen here itself once its own fetch succeeds (see
" goda_himalaya#bundle#mark_seen_locally()), and goda_himalaya#read#next()/
" prev() step to its neighbours from it. No-op if none.
function! goda_himalaya#bundle#open_current() abort
  let envelope = goda_himalaya#bundle#current()
  if empty(envelope)
    return
  endif
  call goda_himalaya#open(envelope.account, envelope.mailbox, envelope.id,
        \ #{bufnr: bufnr('%'), idx: s:idx(line('.'))})
endfunction

" See goda_himalaya#envelope#'s own s:color_relevant_flags for why.
let s:color_relevant_flags = ['flagged', '$mailflagbit0', '$mailflagbit1', '$mailflagbit2']

" Adds {add_flags} and removes {remove_flags} on the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes, locally
" only, and re-renders just that one line -- see
" goda_himalaya#envelope#mark_flags_locally()'s own doc comment for why
" (bufnr, idx) rather than current(). No-op if {idx} is out of range
" (e.g. the view changed in between) or nothing actually changes. Public
" (not s:) so goda_himalaya#read#flag() can call it too.
" mark_flags_by_id() is the one to use once the list may have changed
" since {idx} was read.
function! goda_himalaya#bundle#mark_flags_locally(bufnr, idx, add_flags, remove_flags) abort
  if s:apply_flags(a:bufnr, a:idx, a:add_flags, a:remove_flags)
    call s:rehighlight_if_colored(a:bufnr, a:add_flags + a:remove_flags)
  endif
endfunction

" mark_flags_locally() for every row of {bufnr} that is {ids} of
" {account}/{mailbox}, wherever those rows are by now -- for an operation
" whose answer comes back in the background, after the view may have
" grown, shrunk or been refreshed. Rows no longer in it are skipped.
function! goda_himalaya#bundle#mark_flags_by_id(bufnr, account, mailbox, ids, add_flags, remove_flags) abort
  if !bufexists(a:bufnr)
    return
  endif
  let want = s:key_set(a:account, a:mailbox, a:ids)
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  let changed = v:false
  for i in range(len(envelopes))
    if has_key(want, s:staged_key(envelopes[i]))
      let changed = s:apply_flags(a:bufnr, i, a:add_flags, a:remove_flags) || changed
    endif
  endfor
  if changed
    call s:rehighlight_if_colored(a:bufnr, a:add_flags + a:remove_flags)
  endif
endfunction

" {ids} of {account}/{mailbox} as a set of s:staged_key()s.
function! s:key_set(account, mailbox, ids) abort
  let keys = {}
  for id in a:ids
    let keys[s:staged_key(#{account: a:account, mailbox: a:mailbox, id: id})] = v:true
  endfor
  return keys
endfunction

" The flag change itself, and the redraw of its one line; whether
" anything changed.
function! s:apply_flags(bufnr, idx, add_flags, remove_flags) abort
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  if a:idx < 0 || a:idx >= len(envelopes)
    return v:false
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
  if changed
    call s:redraw_line(a:bufnr, a:idx, envelopes[a:idx])
  endif
  return changed
endfunction

" A "seen"/"answered" change -- by far the more frequent kind, firing on
" every single message opened -- can never actually change a color; only
" re-highlight the whole list when one of {flags} can.
function! s:rehighlight_if_colored(bufnr, flags) abort
  let touched = map(copy(a:flags), {_, f -> tolower(f)})
  if !empty(filter(touched, {_, f -> index(s:color_relevant_flags, f) >= 0}))
    for winid in win_findbuf(a:bufnr)
      call win_execute(winid, 'call s:highlight_flags()')
    endfor
  endif
endfunction

" goda_himalaya#bundle#mark_flags_locally()'s own single-flag case -- see
" goda_himalaya#envelope#mark_flag_locally()'s own doc comment.
function! goda_himalaya#bundle#mark_flag_locally(bufnr, idx, iana, add) abort
  call goda_himalaya#bundle#mark_flags_locally(a:bufnr, a:idx,
        \ a:add ? [a:iana] : [], a:add ? [] : [a:iana])
endfunction

" goda_himalaya#envelope#'s own s:highlight_flags(): re-applies
" goda_himalaya#flag_color_highlight() from this buffer's own
" b:himalaya_envelopes directly, for a win_execute() caller that does
" not itself make this buffer current -- avoids string()-serializing
" (and win_execute() re-parsing) what can be a large list.
function! s:highlight_flags() abort
  call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
endfunction

" See goda_himalaya#envelope#mark_seen_locally()'s own doc comment for why
" this is kept as its own name.
function! goda_himalaya#bundle#mark_seen_locally(bufnr, idx) abort
  call goda_himalaya#bundle#mark_flag_locally(a:bufnr, a:idx, 'seen', v:true)
endfunction

" Runs an operation on {bufnr}'s rows in the background, saying {label} in
" its header until it finishes -- see goda_himalaya#envelope#'s own s:run()
" for the contract ({Start}({Done}) starts it; {Then}({x}) runs after).
function! s:run(bufnr, label, Start, Then) abort
  let job = goda_himalaya#header#begin(a:bufnr, a:label)
  let bufnr = a:bufnr
  let Then = a:Then
  if !a:Start({x -> s:finish(bufnr, job, Then, x)})
    call goda_himalaya#header#end(a:bufnr, job)
  endif
endfunction

function! s:finish(bufnr, job, Then, x) abort
  call goda_himalaya#header#end(a:bufnr, a:job)
  if bufexists(a:bufnr)
    call a:Then(a:x)
  endif
endfunction

" What the header says while {iana} is being added ({add}) or removed.
function! s:flag_label(add, iana) abort
  if a:iana ==# 'seen'
    return a:add ? 'marking seen...' : 'marking unseen...'
  elseif a:iana ==# 'flagged'
    return a:add ? 'flagging...' : 'unflagging...'
  endif
  return printf('%s %s...', a:add ? 'adding' : 'removing', a:iana)
endfunction

" Adds ({add} true) or removes {iana} on every group of {groups} (see
" s:group_by_mailbox()) in the background, one request per group, and
" shows the change on each group's rows once ITS request has succeeded,
" un-staging them when {unstage}. A group that fails leaves its rows (and
" staging) alone.
function! s:flag_groups(bufnr, groups, add, iana, unstage) abort
  let add = a:add
  let iana = a:iana
  for g in a:groups
    call s:flag_group(a:bufnr, g, add ? [iana] : [], add ? [] : [iana], a:unstage,
          \ s:flag_label(add, iana),
          \ {grp, Done -> goda_himalaya#flag_async(grp.account, grp.mailbox, add, [iana], grp.ids, Done)})
  endfor
endfunction

" One group's flag change: {Request}({group}, {Done}) starts it; on
" success {add_flags}/{remove_flags} are shown on its rows.
function! s:flag_group(bufnr, group, add_flags, remove_flags, unstage, label, Request) abort
  let bufnr = a:bufnr
  let g = a:group
  let add_flags = a:add_flags
  let remove_flags = a:remove_flags
  let unstage = a:unstage
  let Request = a:Request
  call s:run(a:bufnr, a:label, {Done -> Request(g, Done)},
        \ {ok -> ok ? s:flagged(bufnr, g, add_flags, remove_flags, unstage) : 0})
endfunction

function! s:flagged(bufnr, group, add_flags, remove_flags, unstage) abort
  if a:unstage
    call s:unstage_group(a:bufnr, a:group)
  endif
  call goda_himalaya#bundle#mark_flags_by_id(a:bufnr, a:group.account, a:group.mailbox,
        \ a:group.ids, a:add_flags, a:remove_flags)
endfunction

" Toggles flag {iana} ('seen'|'flagged'|'answered'|'draft') on the
" envelope under the cursor, in the background; the row changes once the
" server has made the change. No-op if none.
function! goda_himalaya#bundle#toggle_flag_current(iana) abort
  let envelope = goda_himalaya#bundle#current()
  if empty(envelope)
    return
  endif
  call s:flag_groups(bufnr('%'), s:group_by_mailbox([envelope]),
        \ index(envelope.flags, a:iana) < 0, a:iana, v:false)
endfunction

" goda_himalaya#envelope#mark()'s equivalent here: adds ({add} true) or
" removes flag {iana} on the staged set if it is non-empty, else on the
" envelope under the cursor.
function! goda_himalaya#bundle#mark(add, iana) abort
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#flag_staged(a:add, a:iana)
    return
  endif
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:flag_groups(bufnr('%'), s:group_by_mailbox([envelope]), a:add, a:iana, v:false)
  endif
endfunction

" {envelopes}' own grouping by (account, mailbox): one entry
" #{account, mailbox, ids} per distinct pair, in first-seen order --
" since, unlike goda-himalaya-envelope, a merged view's rows may come from
" different ones and every flag/move/copy/delete request is scoped to a
" single (account, mailbox). Shared by s:range_groups()/s:staged_groups().
function! s:group_by_mailbox(envelopes) abort
  let groups = []
  let index_by_key = {}
  for envelope in a:envelopes
    let key = envelope.account . "\x01" . envelope.mailbox
    if !has_key(index_by_key, key)
      let index_by_key[key] = len(groups)
      call add(groups, #{account: envelope.account, mailbox: envelope.mailbox, ids: []})
    endif
    call add(groups[index_by_key[key]].ids, envelope.id)
  endfor
  return groups
endfunction

" {line1}..{line2} (1-based buffer lines, inclusive)'s own envelopes,
" grouped by (account, mailbox) (s:group_by_mailbox()). Skips the header
" and any line past b:himalaya_envelopes' own end (a stale selection
" outliving a refresh that shrank the list); an unset line("'<") (0)
" contributes nothing -- see goda_himalaya#envelope#'s own s:range_ids()
" for the same guard.
function! s:range_groups(line1, line2) abort
  let envelopes = []
  for lnum in range(max([a:line1, s:first_lnum()]), a:line2)
    let envelope = get(b:himalaya_envelopes, s:idx(lnum), {})
    if !empty(envelope)
      call add(envelopes, envelope)
    endif
  endfor
  return s:group_by_mailbox(envelopes)
endfunction

" {groups}' own distinct account names.
function! s:range_accounts(groups) abort
  let accounts = {}
  for g in a:groups
    let accounts[g.account] = v:true
  endfor
  return keys(accounts)
endfunction

" goda_himalaya#bundle#toggle_flag_current()'s range equivalent: one
" background flag request per (account, mailbox) group in the selection
" (see s:range_groups()), each group's rows showing the change once its
" own request succeeds. {add} is explicit, unlike toggle_flag_current()'s
" own per-envelope inference: a multi-row selection has no single
" "currently has it or not" to toggle from. No-op if the range is empty.
function! goda_himalaya#bundle#flag_range(add, iana, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if !empty(groups)
    call s:flag_groups(bufnr('%'), groups, a:add, a:iana, v:false)
  endif
endfunction

" Re-renders {bufnr}'s own row {idx} from {envelope} as it is right now --
" the "toggle modifiable, setbufline, toggle back" dance every single-line
" local update here needs around s:render_line().
function! s:redraw_line(bufnr, idx, envelope) abort
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, s:lnum(a:idx), s:render_line(a:bufnr, a:envelope))
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

" Adds ({stage} true) or removes ({stage} false) the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes from its
" own b:himalaya_staged (see the file header), redrawing just that one
" line -- see goda_himalaya#envelope#stage_at()'s own doc comment. No-op
" if {idx} is out of range (in particular < 0: the header, or an unset
" line("'<")/line("'>"), which get()'s own negative-index-from-the-end
" List indexing would otherwise read as the *last* envelope).
function! goda_himalaya#bundle#stage_at(bufnr, idx, stage) abort
  if a:idx < 0
    return
  endif
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  let envelope = get(envelopes, a:idx, {})
  if empty(envelope)
    return
  endif
  let staged = getbufvar(a:bufnr, 'himalaya_staged', {})
  let key = s:staged_key(envelope)
  if a:stage
    let staged[key] = v:true
  elseif has_key(staged, key)
    call remove(staged, key)
  endif
  call setbufvar(a:bufnr, 'himalaya_staged', staged)
  call s:redraw_line(a:bufnr, a:idx, envelope)
endfunction

" goda_himalaya#bundle#stage_current()/unstage_current()/stage_range()/
" unstage_range()'s own cursor/range-based entry point: just
" goda_himalaya#bundle#stage_at() against this buffer itself.
function! s:set_staged(lnum, stage) abort
  call goda_himalaya#bundle#stage_at(bufnr('%'), s:idx(a:lnum), a:stage)
endfunction

" goda_himalaya#envelope#stage_current()'s equivalent here.
function! goda_himalaya#bundle#stage_current() abort
  call s:set_staged(line('.'), v:true)
endfunction

function! goda_himalaya#bundle#unstage_current() abort
  call s:set_staged(line('.'), v:false)
endfunction

function! goda_himalaya#bundle#stage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:true)
  endfor
endfunction

function! goda_himalaya#bundle#unstage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:false)
  endfor
endfunction

" See goda_himalaya#envelope#stage_visual_range()'s own doc comment for
" why this reads line("'<")/line("'>") itself, and when to use it.
function! goda_himalaya#bundle#stage_visual_range() abort
  call goda_himalaya#bundle#stage_range(line("'<"), line("'>"))
endfunction

" goda_himalaya#bundle#stage_visual_range()'s inverse.
function! goda_himalaya#bundle#unstage_visual_range() abort
  call goda_himalaya#bundle#unstage_range(line("'<"), line("'>"))
endfunction


" The distinct (account, mailbox) pairs this mailbox buffer's own
" b:himalaya_envelopes currently represents: what the finder's global
" mode restricts itself to, so indexing needs to cover exactly these
" too (see fulltext_index()/fulltext_status() below).
function! goda_himalaya#bundle#pairs() abort
  let seen = {}
  let pairs = []
  for e in b:himalaya_envelopes
    let key = e.account . "\x01" . e.mailbox
    if !has_key(seen, key)
      let seen[key] = 1
      call add(pairs, [e.account, e.mailbox])
    endif
  endfor
  return pairs
endfunction

" Opens the finder over this buffer's own currently loaded envelopes.
" Unlike goda_himalaya#envelope#open_finder(), no normalizing is needed:
" a mailbox view's own rows already carry their own account/mailbox
" each (see UnifiedEnvelope, Go side).
function! goda_himalaya#bundle#open_finder() abort
  call goda_himalaya#finder#open(b:himalaya_envelopes)
endfunction

" Starts (or no-ops if already running) a background full-text
" indexing pass for every one of pairs()' own (account, mailbox) pairs
" -- goda_himalaya#fulltext_index() is per (account, mailbox); a
" mailbox view may span several, so this starts one pass per pair
" currently shown here (without this, the finder's global mode would
" almost always come up empty for one of these) -- echoing which
" happened for each (see goda_himalaya#fulltext_index_message()).
function! goda_himalaya#bundle#fulltext_index() abort
  for [account, mailbox] in goda_himalaya#bundle#pairs()
    echomsg goda_himalaya#fulltext_index_message(account, mailbox)
  endfor
endfunction

" Every one of pairs()' own (account, mailbox) pairs' current full-text
" indexing progress, echoed one line each (see
" goda_himalaya#fulltext_status_message()).
function! goda_himalaya#bundle#fulltext_status() abort
  for [account, mailbox] in goda_himalaya#bundle#pairs()
    echomsg goda_himalaya#fulltext_status_message(account, mailbox)
  endfor
endfunction

" goda_himalaya#envelope#clear_staged()'s equivalent here: un-stages
" everything and redraws so every '»' marker disappears, the cursor
" staying on its envelope. A local redraw, not goda_himalaya#bundle#
" refresh_all(): nothing about b:himalaya_envelopes itself changed, only
" the staged overlay on top of it -- which matters since
" goda-himalaya-account-picker's own s:open_and_close() calls this right
" before switching the anchor window away to a different mailbox
" entirely. No-op if nothing is staged.
function! goda_himalaya#bundle#clear_staged() abort
  if &filetype !=# 'goda-himalaya-bundle' || empty(get(b:, 'himalaya_staged', {}))
    return
  endif
  let b:himalaya_staged = {}
  call s:replace_rows(bufnr('%'), b:himalaya_envelopes)
endfunction

" This buffer's own currently staged envelopes (see the file header)
" still among b:himalaya_envelopes, in buffer order -- for a caller
" that wants the envelopes themselves (e.g. goda_himalaya#bundle#
" move_picker_params() picking a best-effort "exclude" mailbox for the
" move picker) without having to know s:staged_key()'s own format. A
" staged envelope no longer among what is currently loaded is left
" out, same as s:staged_groups().
function! goda_himalaya#bundle#staged_envelopes() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return []
  endif
  return filter(copy(b:himalaya_envelopes), {_, e -> has_key(staged, s:staged_key(e))})
endfunction

" See goda_himalaya#envelope#unstage()'s own doc comment.
function! goda_himalaya#bundle#unstage() abort
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#clear_staged()
  else
    call goda_himalaya#bundle#unstage_current()
  endif
endfunction

" See goda_himalaya#envelope#actions()'s own doc comment (no keymap hints
" in the labels, for the same reason).
function! goda_himalaya#bundle#actions() abort
  return [
        \ #{label: 'Open', Action: {-> goda_himalaya#bundle#open_current()}},
        \ #{label: 'Fetch new mail', Action: {-> goda_himalaya#bundle#fetch_new_mail()}},
        \ #{label: 'Refresh all', Action: {-> goda_himalaya#bundle#refresh_all()}},
        \ #{label: 'Index full-text', Action: {-> goda_himalaya#bundle#fulltext_index()}},
        \ #{label: 'Index status', Action: {-> goda_himalaya#bundle#fulltext_status()}},
        \ #{label: 'Reply', Action: {-> goda_himalaya#bundle#reply_current()}},
        \ #{label: 'Forward', Action: {-> goda_himalaya#bundle#forward_current()}},
        \ #{label: 'Mark seen', Action: {-> goda_himalaya#bundle#mark(v:true, 'seen')}},
        \ #{label: 'Mark unseen', Action: {-> goda_himalaya#bundle#mark(v:false, 'seen')}},
        \ #{label: 'Mark flagged', Action: {-> goda_himalaya#bundle#mark(v:true, 'flagged')}},
        \ #{label: 'Mark unflagged', Action: {-> goda_himalaya#bundle#mark(v:false, 'flagged')}},
        \ #{label: 'Stage', Action: {-> goda_himalaya#bundle#stage_current()}},
        \ #{label: 'Unstage', Action: {-> goda_himalaya#bundle#unstage()}},
        \ #{label: 'Move', Chain: function('s:move_chain')},
        \ #{label: 'Set flag color', Chain: {anchor -> goda_himalaya#flagcolor#render(
        \   {color -> goda_himalaya#bundle#set_flag_color(color)}, anchor)}},
        \ #{label: 'Delete', Action: {-> goda_himalaya#bundle#delete()}},
        \ #{label: 'Download attachments', Action: {-> goda_himalaya#bundle#download_attachments_prompt()}},
        \ #{label: 'Open in browser', Action: {-> goda_himalaya#bundle#open_in_browser()}},
        \ ]
endfunction

" goda_himalaya#bundle#move_picker_params()'s own {}-refusal handling for
" goda_himalaya#bundle#actions()'s own "Move" Chain. Unlike
" goda_himalaya#envelope#actions()'s own Move Chain (a one-line lambda,
" {account, mailbox} always just this buffer's own two, captured into
" locals up front), move_picker_params() here is itself cursor/staged-
" set dependent -- it cannot be computed ahead of time the same way,
" and by the time a Chain actually runs, the CURRENT buffer is this
" action menu's own, not this one (so calling it directly here, with
" THIS buffer no longer current, would see none of that correctly).
" win_execute() against {anchor} (this buffer's own window, still very
" much alive and showing it) runs it back with this buffer genuinely
" current again, the same reason e.g. goda_himalaya#account_picker#
" toggle_global_in_context() exists.
function! s:capture_move_params() abort
  let s:move_params = goda_himalaya#bundle#move_picker_params()
endfunction

" win_execute() captures :echomsg the same way execute() does (nothing
" reaches the screen or :messages -- confirmed empirically), so
" move_picker_params()'s own {error} cannot just be echoed from inside
" s:capture_move_params() above, which only ever runs THROUGH
" win_execute(); it has to surface here instead, back in this Chain's
" own ordinary (non-win_execute) execution. s:move_params is reset
" before every call in case a:anchor has since become invalid: a
" win_execute() on a gone window id is simply a no-op, no error, which
" would otherwise silently reuse whatever the previous call happened
" to leave behind.
function! s:move_chain(anchor) abort
  let s:move_params = {}
  call win_execute(a:anchor, 'call s:capture_move_params()')
  if has_key(s:move_params, 'error')
    echomsg 'himalaya: ' . s:move_params.error
    return
  endif
  if empty(s:move_params)
    return
  endif
  call goda_himalaya#move#render(s:move_params.account, s:move_params.exclude,
        \ {to -> goda_himalaya#bundle#move(to)}, a:anchor)
endfunction

" {groups}' own staged equivalent of s:range_groups(): every currently
" staged envelope (see the file header) still among b:himalaya_envelopes,
" grouped by (account, mailbox) the same way. A staged envelope no
" longer among what is currently loaded contributes nothing, rather
" than erroring.
function! s:staged_groups() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return []
  endif
  return s:group_by_mailbox(filter(copy(b:himalaya_envelopes),
        \ {_, e -> has_key(staged, s:staged_key(e))}))
endfunction

" Removes {group}'s own ids (account, mailbox, ids) from {bufnr}'s
" b:himalaya_staged and redraws those rows -- what a staged-set action
" does for each (account, mailbox) group once ITS request has succeeded:
" one group's request can fail while another's succeeds, and the failed
" one's envelopes should stay staged for a retry. Only those ids:
" whatever was staged while the request ran stays staged.
function! s:unstage_group(bufnr, group) abort
  let staged = getbufvar(a:bufnr, 'himalaya_staged', {})
  if empty(staged)
    return
  endif
  let want = s:key_set(a:group.account, a:group.mailbox, a:group.ids)
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  for i in range(len(envelopes))
    let key = s:staged_key(envelopes[i])
    if has_key(want, key) && has_key(staged, key)
      call remove(staged, key)
      call s:redraw_line(a:bufnr, i, envelopes[i])
    endif
  endfor
  " Staged rows no longer in the list (moved away meanwhile) go too.
  for key in keys(want)
    if has_key(staged, key)
      call remove(staged, key)
    endif
  endfor
  call setbufvar(a:bufnr, 'himalaya_staged', staged)
endfunction

" goda_himalaya#bundle#flag_range()'s staged-set equivalent: one
" background flag request per (account, mailbox) group among the currently
" staged envelopes; each group is un-staged and shows the change once its
" own request has succeeded. No-op if nothing is staged.
function! goda_himalaya#bundle#flag_staged(add, iana) abort
  let groups = s:staged_groups()
  if !empty(groups)
    call s:flag_groups(bufnr('%'), groups, a:add, a:iana, v:true)
  endif
endfunction

" Opens a compose buffer replying to the envelope under the cursor.
" No-op if none.
function! goda_himalaya#bundle#reply_current() abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call goda_himalaya#draft#reply(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#bundle#reply_current()'s forward equivalent.
function! goda_himalaya#bundle#forward_current() abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call goda_himalaya#draft#forward(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" Saves the attachments of every one of {envelopes} ({attachment_ids}, all
" of them when empty -- only meaningful for a single message) to {dir}
" (himalaya's own configured downloads-dir when empty), in the background,
" one request per message (a single-message concept, so nothing to batch,
" whether they share an (account, mailbox) or not). Reports the combined
" total once all have finished; "0 attachment(s)" is not an error. The
" messages that succeeded are un-staged when {unstage}.
function! s:download_envelopes(bufnr, envelopes, attachment_ids, dir, unstage) abort
  let tally = #{left: len(a:envelopes), total: 0, ok: 0, failed: 0}
  for e in a:envelopes
    call s:download_one(a:bufnr, tally, s:group_by_mailbox([e])[0], a:attachment_ids, a:dir, a:unstage)
  endfor
endfunction

" One message of s:download_envelopes(), in its own function so that its
" lambdas close over its own {group} rather than the loop's variable.
function! s:download_one(bufnr, tally, group, attachment_ids, dir, unstage) abort
  let bufnr = a:bufnr
  let tally = a:tally
  let g = a:group
  let attachment_ids = a:attachment_ids
  let dir = a:dir
  let unstage = a:unstage
  call s:run(a:bufnr, 'downloading attachments...',
        \ {Done -> goda_himalaya#download_attachments_async(g.account, g.mailbox, g.ids[0],
        \   attachment_ids, dir, Done)},
        \ {n -> s:downloaded(bufnr, tally, g, n, dir, unstage)})
endfunction

function! s:downloaded(bufnr, tally, group, n, dir, unstage) abort
  let a:tally.left -= 1
  if a:n < 0
    let a:tally.failed += 1
  else
    let a:tally.total += a:n
    let a:tally.ok += 1
    if a:unstage
      call s:unstage_group(a:bufnr, a:group)
    endif
  endif
  if a:tally.left > 0
    return
  endif
  echomsg printf('himalaya: saved %d attachment(s)%s%s%s', a:tally.total,
        \ a:tally.ok + a:tally.failed > 1 ? printf(' from %d message(s)', a:tally.ok) : '',
        \ empty(a:dir) ? '' : ' to ' . a:dir,
        \ a:tally.failed > 0 ? printf(' (%d failed)', a:tally.failed) : '')
endfunction

" goda_himalaya#envelope#download_attachments_current()'s equivalent here.
" No-op if none.
function! goda_himalaya#bundle#download_attachments_current(attachment_ids = [], dir = '') abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:download_envelopes(bufnr('%'), [envelope], a:attachment_ids, a:dir, v:false)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_prompt()'s equivalent
" here: downloads the staged set's own attachments if it is non-empty,
" else the envelope under the cursor's.
function! goda_himalaya#bundle#download_attachments_prompt() abort
  let dir = input('Download attachments to (blank: himalaya default): ', '', 'dir')
  redraw | echo
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#download_attachments_staged(dir)
  else
    call goda_himalaya#bundle#download_attachments_current([], dir)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_staged()'s equivalent
" here. No-op if nothing is staged.
function! goda_himalaya#bundle#download_attachments_staged(dir) abort
  let envelopes = goda_himalaya#bundle#staged_envelopes()
  if !empty(envelopes)
    call s:download_envelopes(bufnr('%'), envelopes, [], a:dir, v:true)
  endif
endfunction

" Opens the text/html part of every one of {envelopes} in the system's own
" browser, fetching each in the background; the ones that had one are
" un-staged when {unstage}.
function! s:browse_envelopes(bufnr, envelopes, unstage) abort
  for e in a:envelopes
    call s:browse_one(a:bufnr, s:group_by_mailbox([e])[0], a:unstage)
  endfor
endfunction

" One message of s:browse_envelopes() (see s:download_one() for why a
" function of its own).
function! s:browse_one(bufnr, group, unstage) abort
  let bufnr = a:bufnr
  let g = a:group
  let unstage = a:unstage
  call s:run(a:bufnr, 'opening in the browser...',
        \ {Done -> goda_himalaya#open_in_browser_async(g.account, g.mailbox, g.ids[0], Done)},
        \ {ok -> ok && unstage ? s:unstage_group(bufnr, g) : 0})
endfunction

" goda_himalaya#envelope#open_in_browser_current()'s equivalent here.
" No-op if none.
function! goda_himalaya#bundle#open_in_browser_current() abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:browse_envelopes(bufnr('%'), [envelope], v:false)
  endif
endfunction

" goda_himalaya#envelope#open_in_browser_staged()'s equivalent here.
" No-op if nothing is staged.
function! goda_himalaya#bundle#open_in_browser_staged() abort
  let envelopes = goda_himalaya#bundle#staged_envelopes()
  if !empty(envelopes)
    call s:browse_envelopes(bufnr('%'), envelopes, v:true)
  endif
endfunction

" goda_himalaya#envelope#open_in_browser()'s equivalent here.
function! goda_himalaya#bundle#open_in_browser() abort
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#open_in_browser_staged()
  else
    call goda_himalaya#bundle#open_in_browser_current()
  endif
endfunction

" Drops every row of {bufnr} whose s:staged_key() is in {keys} (a set) and
" redraws, fetching nothing: move/delete took them out of their mailbox,
" so those rows are simply gone. A list request still running is let
" finish -- it may have read the mailbox before the removal landed, so
" {keys} are remembered (b:himalaya_bundle_gone) and kept out of whatever
" it brings back -- except a load-more, which is superseded instead (its
" page handed back): its re-merge was computed against rows that are no
" longer all there. Each window's cursor stays on its line number rather
" than its envelope, which is usually one of the rows that went.
function! s:remove_locally(bufnr, keys) abort
  if empty(a:keys) || !bufexists(a:bufnr)
    return
  endif
  if getbufvar(a:bufnr, 'himalaya_bundle_loading_more', v:false)
    call s:give_back_load_more(a:bufnr)
    call s:end_list_request(a:bufnr)
    call setbufvar(a:bufnr, 'himalaya_bundle_request_id',
          \ getbufvar(a:bufnr, 'himalaya_bundle_request_id', 0) + 1)
  endif
  call setbufvar(a:bufnr, 'himalaya_bundle_gone',
        \ extend(getbufvar(a:bufnr, 'himalaya_bundle_gone', {}), a:keys))
  let wins = win_findbuf(a:bufnr)
  let lnums = map(copy(wins), {_, w -> getcurpos(w)[1]})
  let keys = a:keys
  call setbufvar(a:bufnr, 'himalaya_envelopes', filter(copy(getbufvar(a:bufnr, 'himalaya_envelopes', [])),
        \ {_, e -> !has_key(keys, s:staged_key(e))}))
  call s:draw(a:bufnr)
  for i in range(len(wins))
    call win_execute(wins[i], printf('call cursor(%d, 1)', lnums[i]))
    call win_execute(wins[i], 'call s:clamp_cursor()')
    call win_execute(wins[i], 'call s:maybe_load_more()')
  endfor
endfunction

" Moves (or deletes, {to} '') every group of {groups} in the background,
" one request per group, each group's rows dropped from this view (and
" un-staged) once its own request has succeeded -- no refresh: they are no
" longer in their mailbox.
function! s:remove_groups(bufnr, groups, to) abort
  for g in a:groups
    call s:remove_group(a:bufnr, g, a:to)
  endfor
endfunction

" One group of s:remove_groups() (see s:download_one() for why a function
" of its own).
function! s:remove_group(bufnr, group, to) abort
  let bufnr = a:bufnr
  let g = a:group
  let to = a:to
  if empty(to)
    let label = len(g.ids) > 1 ? printf('deleting %d messages...', len(g.ids)) : 'deleting...'
    let Start = {Done -> goda_himalaya#delete_async(g.account, g.mailbox, g.ids, Done)}
  else
    let label = printf('moving to %s...', to)
    let Start = {Done -> goda_himalaya#move_async(g.account, g.mailbox, to, g.ids, Done)}
  endif
  call s:run(bufnr, label, Start, {ok -> ok ? s:removed(bufnr, g) : 0})
endfunction

function! s:removed(bufnr, group) abort
  call s:unstage_group(a:bufnr, a:group)
  call s:remove_locally(a:bufnr, s:key_set(a:group.account, a:group.mailbox, a:group.ids))
endfunction

" Moves the envelope under the cursor to mailbox {to} in its own account,
" in the background, then drops its row from this view. No-op if none.
function! goda_himalaya#bundle#move_current(to) abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:remove_groups(bufnr('%'), s:group_by_mailbox([envelope]), a:to)
  endif
endfunction

" goda_himalaya#bundle#move_current()'s range equivalent. Unlike
" goda_himalaya#bundle#flag_range()/delete_range(), refuses outright (a
" message, no-op) when the selection spans more than one account: a
" single {to} mailbox name applied across different accounts' own
" folder structures (which may not even share that name) is not
" something this guesses at, unlike flag/delete which stay unambiguous
" per (account, mailbox) group regardless.
function! goda_himalaya#bundle#move_range(to, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: move_range refuses a selection spanning more than one account'
    return
  endif
  call s:remove_groups(bufnr('%'), groups, a:to)
endfunction

" goda_himalaya#bundle#move_current()'s staged-set equivalent, with the
" same single-account restriction as move_range().
function! goda_himalaya#bundle#move_staged(to) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: move_staged refuses a staged set spanning more than one account'
    return
  endif
  call s:remove_groups(bufnr('%'), groups, a:to)
endfunction

" Moves {to} the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#bundle#mark() uses.
function! goda_himalaya#bundle#move(to) abort
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#move_staged(a:to)
  else
    call goda_himalaya#bundle#move_current(a:to)
  endif
endfunction

" Sets every group of {groups} to Apple Mail's own colored-flag {color}
" (see goda_himalaya#set_flag_color()) in the background, one request per
" group, each group's rows showing it once its own request has succeeded.
function! s:color_groups(bufnr, groups, color, unstage) abort
  let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
  let color = a:color
  for g in a:groups
    call s:flag_group(a:bufnr, g, add_flags, remove_flags, a:unstage,
          \ printf('setting flag color %s...', a:color),
          \ {grp, Done -> goda_himalaya#set_flag_color_async(grp.account, grp.mailbox, grp.ids, color, Done)})
  endfor
endfunction

" Sets the envelope under the cursor to Apple Mail's own colored-flag
" {color} in the background. No-op if none.
function! goda_himalaya#bundle#set_flag_color_current(color) abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:color_groups(bufnr('%'), s:group_by_mailbox([envelope]), a:color, v:false)
  endif
endfunction

" goda_himalaya#bundle#set_flag_color_current()'s staged-set equivalent --
" groups by (account, mailbox) the same way goda_himalaya#bundle#flag_staged()
" itself does (unlike Move, there is no single destination to resolve
" here, so a staged set spanning several accounts/mailboxes is never
" refused the way goda_himalaya#bundle#move_staged() refuses one).
function! goda_himalaya#bundle#set_flag_color_staged(color) abort
  let groups = s:staged_groups()
  if !empty(groups)
    call s:color_groups(bufnr('%'), groups, a:color, v:true)
  endif
endfunction

" Sets {color} on the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#bundle#move() itself uses.
function! goda_himalaya#bundle#set_flag_color(color) abort
  if !empty(goda_himalaya#bundle#staged_envelopes())
    call goda_himalaya#bundle#set_flag_color_staged(a:color)
  else
    call goda_himalaya#bundle#set_flag_color_current(a:color)
  endif
endfunction

" {account, exclude} to pass to goda_himalaya#move#render() for whatever
" goda_himalaya#bundle#move(to) above is about to act on -- the staged set
" if non-empty, else the envelope under the cursor. {} (silently --
" there is nothing wrong, just nothing to move) if there is nothing to
" move. {error: "..."} if the staged set spans more than one account:
" the picker only ever lists one account's own real mailboxes, so a
" multi-account staged set has no single list to show it for at all --
" refused right here with the exact same message
" goda_himalaya#bundle#move_staged() would give anyway on selection, rather
" than opening a picker whose own choice is going to be refused
" regardless. This function itself never echoes {error} -- unlike {},
" a caller cannot just silently drop it, but WHERE it is safe to
" echomsg depends on how the caller got here (see s:move_chain()'s own
" comment for why that matters), so each one echoes it in its own
" right context instead. Within a single account, {exclude} is only
" meaningful when every staged envelope also shares the exact same
" mailbox -- the one they would all be moving FROM; with more than one
" mailbox staged (still one account), the picker still opens for that
" account, just with nothing excluded.
function! goda_himalaya#bundle#move_picker_params() abort
  let envelopes = goda_himalaya#bundle#staged_envelopes()
  if !empty(envelopes)
    let accounts = {}
    let pairs = {}
    for e in envelopes
      let accounts[e.account] = 1
      let pairs[e.account . "\x01" . e.mailbox] = [e.account, e.mailbox]
    endfor
    if len(accounts) > 1
      return #{error: 'move_staged refuses a staged set spanning more than one account'}
    endif
    let [account, mailbox] = len(pairs) ==# 1 ? values(pairs)[0] : [keys(accounts)[0], '']
    return #{account: account, exclude: mailbox}
  endif
  let envelope = goda_himalaya#bundle#current()
  if empty(envelope)
    return {}
  endif
  return #{account: envelope.account, exclude: envelope.mailbox}
endfunction

" Copies every group of {groups} to {to} in the background. The source
" rows' flags and presence never change from being copied, so all there is
" to show once a group succeeds is its rows leaving the staged set (when
" {unstage}).
function! s:copy_groups(bufnr, groups, to, unstage) abort
  for g in a:groups
    call s:copy_group(a:bufnr, g, a:to, a:unstage)
  endfor
endfunction

" One group of s:copy_groups() (see s:download_one() for why a function of
" its own).
function! s:copy_group(bufnr, group, to, unstage) abort
  let bufnr = a:bufnr
  let g = a:group
  let to = a:to
  let unstage = a:unstage
  call s:run(bufnr, printf('copying to %s...', to),
        \ {Done -> goda_himalaya#copy_async(g.account, g.mailbox, to, g.ids, Done)},
        \ {ok -> ok && unstage ? s:unstage_group(bufnr, g) : 0})
endfunction

" goda_himalaya#bundle#move_range()'s non-destructive equivalent, with the
" same single-account restriction.
function! goda_himalaya#bundle#copy_range(to, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: copy_range refuses a selection spanning more than one account'
    return
  endif
  call s:copy_groups(bufnr('%'), groups, a:to, v:false)
endfunction

" goda_himalaya#bundle#move_staged()'s non-destructive equivalent.
function! goda_himalaya#bundle#copy_staged(to) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: copy_staged refuses a staged set spanning more than one account'
    return
  endif
  call s:copy_groups(bufnr('%'), groups, a:to, v:true)
endfunction

" Deletes the envelope under the cursor in the background, then drops its
" row from this view. No-op if none.
function! goda_himalaya#bundle#delete_current() abort
  let envelope = goda_himalaya#bundle#current()
  if !empty(envelope)
    call s:remove_groups(bufnr('%'), s:group_by_mailbox([envelope]), '')
  endif
endfunction

" goda_himalaya#bundle#delete_current()'s range equivalent -- see
" goda_himalaya#bundle#flag_range()'s own doc comment for the grouping.
function! goda_himalaya#bundle#delete_range(line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if !empty(groups)
    call s:remove_groups(bufnr('%'), groups, '')
  endif
endfunction

" goda_himalaya#bundle#delete_current()'s staged-set equivalent -- see
" goda_himalaya#bundle#flag_staged()'s own doc comment for the grouping.
function! goda_himalaya#bundle#delete_staged() abort
  let groups = s:staged_groups()
  if !empty(groups)
    call s:remove_groups(bufnr('%'), groups, '')
  endif
endfunction

" See goda_himalaya#envelope#delete()'s own doc comment.
function! goda_himalaya#bundle#delete() abort
  let n = len(goda_himalaya#bundle#staged_envelopes())
  if n > 0
    let ok = input(printf('Delete %d staged message(s)? (y/N) ', n)) ==? 'y'
    redraw | echo
    if ok
      call goda_himalaya#bundle#delete_staged()
    endif
    return
  endif
  if empty(goda_himalaya#bundle#current())
    return
  endif
  let ok = input('Delete this message? (y/N) ') ==? 'y'
  redraw | echo
  if ok
    call goda_himalaya#bundle#delete_current()
  endif
endfunction

" {envelope}'s own key into b:himalaya_staged -- see
" goda_himalaya#envelope#'s own s:staged_key() for the exact shape (kept
" identical between the two files).
function! s:staged_key(envelope) abort
  return a:envelope.account . "\x01" . a:envelope.mailbox . "\x01" . a:envelope.id
endfunction

" Whether {envelope} is currently staged in {bufnr} -- see
" goda_himalaya#envelope#'s own s:is_staged() for why {bufnr} is explicit,
" never implicit b:.
function! s:is_staged(bufnr, envelope) abort
  return has_key(getbufvar(a:bufnr, 'himalaya_staged', {}), s:staged_key(a:envelope))
endfunction

" Layout: {account} gets its own column, since (unlike goda-himalaya-envelope)
" rows here may be from different accounts. It shows that account's own
" goda_himalaya#accounts_registry() display_name (default: the account
" name itself) -- same fallback goda_himalaya#account_picker# uses, see
" account_spec()'s own doc comment -- not the raw account name, so a
" nerdfont-prefixed display_name (e.g. " private") shows up here
" exactly as it does in the account picker. The message id itself is left
" out, same as goda-himalaya-envelope's own render_line. The leading
" 1-character staged column ('»' or ' ', see s:is_staged()) and the
" 3-character {marks} column butt directly against each other with no
" separating space, acting as one combined status prefix -- see
" goda_himalaya#envelope#'s own s:render_line() for the same convention.
" The account column's own width is goda_himalaya#account_width() (default
" 12), the sender column's own is goda_himalaya#sender_width() (default 24,
" shared with goda-himalaya-envelope's own, see goda_himalaya#config()) -- both
" built into the format string itself since printf() has no
" dynamic-width placeholder of its own (unlike C's "%*d").
function! s:render_line(bufnr, envelope) abort
  let flags = a:envelope.flags
  let marks = (index(flags, 'seen') < 0 ? 'N' : ' ')
        \ . (index(flags, 'flagged') < 0 ? ' ' : '!')
        \ . (index(flags, 'answered') < 0 ? ' ' : 'R')
  let staged = s:is_staged(a:bufnr, a:envelope) ? '»' : ' '
  let account = get(goda_himalaya#account_spec(a:envelope.account), 'display_name', a:envelope.account)
  let aw = goda_himalaya#account_width()
  let sw = goda_himalaya#sender_width()
  let fmt = printf('%%s%%-3S %%-%d.%dS  %%-16S  %%-%d.%dS  %%s', aw, aw, sw, sw)
  return printf(fmt, staged, marks, account, a:envelope.date[:15],
        \ goda_himalaya#correspondent(a:envelope.account, a:envelope.mailbox, a:envelope),
        \ a:envelope.subject)
endfunction
