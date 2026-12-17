" A registered mailbox view: one or more (account, mailbox, query)
" sources merged into a single list, newest first, filetype
" goda-himalaya-mailbox. This plugin predefines none of its own -- every
" account's inbox merged into one, a particular sender's recent mail,
" everything with a given flag, a mailing list's own subject prefix,
" several mailboxes' worth of something at once, all of these are
" equally just a named entry in goda_himalaya#custom_mailbox_registry(), set
" in the user's own config, not this plugin: none exists unless
" configured. A single real account's own mailbox is a
" separate concept, goda_himalaya#accounts_registry() (see goda-himalaya-account-picker
" for how one of those expands into that account's own real mailboxes).
" One buffer per name, filetype goda-himalaya-mailbox, bufname
" goda-himalaya://mailbox/{name}. Each row carries its own {account}/
" {mailbox}, since rows may come from different sources; there is no
" single buffer-wide account/mailbox the way goda-himalaya-envelope has.
" Defines no keymaps; bind the functions below to whatever keys you
" like.
"
" goda_himalaya#custom_mailbox_registry(), set via goda_himalaya#config()'s own
" "custom_mailbox" (see autoload/goda_himalaya.vim), is {name: {display_name,
" sources: [{account, mailbox, query}], pages, default_action, page_size}}.
" {sources}' own {mailbox}/{query} are goda_himalaya#mailbox_view_more()'s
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
" sampled from each source" (see goda_himalaya#mailbox_view_more()'s own
" doc comment for exactly what that means and why it matters).
" {default_action} (default none, see goda-himalaya-account-picker) is
" what the account picker runs instead of its own default of opening this
" entry's merged view, when selected there.
"
" Opening/reloading is asynchronous, same as loading more: a Query'd
" source's own search can run as long as a slow backend's own IMAP
" SEARCH takes (minutes, not merely seconds, against some real
" servers), so this never blocks waiting for it. An animated "{frame}
" requesting..." placeholder (goda_himalaya#spinner#start(), replacing the
" whole buffer) shows while one is in flight; goda_himalaya#mailbox#current()
" returns {} for as long as it is showing (b:himalaya_mailbox_spinner_active),
" since the buffer's own text is not envelope rows during that window
" -- an action bound to it (move/delete/flag/open/reply) simply no-ops
" rather than risk acting on stale data. Loading more, by contrast,
" only ever appends a trailing one (goda_himalaya#spinner#start_trailing(),
" right after the last loaded row) without replacing anything already
" shown, since it only ever adds to that, never replaces it.
"
" g:goda_himalaya#mailbox_load_more_lines: how close (in lines) the cursor
" must get to the last loaded row before more is fetched automatically
" (default 5).
"
" Buffer-local state: b:himalaya_mailbox_name, b:himalaya_mailbox_sources
" (resolved from goda_himalaya#custom_mailbox_registry() at open time, each
" source additionally tagged with its own fetch granularity by
" s:resolve_sources(); a later goda_himalaya#config() call needs a fresh
" open to take effect), b:himalaya_mailbox_page_size (that entry's own
" "page_size" above, likewise resolved only at open time),
" b:himalaya_page_count (how many {page_size}-sized pages of the WHOLE
" merged view are currently targeted; grows as more loads),
" b:himalaya_envelopes (line N+1 <->
" this[N], meaningless while b:himalaya_mailbox_spinner_active is true),
" b:himalaya_mailbox_loading (a fetch -- open, reload, or load-more --
" is in flight; load-more itself also checks this, so only one ever
" runs at a time; b:himalaya_mailbox_loading_more narrows that to a LOAD-MORE
" specifically, which is the only one of them that counts a page in advance
" and so the only one fetch_new_mail() has to hand a page back to when it
" supersedes one -- goda_himalaya#mailbox#fetch_new_mail() included, which
" unlike the others leaves the rows on screen and animates a TRAILING
" spinner instead, so goda_himalaya#mailbox#current() keeps answering while
" it runs), b:himalaya_mailbox_spinner_active (specifically an
" open/reload's own fetch, the one that shows a spinner and replaces
" everything, as opposed to a load-more), b:himalaya_mailbox_exhausted
" (the most recent open/reload/load-more's own mergeSources() result
" (Go side) already proved every source has nothing more to give --
" see goda_himalaya#mailbox_view_more()'s own doc comment on
" {exhausted} -- so there is no point even trying another load-more;
" stop until the next full reload, which always resets this to
" v:false first), b:himalaya_mailbox_request_id (bumped on every
" fetch of any kind, so a stale answer -- e.g. one a later reload or
" load-more has superseded, or one for a buffer already gone -- can be
" told apart and discarded; see goda_himalaya#mailbox#_reload_loaded()/
" goda_himalaya#mailbox#_more_loaded()), b:himalaya_mailbox_needs_render (a
" fetch landed while no window showed this buffer, stashing
" b:himalaya_envelopes without re-rendering; checked by
" s:resync_if_stale() in addition to its own line-count comparison,
" which cannot always tell that happened on its own -- e.g. the same
" count by coincidence), b:himalaya_mailbox_last_prev (the envelope the
" most recently started reload is itself trying to restore the cursor
" onto; goda_himalaya#mailbox#refresh_all() falls back to this when called again
" before that one lands, since goda_himalaya#mailbox#current() returns {}
" for as long as its own spinner is still showing).
" b:himalaya_staged: {key: true}, the envelopes currently staged (see
" goda_himalaya#mailbox#stage_current()), keyed by s:staged_key() (account,
" mailbox, id) -- independent of what fetch_new_mail()/refresh_all()/
" load-more currently have
" loaded (never reset by either), cleared only by a successful
" *_staged() action (see goda_himalaya#mailbox#clear_staged()) or by an
" explicit, account-picker-driven switch to a different mailbox (see
" goda-himalaya-account-picker's own s:open_and_close()) -- deliberately not on
" every BufLeave, which would also fire just from opening a message to
" read (the same window's own :edit), dropping staging that was never
" actually abandoned.
" b:himalaya_prefetched: {key: true} too (same s:staged_key()), every
" envelope s:maybe_prefetch_body() has already asked
" goda_himalaya#prefetch_read() to warm -- never reset (a message's own
" raw body never goes stale the way its flags do), just grows by
" however many distinct envelopes the cursor has actually passed near
" over this buffer's own lifetime.

" Resolves {name} against goda_himalaya#custom_mailbox_registry(), throwing
" if there is no such entry.
function! s:lookup(name) abort
  let spec = goda_himalaya#custom_mailbox_spec(a:name)
  if empty(spec)
    throw printf('himalaya: no custom_mailbox registered as %s (see goda_himalaya#custom_mailbox_registry())', a:name)
  endif
  return spec
endfunction

" {sources} (a custom_mailbox spec's own "sources"), each tagged with
" its own fetch granularity, resolved once here (same time as
" b:himalaya_mailbox_sources itself -- see the file header: a later
" goda_himalaya#config() call needs a fresh open to take effect): that
" source's own account's own goda_himalaya#account_page_size(), so a
" source agrees with that account's own envelope-list buffer on how
" many a single fetch holds (and so on the Go side's own cache key, see
" cache.go's cacheKey -- they legitimately share cached pages). This is
" NOT how many of that source's own envelopes end up displayed -- see
" the custom_mailbox spec's own "page_size" (b:himalaya_mailbox_page_size
" below) for that; the two are unrelated (see mergeSources' own doc
" comment, Go side).
function! s:resolve_sources(sources) abort
  return map(copy(a:sources), {_, src -> extend(copy(src), #{
        \ page_size: goda_himalaya#account_page_size(src.account)
        \ })})
endfunction

" Opens (or reuses) the mailbox buffer named {name} (a key of
" goda_himalaya#custom_mailbox_registry()), fetches its first {pages}
" pages worth of its own page_size (the entry's own "pages", default 1,
" unless {pages} overrides it -- see the file header for what
" {pages}*page_size actually targets), and renders it with the cursor
" on its first line. {pages} only takes effect on a fresh open; an
" already-open buffer keeps however many pages it has already grown to
" (see s:maybe_load_more()).
function! goda_himalaya#mailbox#open(name, pages = 0) abort
  let spec = s:lookup(a:name)
  let bufname = printf('goda-himalaya://mailbox/%s', a:name)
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
  setlocal filetype=goda-himalaya-mailbox
  if fresh || !exists('b:himalaya_page_count')
    let b:himalaya_mailbox_name = a:name
    let b:himalaya_mailbox_sources = s:resolve_sources(get(spec, 'sources', []))
    let b:himalaya_mailbox_page_size = get(spec, 'page_size', 0)
    let b:himalaya_page_count = a:pages > 0 ? a:pages : get(spec, 'pages', 1)
    let b:himalaya_mailbox_loading = v:false
    let b:himalaya_mailbox_spinner_active = v:false
    let b:himalaya_mailbox_exhausted = v:false
    let b:himalaya_mailbox_request_id = 0
    let b:himalaya_envelopes = []
    augroup himalaya_mailbox_load_more
      autocmd! * <buffer>
      autocmd CursorMoved <buffer> call s:maybe_load_more()
      " Updates an open preview pane to match the cursor (see
      " goda_himalaya#preview#schedule()); a no-op while none is open.
      autocmd CursorMoved <buffer> call goda_himalaya#preview#schedule()
      " Warms the message-body cache for whatever is nearby (see
      " s:maybe_prefetch_body()); a no-op once
      " g:goda_himalaya#read_prefetch_radius is 0 or below, or everything
      " currently nearby is already warmed.
      autocmd CursorMoved <buffer> call s:maybe_prefetch_body()
      " Closes this buffer's own attached preview pane (if any) once
      " it is genuinely gone -- bufhidden=hide means merely switching
      " away, or opening a different list view elsewhere, leaves this
      " buffer (and so its own preview) alone; only an explicit
      " :bwipeout/:bdelete should take it down too. goda-himalaya-mailbox
      " never has a search form attached (see
      " autoload/goda_himalaya/search.vim's own file header: it is
      " envelope-only), so there
      " is nothing else to close here.
      autocmd BufWipeout,BufDelete <buffer> call goda_himalaya#preview#close_for(str2nr(expand('<abuf>')))
      " A load-more (or reload) that landed while no window showed
      " this buffer (see goda_himalaya#mailbox#_more_loaded()/
      " _reload_loaded()) only stashed the new b:himalaya_envelopes,
      " without re-rendering text nowhere was displaying; catch up now
      " that a window shows it again, before the stale text/data
      " mismatch can make an action (e.g. deleting "the row under the
      " cursor") hit the wrong envelope.
      autocmd BufEnter <buffer> call s:resync_if_stale()
    augroup END
  endif
  call goda_himalaya#mailbox#refresh_all()
  return bufnr('%')
endfunction

" Starts re-fetching (bypassing the cache), returning immediately: a
" Query'd source's own search can run as long as a slow backend's own
" IMAP SEARCH takes, so this never blocks waiting for it (see the file
" header). Shows an animated placeholder meanwhile and, once it lands,
" re-renders with the cursor restored onto the same envelope (by id and
" account) if it is still there. Also clears "exhausted" (see the file
" header): a reload may well turn up more than there was, even at the
" same page count, if new mail arrived.
function! goda_himalaya#mailbox#refresh_all() abort
  if &filetype !=# 'goda-himalaya-mailbox'
    return
  endif
  let prev = goda_himalaya#mailbox#current()
  if empty(prev) && get(b:, 'himalaya_mailbox_spinner_active', v:false)
    " goda_himalaya#mailbox#current() returns {} while a spinner is already
    " showing (e.g. this is a reload while an earlier one is still in
    " flight), not because there is truly nothing to restore the
    " cursor onto once this one lands -- reuse whichever envelope the
    " in-flight one was itself trying to restore onto instead of losing
    " it outright.
    let prev = get(b:, 'himalaya_mailbox_last_prev', {})
  endif
  let b:himalaya_mailbox_last_prev = prev
  " Bumping this invalidates any load-more (or earlier reload) already
  " in flight: were it to arrive after this reload, it would otherwise
  " re-apply a now-stale merge over whatever this reload lands, and
  " leave b:himalaya_mailbox_loading permanently (until that arrival)
  " blocking the next one. goda_himalaya#mailbox#_more_loaded()'s/
  " _reload_loaded()'s own staleness check then simply discards it when
  " it does arrive.
  let b:himalaya_mailbox_request_id += 1
  let b:himalaya_mailbox_loading = v:true
  let b:himalaya_mailbox_loading_more = v:false
  let b:himalaya_mailbox_exhausted = v:false
  let b:himalaya_mailbox_spinner_active = v:true
  let bufnr = bufnr('%')
  call goda_himalaya#spinner#start(bufnr, 'requesting...')
  let token = #{bufnr: bufnr, requestId: b:himalaya_mailbox_request_id, prev: prev}
  if !goda_himalaya#mailbox_view_more('goda_himalaya#mailbox#_reload_loaded', token,
        \ b:himalaya_mailbox_sources, b:himalaya_page_count, v:true, b:himalaya_mailbox_page_size)
    let b:himalaya_mailbox_loading = v:false
    let b:himalaya_mailbox_spinner_active = v:false
    call goda_himalaya#spinner#fail(bufnr, 'himalaya', 'could not start the request')
  endif
endfunction

" How many of each source's own newest held ids goda_himalaya#mailbox#
" fetch_new_mail() sends along as its boundary. More than one so that rows
" another client deleted do not cost the walk its boundary; a page's worth
" is plenty, since anything past that means the arrivals are not boundable
" from here anyway.
const s:held_ids_per_source = 25

" Every source's own newest held ids, as a List PARALLEL TO
" b:himalaya_mailbox_sources: entry i is source i's own ids, newest first.
" By index, not by (account, mailbox): two sources may share a mailbox (a
" plain listing and a query over it, say) and must not share a boundary.
" Every row carries the index it came from (UnifiedEnvelope.Source).
function! s:held_ids() abort
  let held = map(range(len(b:himalaya_mailbox_sources)), '[]')
  for envelope in get(b:, 'himalaya_envelopes', [])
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
" view's own range rather than walked (see goda_himalaya#mailbox_view_new()),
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
" and merges it in by date (s:merge_by_date(), not a plain prepend: a
" re-evaluated query source can answer with rows belonging anywhere in the
" list) -- leaving every row already merged where it is and the cursor on
" the envelope it was on. The cheap half of refreshing:
" goda_himalaya#mailbox#refresh_all() re-merges every page this view covers
" across every source, whereas this reads only as far down each source as
" its own boundary (see goda_himalaya#mailbox_view_new()).
"
" Falls back to refresh_all() when any source's boundary could not be
" found, when nothing is held yet, or while a spinner is showing rather
" than rows -- in each case there is nothing to prepend onto.
function! goda_himalaya#mailbox#fetch_new_mail() abort
  if &filetype !=# 'goda-himalaya-mailbox'
    return
  endif
  if empty(get(b:, 'himalaya_envelopes', []))
        \ || get(b:, 'himalaya_mailbox_spinner_active', v:false)
    call goda_himalaya#mailbox#refresh_all()
    return
  endif
  let prev = goda_himalaya#mailbox#current()
  let b:himalaya_mailbox_last_prev = prev
  if get(b:, 'himalaya_mailbox_loading_more', v:false)
    " A LOAD-MORE is in flight and about to be discarded. It already counted
    " its own page in b:himalaya_page_count (s:maybe_load_more() increments
    " before asking), so leaving that there would put this view's own fetch
    " depth one page ahead of what it actually holds -- the next load-more
    " would then ask for the page after the one nobody ever got.
    "
    " NOT b:himalaya_mailbox_loading: this function sets that itself, so
    " pressing the key twice would read the first press as a load-more and
    " take a page off the count each time.
    let b:himalaya_page_count = max([1, b:himalaya_page_count - 1])
    let b:himalaya_mailbox_loading_more = v:false
  endif
  " As refresh_all() does: supersede anything already in flight, which was
  " computed against a list this is about to grow at the top.
  let b:himalaya_mailbox_request_id += 1
  let b:himalaya_mailbox_loading = v:true
  let bufnr = bufnr('%')
  " Trailing, not goda_himalaya#spinner#start(): that one replaces the whole
  " buffer with one animated line, which for a fetch that leaves every
  " loaded row in place would blank the list for the duration -- and make
  " goda_himalaya#mailbox#current() answer {} (so every item action a
  " no-op) meanwhile. refresh_all() does replace the rows, so it keeps the
  " full-buffer one.
  call goda_himalaya#spinner#start_trailing(bufnr, 'fetching new mail...')
  " Whether this view holds everything its sources have: only then can a
  " source contributing no rows at all be bounded (see
  " goda_himalaya#mailbox_view_new()).
  let complete = get(b:, 'himalaya_mailbox_exhausted', v:false)
  " The oldest DATED row on screen dates the bottom of this view, which is
  " how far down a query source has to be re-evaluated (see
  " goda_himalaya#mailbox_view_new()). Not simply the last row: one whose
  " own date is missing or unparseable carries {at} 0 and sorts last of all,
  " and taking its empty date as the bound would leave every query source
  " unbounded and send every fetch into a full refresh.
  let since = ''
  let floor_at = 0
  for envelope in reverse(copy(b:himalaya_envelopes))
    if get(envelope, 'at', 0) > 0
      let since = get(envelope, 'date', '')
      let floor_at = envelope.at
      break
    endif
  endfor
  " {complete}/{floorAt} travel so the callback can drop what the bound's own
  " slack let through (see goda_himalaya#mailbox#_new_loaded()).
  let token = #{bufnr: bufnr, requestId: b:himalaya_mailbox_request_id,
        \ prev: prev, complete: complete, floorAt: floor_at}
  if !goda_himalaya#mailbox_view_new('goda_himalaya#mailbox#_new_loaded', token,
        \ b:himalaya_mailbox_sources, s:held_ids(), complete, since,
        \ max([1, get(g:, 'goda_himalaya#fetch_new_mail_max_pages', 10)]))
    let b:himalaya_mailbox_loading = v:false
    call goda_himalaya#spinner#stop_trailing(bufnr)
    echomsg 'himalaya: could not start the request'
  endif
endfunction

" goda_himalaya#mailbox_view_new()'s own callback for the above.
function! goda_himalaya#mailbox#_new_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr) || getbufvar(bufnr, 'himalaya_mailbox_request_id', -1) !=# a:token.requestId
    return
  endif
  call setbufvar(bufnr, 'himalaya_mailbox_loading', v:false)
  call goda_himalaya#spinner#stop_trailing(bufnr)
  if !empty(get(a:result, 'error', ''))
    " The rows stay: nothing was prepended, so what is drawn is still
    " exactly this view's own list (the envelope side reports a failed
    " fetch the same way rather than replacing the list with the error).
    echomsg 'himalaya: fetch new mail failed: ' . a:result.error
    return
  endif
  if !empty(get(a:result, 'failed', []))
    " A source that errored outright rather than answering. Its own rows
    " stay (they are still this view's own), and its boundary has not
    " moved, so the next fetch picks its arrivals up -- but saying nothing
    " at all would read as "no new mail" for it.
    echomsg 'himalaya: could not reach ' . join(a:result.failed, ', ')
  endif
  if !empty(get(a:result, 'unbounded', []))
    " At least one source could not say where its arrivals stop, so
    " prepending what did come back would leave a gap under it. Re-merge
    " everything instead.
    "
    " Exactly once, and in ONE window: refresh_all() works entirely off b:
    " variables, so running it per window would fire a whole fetch per
    " window and invalidate every source's cache again for each. With the
    " buffer in no window at all there is nothing to win_execute() against
    " and the spinner this started would be left ticking forever, so stop
    " it and leave the rows to the next render.
    let wins = win_findbuf(bufnr)
    if empty(wins)
      " refresh_all() needs a window to run in (it reads b: through the
      " current buffer and draws into it). Say so rather than drop it in
      " silence: what is on screen when this view comes back is the list as
      " it was, and only another fetch will move it on.
      echomsg 'himalaya: could not bound what arrived; refresh this view when you return to it'
      call setbufvar(bufnr, 'himalaya_mailbox_needs_render', v:true)
      return
    endif
    echomsg 'himalaya: cannot bound what arrived; refreshing all of it'
    call win_execute(wins[0], 'call goda_himalaya#mailbox#refresh_all()')
    return
  endif
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes')
  let arrived = get(a:result, 'envelopes', [])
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
  let prepend = []
  for envelope in arrived
    if has_key(seen, s:staged_key(envelope))
      continue
    endif
    if bounded && get(envelope, 'at', 0) > 0 && envelope.at < floor_at
      continue
    endif
    let seen[s:staged_key(envelope)] = v:true
    call add(prepend, envelope)
  endfor
  " Each window's own CURRENT row, BEFORE the list is replaced below: the
  " rows stayed on screen for the whole fetch (see the trailing spinner
  " above), so the cursor may well have moved since a:token.prev was taken.
  " It has to be read while the buffer text and b:himalaya_envelopes still
  " agree -- goda_himalaya#mailbox#current() indexes the list by line
  " number, so asking after the swap would read whatever row the cursor's
  " OLD line number points at in the NEW list, which is off by exactly the
  " number of rows about to be prepended.
  let wins = win_findbuf(bufnr)
  for winid in wins
    call win_execute(winid, 'let w:himalaya_mailbox_prev = goda_himalaya#mailbox#current()')
  endfor
  call setbufvar(bufnr, 'himalaya_envelopes', s:merge_by_date(prepend, envelopes))
  if empty(wins)
    call setbufvar(bufnr, 'himalaya_mailbox_needs_render', v:true)
    return
  endif
  for winid in wins
    let prev = getwinvar(winid, 'himalaya_mailbox_prev', {})
    call win_execute(winid, 'call s:render(' . string(prev) . ')')
  endfor
  echomsg empty(prepend) ? 'himalaya: no new mail'
        \ : printf('himalaya: %d new', len(prepend))
endfunction

" goda_himalaya#mailbox_view_more()'s own callback for goda_himalaya#mailbox#
" refresh_all()'s own fetch (open included; see the file header). {token} is
" exactly what that call passed: {bufnr, requestId, prev}. Discarded as
" stale (not applied) by the same rule as goda_himalaya#mailbox#
" _more_loaded().
function! goda_himalaya#mailbox#_reload_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr) || getbufvar(bufnr, 'himalaya_mailbox_request_id', -1) !=# a:token.requestId
    return
  endif
  call setbufvar(bufnr, 'himalaya_mailbox_loading', v:false)
  if !empty(get(a:result, 'error', ''))
    " b:himalaya_mailbox_spinner_active stays true: the error message
    " goda_himalaya#spinner#fail() leaves in its place is not envelope rows
    " either, so goda_himalaya#mailbox#current() should still return {}.
    echomsg 'himalaya: load failed: ' . a:result.error
    call goda_himalaya#spinner#fail(bufnr, 'himalaya: load failed', a:result.error)
    return
  endif
  " goda_himalaya#spinner#fail() above would otherwise have done this on the
  " error path; on success, the real rows s:render() draws below need
  " the animation actually stopped first, or its own timer, unaware
  " this just happened, ticks again shortly after and overwrites them
  " with one more spinner frame.
  call goda_himalaya#spinner#stop(bufnr)
  call setbufvar(bufnr, 'himalaya_mailbox_spinner_active', v:false)
  call setbufvar(bufnr, 'himalaya_envelopes', a:result.envelopes)
  " See goda_himalaya#mailbox_view_more()'s own doc comment for
  " {exhausted}: skips s:maybe_load_more() ever starting one for a
  " merged view already known to have nothing more, rather than
  " refresh_all() unconditionally resetting this to v:false (above) and
  " leaving the very first CursorMoved after open/reload to discover
  " that itself, one needless round trip later -- the common case for
  " a small merged view (e.g. a handful of unseen messages).
  call setbufvar(bufnr, 'himalaya_mailbox_exhausted', get(a:result, 'exhausted', v:false))
  let wins = win_findbuf(bufnr)
  if empty(wins)
    " Not currently shown anywhere to re-render into (see
    " s:resync_if_stale()'s own check of this flag): b:himalaya_envelopes
    " was just stashed above for whichever window shows this buffer
    " next to pick up, but a line-count-only staleness check there
    " cannot always tell that happened (e.g. the count happens to come
    " out the same), so flag it explicitly instead of relying on that.
    call setbufvar(bufnr, 'himalaya_mailbox_needs_render', v:true)
    return
  endif
  for winid in wins
    call win_execute(winid, 'call s:render(' . string(a:token.prev) . ')')
    " s:render({})'s own fallback only clamps the cursor to stay in
    " bounds, which (e.g. right after :delete/append rebuilt the
    " buffer) is not reliably line 1; force it on a fresh open, or a
    " reload that found nothing under the cursor to restore onto.
    if empty(a:token.prev)
      call win_execute(winid, 'call cursor(1, 1)')
    endif
  endfor
endfunction

" Draws b:himalaya_envelopes into the current buffer and restores the
" cursor (by id/account) onto {prev}, or near wherever it already was if
" {prev} is {} or no longer there.
function! s:render(prev) abort
  let bufnr = bufnr('%')
  let lines = empty(b:himalaya_envelopes) ? ['(no messages)']
        \ : map(copy(b:himalaya_envelopes), {_, e -> s:render_line(bufnr, e)})
  setlocal modifiable
  silent %delete _
  call append(0, lines)
  silent $delete _
  setlocal nomodifiable
  let &l:modified = 0
  call goda_himalaya#flag_color_highlight(b:himalaya_envelopes)
  call s:restore_cursor(a:prev)
  " See goda_himalaya#envelope#show_results()' own s:render_all() for why a
  " plain `User` autocmd rather than a bespoke pub/sub, and why this is
  " the one place it fires from (the one place real rows get (re)drawn
  " into a buffer that is actually current). Guarded by exists(): Vim
  " (unlike Neovim) prints "No matching autocommands" to the message
  " history on every doautocmd of an event with no listener.
  if exists('#User#GodaHimalaya:EnvelopesListed')
    doautocmd <nomodeline> User GodaHimalaya:EnvelopesListed
  endif
endfunction

function! s:restore_cursor(prev) abort
  if !empty(a:prev)
    for i in range(len(b:himalaya_envelopes))
      let e = b:himalaya_envelopes[i]
      " {account}/{id} alone is not enough: this view may merge several
      " mailboxes of the same account, and ids (IMAP UIDs) are only
      " unique within one mailbox -- e.g. INBOX's own id "5" and
      " Trash's own id "5" would otherwise both match, possibly landing
      " the cursor on the wrong row's envelope after a reload.
      if e.id ==# a:prev.id && e.account ==# a:prev.account && e.mailbox ==# a:prev.mailbox
        call cursor(i + 1, 1)
        return
      endif
    endfor
  endif
  call cursor(min([line('.'), max([line('$'), 1])]), 1)
endfunction

" Bound to CursorMoved on every mailbox buffer (see goda_himalaya#mailbox#
" open()). Once the cursor is within g:goda_himalaya#mailbox_load_more_lines
" (default 5) rows of the last loaded one, starts (asynchronously, see
" goda_himalaya#mailbox_view_more()) a fetch of one more page per source, so
" scrolling past what is loaded so far reveals older mail instead of
" just running out. No-ops while a fetch is already in flight, or once
" b:himalaya_mailbox_exhausted is already known true -- from THIS
" open/reload's own initial fetch already coming back exhausted (a
" small merged view, e.g. a handful of unseen messages, often does;
" see goda_himalaya#mailbox#_reload_loaded()), or from an earlier
" load-more's own fetch having found nothing new -- either way until
" the next goda_himalaya#mailbox#refresh_all().
function! s:maybe_load_more() abort
  if b:himalaya_mailbox_loading || b:himalaya_mailbox_exhausted
        \ || get(b:, 'himalaya_mailbox_spinner_active', v:false)
    " The last check: an open/reload's own full-buffer spinner (or the
    " frozen error message a failed one left in its place) is showing,
    " not real envelope rows -- line('$')/line('.') do not actually
    " describe loaded pages/the cursor's own envelope while that is
    " true, so starting a load-more here would merge onto content this
    " buffer is not really looking at yet.
    return
  endif
  let threshold = get(g:, 'goda_himalaya#mailbox_load_more_lines', 5)
  if line('.') < line('$') - threshold
    return
  endif
  let b:himalaya_mailbox_loading = v:true
  " Specifically a LOAD-MORE, which is the only fetch that counts a page in
  " advance: goda_himalaya#mailbox#fetch_new_mail() hands that page back when
  " it supersedes one, and cannot use b:himalaya_mailbox_loading to tell,
  " having set that itself.
  let b:himalaya_mailbox_loading_more = v:true
  let b:himalaya_mailbox_request_id += 1
  let b:himalaya_page_count += 1
  let token = #{bufnr: bufnr('%'), requestId: b:himalaya_mailbox_request_id}
  call goda_himalaya#spinner#start_trailing(bufnr('%'), 'loading more...')
  if !goda_himalaya#mailbox_view_more('goda_himalaya#mailbox#_more_loaded', token,
        \ b:himalaya_mailbox_sources, b:himalaya_page_count, v:false, b:himalaya_mailbox_page_size)
    " Could not even start (e.g. the RPC call itself failed): undo the
    " bookkeeping above so the next approach to the bottom retries.
    let b:himalaya_mailbox_loading = v:false
    let b:himalaya_mailbox_loading_more = v:false
    let b:himalaya_page_count -= 1
    call goda_himalaya#spinner#stop_trailing(bufnr('%'))
  endif
endfunction

" See autoload/goda_himalaya/envelope.vim's own
" goda_himalaya#envelope#maybe_prefetch_body() for the full doc comment;
" identical here except for how each row's own account/mailbox is
" found (this buffer's rows carry their own, unlike envelope.vim's,
" where it is always this one buffer's own b:himalaya_account/
" b:himalaya_mailbox) and b:himalaya_mailbox_spinner_active being the
" right flag to check (this buffer's own, not envelope.vim's
" b:himalaya_spinner_active).
function! s:maybe_prefetch_body() abort
  if get(b:, 'himalaya_mailbox_spinner_active', v:false)
    return
  endif
  let radius = get(g:, 'goda_himalaya#read_prefetch_radius', 3)
  if radius <= 0
    return
  endif
  let b:himalaya_prefetched = get(b:, 'himalaya_prefetched', {})
  let items = []
  for lnum in range(max([1, line('.') - radius]), min([line('$'), line('.') + radius]))
    let envelope = get(b:himalaya_envelopes, lnum - 1, {})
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

" goda_himalaya#mailbox_view_more()'s callback, called back (via goda.vim's
" own Notify mechanism, so asynchronously, on its own timer tick -- see
" autoload/goda_himalaya.vim's own doc comment) once the background fetch
" s:maybe_load_more() started finishes. {token} is exactly what that
" call passed: {bufnr, requestId}. Discarded as stale (not applied) if
" {bufnr} is no longer a real buffer, or its b:himalaya_mailbox_request_id
" has moved on (a later load-more or an explicit reload superseded this
" one) by the time this runs.
function! goda_himalaya#mailbox#_more_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr) || getbufvar(bufnr, 'himalaya_mailbox_request_id', -1) !=# a:token.requestId
    return
  endif
  call goda_himalaya#spinner#stop_trailing(bufnr)
  call setbufvar(bufnr, 'himalaya_mailbox_loading', v:false)
  call setbufvar(bufnr, 'himalaya_mailbox_loading_more', v:false)
  if !empty(get(a:result, 'error', ''))
    echomsg 'himalaya: load more failed: ' . a:result.error
    return
  endif
  " See goda_himalaya#mailbox_view_more()'s own doc comment for
  " {exhausted}: the Go side's own authoritative answer for "every
  " source has nothing more", rather than re-deriving it here from
  " whether the re-merged total grew past whatever it was before this
  " call.
  call setbufvar(bufnr, 'himalaya_mailbox_exhausted', get(a:result, 'exhausted', v:false))
  let wins = win_findbuf(bufnr)
  if empty(wins)
    " Not currently shown anywhere to re-render into; stash the new
    " envelopes directly so whichever window re-opens this buffer next
    " (or the next CursorMoved, once one exists again) sees them. See
    " s:resync_if_stale()'s own check of this flag for why a line-count
    " comparison alone cannot always be trusted to notice this happened.
    call setbufvar(bufnr, 'himalaya_envelopes', a:result.envelopes)
    call setbufvar(bufnr, 'himalaya_mailbox_needs_render', v:true)
    return
  endif
  " Stashed rather than passed as a string(), the way win_execute()
  " calls elsewhere in this plugin that need to hand real data across
  " that boundary (not just a handful of scalars, see s:render()'s own
  " 'prev' above) all do: a merged view's own envelope count has no
  " bound, and string()-ing (then win_execute() re-parsing) the whole
  " thing once per window showing it would do that work for nothing.
  call setbufvar(bufnr, 'himalaya_mailbox_incoming', a:result.envelopes)
  for winid in wins
    call win_execute(winid, 'call s:apply_more_loaded()')
  endfor
endfunction

" Run via win_execute() against a window actually showing this buffer
" (see goda_himalaya#mailbox#_more_loaded(), which stashes the new
" envelopes into b:himalaya_mailbox_incoming right before calling this
" into each one); not meant to be called directly.
function! s:apply_more_loaded() abort
  let current = goda_himalaya#mailbox#current()
  let b:himalaya_envelopes = b:himalaya_mailbox_incoming
  call s:render(current)
endfunction

" Bound to BufEnter (see goda_himalaya#mailbox#open()): re-renders if the
" buffer's own text (line('$')) no longer matches b:himalaya_envelopes'
" own count, i.e. a load-more landed while this buffer had no window to
" re-render into. {current} passed to s:render() is only a best-effort
" guess at the cursor's own previous envelope (line('.') against the
" already-stale text, so possibly the wrong one); s:restore_cursor()
" itself only uses it to look the envelope back up by id, never to
" trust its position, so a wrong guess costs at worst a wrong cursor
" position after re-rendering, never a wrong row/data pairing.
function! s:resync_if_stale() abort
  if !exists('b:himalaya_envelopes')
        \ || get(b:, 'himalaya_mailbox_spinner_active', v:false)
    " The last check: an open/reload's own spinner (or the frozen error
    " message a failed one left in its place) is deliberately showing
    " right now, not b:himalaya_envelopes -- re-rendering over it here
    " would make it look like a normal, live list again even though
    " goda_himalaya#mailbox#current() still (correctly) returns {} for it,
    " silently inviting <CR>/gd/gm/gs to no-op against what looks like
    " ordinary rows.
    return
  endif
  if !get(b:, 'himalaya_mailbox_needs_render', v:false)
    " A load-more/reload landing while no window showed this buffer
    " (see goda_himalaya#mailbox#_more_loaded()/_reload_loaded()) always
    " sets that flag; falling back to comparing line counts only
    " covers whatever might still set b:himalaya_envelopes without it.
    let expected = empty(b:himalaya_envelopes) ? 1 : len(b:himalaya_envelopes)
    if line('$') ==# expected
      return
    endif
  endif
  let b:himalaya_mailbox_needs_render = v:false
  call s:render(goda_himalaya#mailbox#current())
endfunction

" goda_himalaya#envelope#jump_unread()/jump_read()'s goda-himalaya-mailbox
" equivalent -- see goda_himalaya#envelope#jump_unread()'s own doc comment
" (s:jump_by_seen() there) for what happens at either end.
function! s:jump_by_seen(seen, dir) abort
  if &filetype !=# 'goda-himalaya-mailbox' || !exists('b:himalaya_envelopes')
        \ || get(b:, 'himalaya_mailbox_spinner_active', v:false)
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

function! goda_himalaya#mailbox#jump_unread(dir) abort
  call s:jump_by_seen(v:false, a:dir)
endfunction

function! goda_himalaya#mailbox#jump_read(dir) abort
  call s:jump_by_seen(v:true, a:dir)
endfunction

" The envelope under the cursor (with its own {account}/{mailbox}), or
" {} if none -- including while an open/reload's own spinner is still
" showing (see the file header): the buffer's own text is not envelope
" rows during that window, so there is nothing real to return yet.
function! goda_himalaya#mailbox#current() abort
  if &filetype !=# 'goda-himalaya-mailbox' || !exists('b:himalaya_envelopes')
        \ || get(b:, 'himalaya_mailbox_spinner_active', v:false)
    return {}
  endif
  return get(b:himalaya_envelopes, line('.') - 1, {})
endfunction

" Opens a read buffer for the envelope under the cursor and marks it
" seen, locally, in this buffer's own display right away, but only if
" the underlying server-side mark-seen actually succeeded -- see
" goda_himalaya#envelope#open_current()'s own doc comment for why. No-op if
" none.
function! goda_himalaya#mailbox#open_current() abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  let bufnr = bufnr('%')
  let idx = line('.') - 1
  let read_bufnr = goda_himalaya#open(envelope.account, envelope.mailbox, envelope.id,
        \ #{bufnr: bufnr, idx: idx})
  if getbufvar(read_bufnr, 'himalaya_read_ok', v:false)
    call goda_himalaya#mailbox#mark_seen_locally(bufnr, idx)
  endif
endfunction

" See goda_himalaya#envelope#'s own s:color_relevant_flags for why.
let s:color_relevant_flags = ['flagged', '$mailflagbit0', '$mailflagbit1', '$mailflagbit2']

" Adds {add_flags} and removes {remove_flags} on the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes, locally
" only, and re-renders just that one line -- see
" goda_himalaya#envelope#mark_flags_locally()'s own doc comment for why
" (bufnr, idx) rather than current(). No-op if {idx} is out of range
" (e.g. the view changed in between; also how a caller that could not
" find {idx} at all -- s:mark_group_locally() below, passing -1 --
" safely skips one), neither List actually changes anything, or
" {bufnr}'s own full-buffer placeholder is showing. Public (not s:) so
" goda_himalaya#read#flag() can call it too.
function! goda_himalaya#mailbox#mark_flags_locally(bufnr, idx, add_flags, remove_flags) abort
  if getbufvar(a:bufnr, 'himalaya_mailbox_spinner_active', v:false)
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
  " change a color; skip re-highlighting (and, since this runs
  " through win_execute(), re-serializing this view's own, possibly
  " large, envelope list) for nothing.
  let touched = map(copy(a:add_flags) + copy(a:remove_flags), {_, f -> tolower(f)})
  if !empty(filter(touched, {_, f -> index(s:color_relevant_flags, f) >= 0}))
    for winid in win_findbuf(a:bufnr)
      call win_execute(winid, 'call s:highlight_flags()')
    endfor
  endif
endfunction

" goda_himalaya#mailbox#mark_flags_locally()'s own single-flag case -- see
" goda_himalaya#envelope#mark_flag_locally()'s own doc comment.
function! goda_himalaya#mailbox#mark_flag_locally(bufnr, idx, iana, add) abort
  call goda_himalaya#mailbox#mark_flags_locally(a:bufnr, a:idx,
        \ a:add ? [a:iana] : [], a:add ? [] : [a:iana])
endfunction

" goda_himalaya#envelope#'s own s:highlight_flags(): re-applies
" goda_himalaya#flag_color_highlight() from this buffer's own
" b:himalaya_envelopes directly, for a win_execute() caller that does
" not itself make this buffer current -- avoids string()-serializing
" (and win_execute() re-parsing) what can be a large list, the way
" passing it as a literal argument through win_execute() would.
function! s:highlight_flags() abort
  call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
endfunction

" See goda_himalaya#envelope#mark_seen_locally()'s own doc comment for why
" this is kept as its own name rather than spelling out
" mark_flag_locally(bufnr, idx, 'seen', v:true) at every call site.
function! goda_himalaya#mailbox#mark_seen_locally(bufnr, idx) abort
  call goda_himalaya#mailbox#mark_flag_locally(a:bufnr, a:idx, 'seen', v:true)
endfunction

" Toggles flag {iana} ('seen'|'flagged'|'answered'|'draft') on the
" envelope under the cursor, applying the change locally
" (mark_flag_locally(), no re-fetch) once the server call itself
" succeeds. No-op if none.
function! goda_himalaya#mailbox#toggle_flag_current(iana) abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  let add = index(envelope.flags, a:iana) < 0 ? v:true : v:false
  if goda_himalaya#flag(envelope.account, envelope.mailbox, add, [a:iana], [envelope.id])
    call goda_himalaya#mailbox#mark_flag_locally(bufnr('%'), line('.') - 1, a:iana, add)
  endif
endfunction

" See goda_himalaya#envelope#'s own s:toggle_or_stage_flag() for why.
function! s:toggle_or_stage_flag(iana) abort
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#flag_staged(v:true, a:iana)
  else
    call goda_himalaya#mailbox#toggle_flag_current(a:iana)
  endif
endfunction

function! goda_himalaya#mailbox#toggle_seen() abort
  call s:toggle_or_stage_flag('seen')
endfunction

function! goda_himalaya#mailbox#toggle_flagged() abort
  call s:toggle_or_stage_flag('flagged')
endfunction

" {line1}..{line2} (1-based, inclusive)'s own envelopes, grouped by
" (account, mailbox) -- each group #{account, mailbox, ids}, in
" first-seen order -- since, unlike goda-himalaya-envelope, a merged view's
" rows may come from different ones and goda_himalaya#flag()/move()/copy()/
" delete() are each scoped to a single (account, mailbox) at a time.
" Skips any line past b:himalaya_envelopes' own end (a stale selection
" outliving a reload that shrank the list). {line1} clamped to at
" least 1 first: get()'s own List indexing treats a negative one as
" counting from the end, so an unset line("'<") (0) would otherwise
" silently pick up the *last* envelope instead of none -- see
" goda_himalaya#envelope#'s own s:range_ids() for the same guard.
" {envelopes}' own grouping by (account, mailbox): one entry
" #{account, mailbox, ids} per distinct pair, in first-seen order --
" shared by s:range_groups()/s:staged_groups() below, which only
" differ in which envelopes they feed into this.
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

" {account}/{mailbox}/{id}'s own composite key (s:staged_key()'s own
" format) -> this buffer's own b:himalaya_envelopes index, for every
" entry currently loaded. Built once per bulk flag action
" (goda_himalaya#mailbox#flag_range()/flag_staged()/set_flag_color_range()/
" set_flag_color_staged()), rather than re-scanning b:himalaya_envelopes
" once per id, since a merged view's own rows may come from several
" (account, mailbox) pairs and ids are only unique within one of those.
function! s:index_by_key() abort
  let index = {}
  for i in range(len(b:himalaya_envelopes))
    let index[s:staged_key(b:himalaya_envelopes[i])] = i
  endfor
  return index
endfunction

" Applies {add_flags}/{remove_flags} (goda_himalaya#mailbox#mark_flags_locally())
" to every one of {group}'s own ids, using {index} (s:index_by_key())
" to find each one's current row. An id {index} has no entry for
" (e.g. it already moved out some other way since this action started)
" passes -1 through, which mark_flags_locally() itself already treats
" as out of range and safely no-ops on.
function! s:mark_group_locally(index, group, add_flags, remove_flags) abort
  let bufnr = bufnr('%')
  for id in a:group.ids
    let key = s:staged_key(#{account: a:group.account, mailbox: a:group.mailbox, id: id})
    call goda_himalaya#mailbox#mark_flags_locally(bufnr, get(a:index, key, -1), a:add_flags, a:remove_flags)
  endfor
endfunction

function! s:range_groups(line1, line2) abort
  let envelopes = []
  for lnum in range(max([a:line1, 1]), a:line2)
    let envelope = get(b:himalaya_envelopes, lnum - 1, {})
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

" goda_himalaya#mailbox#toggle_flag_current()'s range equivalent: one
" goda_himalaya#flag() call per (account, mailbox) group in the selection
" (see s:range_groups()), applying the change locally to each group
" that actually succeeds (s:mark_group_locally(), no re-fetch). {add}
" is explicit, unlike toggle_flag_current()'s own per-envelope
" inference: a multi-row selection has no single "currently has it or
" not" to toggle from. No-op if the range is empty.
function! goda_himalaya#mailbox#flag_range(add, iana, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  let index = s:index_by_key()
  for g in groups
    if goda_himalaya#flag(g.account, g.mailbox, a:add, [a:iana], g.ids)
      call s:mark_group_locally(index, g, a:add ? [a:iana] : [], a:add ? [] : [a:iana])
    endif
  endfor
endfunction

" Re-renders {bufnr}'s own line {idx}+1 from {envelope} as it is right
" now -- the "toggle modifiable, setbufline, toggle back" dance every
" single-line local update here needs around s:render_line(), shared
" by goda_himalaya#mailbox#stage_at() below and by
" goda_himalaya#mailbox#download_attachments_staged()/
" open_in_browser_staged()'s own (nothing about {envelope} itself
" changes there, just its own staged marker).
function! s:redraw_line(bufnr, idx, envelope) abort
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, a:idx + 1, s:render_line(a:bufnr, a:envelope))
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

" Adds ({stage} true) or removes ({stage} false) the envelope at
" 0-based index {idx} in {bufnr}'s own b:himalaya_envelopes from its
" own b:himalaya_staged (see the file header), redrawing just that one
" line -- the same (bufnr, idx)-explicit, current-not-required style
" goda_himalaya#mailbox#mark_flag_locally() uses, for the same reason: see
" goda_himalaya#envelope#stage_at()'s own doc comment. No-op if {idx} < 0
" (s:set_staged() below passes {lnum} - 1; an unset line("'<")/
" line("'>") read as 0 would otherwise become -1, which get()'s own
" negative-index-from-the-end List indexing would silently stage/
" unstage the *last* envelope instead of nothing), {idx} is otherwise
" out of range, or a full-buffer placeholder (or the error message a
" failed fetch left in its place) is showing, the buffer's own text
" not being real envelope rows then.
function! goda_himalaya#mailbox#stage_at(bufnr, idx, stage) abort
  if a:idx < 0 || getbufvar(a:bufnr, 'himalaya_mailbox_spinner_active', v:false)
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

" goda_himalaya#mailbox#stage_current()/unstage_current()/stage_range()/
" unstage_range()'s own cursor/range-based entry point: just
" goda_himalaya#mailbox#stage_at() against this buffer itself.
function! s:set_staged(lnum, stage) abort
  call goda_himalaya#mailbox#stage_at(bufnr('%'), a:lnum - 1, a:stage)
endfunction

" goda_himalaya#envelope#stage_current()'s equivalent here.
function! goda_himalaya#mailbox#stage_current() abort
  call s:set_staged(line('.'), v:true)
endfunction

function! goda_himalaya#mailbox#unstage_current() abort
  call s:set_staged(line('.'), v:false)
endfunction

function! goda_himalaya#mailbox#stage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:true)
  endfor
endfunction

function! goda_himalaya#mailbox#unstage_range(line1, line2) abort
  for lnum in range(a:line1, a:line2)
    call s:set_staged(lnum, v:false)
  endfor
endfunction

" See goda_himalaya#envelope#stage_visual_range()'s own doc comment for
" why this reads line("'<")/line("'>") itself, and when to use it.
function! goda_himalaya#mailbox#stage_visual_range() abort
  call goda_himalaya#mailbox#stage_range(line("'<"), line("'>"))
endfunction

" goda_himalaya#mailbox#stage_visual_range()'s inverse.
function! goda_himalaya#mailbox#unstage_visual_range() abort
  call goda_himalaya#mailbox#unstage_range(line("'<"), line("'>"))
endfunction

" The distinct (account, mailbox) pairs this mailbox buffer's own
" b:himalaya_envelopes currently represents: what the finder's global
" mode restricts itself to, so indexing needs to cover exactly these
" too (see fulltext_index()/fulltext_status() below).
function! goda_himalaya#mailbox#pairs() abort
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
function! goda_himalaya#mailbox#open_finder() abort
  call goda_himalaya#finder#open(b:himalaya_envelopes)
endfunction

" Starts (or no-ops if already running) a background full-text
" indexing pass for every one of pairs()' own (account, mailbox) pairs
" -- goda_himalaya#fulltext_index() is per (account, mailbox); a
" mailbox view may span several, so this starts one pass per pair
" currently shown here (without this, the finder's global mode would
" almost always come up empty for one of these) -- echoing which
" happened for each (see goda_himalaya#fulltext_index_message()).
function! goda_himalaya#mailbox#fulltext_index() abort
  for [account, mailbox] in goda_himalaya#mailbox#pairs()
    echomsg goda_himalaya#fulltext_index_message(account, mailbox)
  endfor
endfunction

" Every one of pairs()' own (account, mailbox) pairs' current full-text
" indexing progress, echoed one line each (see
" goda_himalaya#fulltext_status_message()).
function! goda_himalaya#mailbox#fulltext_status() abort
  for [account, mailbox] in goda_himalaya#mailbox#pairs()
    echomsg goda_himalaya#fulltext_status_message(account, mailbox)
  endfor
endfunction

" Clears b:himalaya_staged without reloading -- see
" goda_himalaya#envelope#'s own s:clear_staged() for why.
function! s:clear_staged() abort
  let b:himalaya_staged = {}
endfunction

" goda_himalaya#envelope#clear_staged()'s equivalent here: un-stages
" everything and redraws so every '»' marker disappears. A local
" s:render() (not goda_himalaya#mailbox#refresh_all()): nothing about
" b:himalaya_envelopes itself changed, only the staged overlay on top
" of it, so there is nothing here that actually needs a fresh network
" fetch -- refresh_all() would start one anyway (wastefully, and leaving a
" spinner animation running for no reason) every time this runs, which
" matters since goda-himalaya-account-picker's own s:open_and_close() calls this
" right before switching the anchor window away to a different
" mailbox entirely, by which point that fetch's own answer would have
" nowhere useful to land anyway. No-op if nothing is staged.
function! goda_himalaya#mailbox#clear_staged() abort
  if &filetype !=# 'goda-himalaya-mailbox' || empty(get(b:, 'himalaya_staged', {}))
    return
  endif
  call s:clear_staged()
  " Only the data, while a full-buffer placeholder is showing: the
  " buffer's own text is not real envelope rows to redraw right now,
  " and whatever eventually does render them (the in-flight fetch
  " landing, or s:resync_if_stale()) will show no staged markers
  " anyway, the dict already being empty.
  if !get(b:, 'himalaya_mailbox_spinner_active', v:false)
    call s:render(goda_himalaya#mailbox#current())
  endif
endfunction

" This buffer's own currently staged envelopes (see the file header)
" still among b:himalaya_envelopes, in buffer order -- for a caller
" that wants the envelopes themselves (e.g. goda_himalaya#mailbox#
" move_picker_params() picking a best-effort "exclude" mailbox for the
" move picker) without having to know s:staged_key()'s own format. A
" staged envelope no longer among what is currently loaded is left
" out, same as s:staged_groups().
function! goda_himalaya#mailbox#staged_envelopes() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return []
  endif
  return filter(copy(b:himalaya_envelopes), {_, e -> has_key(staged, s:staged_key(e))})
endfunction

" See goda_himalaya#envelope#unstage()'s own doc comment.
function! goda_himalaya#mailbox#unstage() abort
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#clear_staged()
  else
    call goda_himalaya#mailbox#unstage_current()
  endif
endfunction

" See goda_himalaya#envelope#actions()'s own doc comment (no keymap hints
" in the labels, for the same reason).
function! goda_himalaya#mailbox#actions() abort
  return [
        \ #{label: 'Open', Action: {-> goda_himalaya#mailbox#open_current()}},
        \ #{label: 'Fetch new mail', Action: {-> goda_himalaya#mailbox#fetch_new_mail()}},
        \ #{label: 'Refresh all', Action: {-> goda_himalaya#mailbox#refresh_all()}},
        \ #{label: 'Index full-text', Action: {-> goda_himalaya#mailbox#fulltext_index()}},
        \ #{label: 'Index status', Action: {-> goda_himalaya#mailbox#fulltext_status()}},
        \ #{label: 'Reply', Action: {-> goda_himalaya#mailbox#reply_current()}},
        \ #{label: 'Forward', Action: {-> goda_himalaya#mailbox#forward_current()}},
        \ #{label: 'Toggle seen', Action: {-> goda_himalaya#mailbox#toggle_seen()}},
        \ #{label: 'Mark unseen (staged)', Action: {-> goda_himalaya#mailbox#flag_staged(v:false, 'seen')}},
        \ #{label: 'Toggle flagged', Action: {-> goda_himalaya#mailbox#toggle_flagged()}},
        \ #{label: 'Mark unflagged (staged)', Action: {-> goda_himalaya#mailbox#flag_staged(v:false, 'flagged')}},
        \ #{label: 'Stage', Action: {-> goda_himalaya#mailbox#stage_current()}},
        \ #{label: 'Unstage', Action: {-> goda_himalaya#mailbox#unstage()}},
        \ #{label: 'Move', Chain: function('s:move_chain')},
        \ #{label: 'Set flag color', Chain: {anchor -> goda_himalaya#flagcolor#render(
        \   {color -> goda_himalaya#mailbox#set_flag_color(color)}, anchor)}},
        \ #{label: 'Delete', Action: {-> goda_himalaya#mailbox#delete()}},
        \ #{label: 'Download attachments', Action: {-> goda_himalaya#mailbox#download_attachments_prompt()}},
        \ #{label: 'Open in browser', Action: {-> goda_himalaya#mailbox#open_in_browser()}},
        \ ]
endfunction

" goda_himalaya#mailbox#move_picker_params()'s own {}-refusal handling for
" goda_himalaya#mailbox#actions()'s own "Move" Chain. Unlike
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
  let s:move_params = goda_himalaya#mailbox#move_picker_params()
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
        \ {to -> goda_himalaya#mailbox#move(to)}, a:anchor)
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

" Removes {group}'s own ids (account, mailbox, ids) from
" b:himalaya_staged -- used by the *_staged() actions below to drop
" only the group(s) that actually succeeded, rather than
" s:clear_staged()'s blanket clear: a goda_himalaya#flag()/move()/copy()/
" delete() call is per (account, mailbox) group, so one group's own
" call can fail while another's succeeds, and the failed one's own
" envelopes should stay staged for a retry rather than being silently
" dropped along with everything else just because something else in
" the same batch happened to succeed.
function! s:unstage_group(group) abort
  for id in a:group.ids
    " s:staged_key(), not a hand-rebuilt "\x01"-joined string: this
    " must stay byte-for-byte the same key s:staged_key() itself
    " builds (s:is_staged() and s:staged_groups() both key b:himalaya_staged
    " by it), or an id this unstages would silently stay marked staged
    " regardless.
    let key = s:staged_key(#{account: a:group.account, mailbox: a:group.mailbox, id: id})
    if has_key(b:himalaya_staged, key)
      call remove(b:himalaya_staged, key)
    endif
  endfor
endfunction

" goda_himalaya#mailbox#flag_range()'s staged-set equivalent: one
" goda_himalaya#flag() call per (account, mailbox) group among the
" currently staged envelopes, un-staging only the groups that actually
" succeeded (see s:unstage_group()) and applying the change locally to
" them (s:mark_group_locally(), no re-fetch) -- unstaging first means
" each one's own re-render already reflects no longer being staged, in
" the same pass that applies the flag change. No-op if nothing is
" staged.
function! goda_himalaya#mailbox#flag_staged(add, iana) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  let index = s:index_by_key()
  for g in groups
    if goda_himalaya#flag(g.account, g.mailbox, a:add, [a:iana], g.ids)
      call s:unstage_group(g)
      call s:mark_group_locally(index, g, a:add ? [a:iana] : [], a:add ? [] : [a:iana])
    endif
  endfor
endfunction

" Opens a compose buffer replying to the envelope under the cursor.
" No-op if none.
function! goda_himalaya#mailbox#reply_current() abort
  let envelope = goda_himalaya#mailbox#current()
  if !empty(envelope)
    call goda_himalaya#draft#reply(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#mailbox#reply_current()'s forward equivalent.
function! goda_himalaya#mailbox#forward_current() abort
  let envelope = goda_himalaya#mailbox#current()
  if !empty(envelope)
    call goda_himalaya#draft#forward(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_current()'s equivalent here.
" No-op if none.
function! goda_himalaya#mailbox#download_attachments_current(attachment_ids = [], dir = '') abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  let n = goda_himalaya#download_attachments(envelope.account, envelope.mailbox,
        \ envelope.id, a:attachment_ids, a:dir)
  if n < 0
    return
  endif
  echomsg printf('himalaya: saved %d attachment(s)%s', n,
        \ empty(a:dir) ? '' : ' to ' . a:dir)
endfunction

" goda_himalaya#envelope#download_attachments_prompt()'s equivalent
" here: downloads the staged set's own attachments if it is non-empty,
" else the envelope under the cursor's.
function! goda_himalaya#mailbox#download_attachments_prompt() abort
  let dir = input('Download attachments to (blank: himalaya default): ', '', 'dir')
  redraw | echo
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#download_attachments_staged(dir)
  else
    call goda_himalaya#mailbox#download_attachments_current([], dir)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_staged()'s equivalent
" here. Unlike flag_staged()/move_staged()/..., this needs no
" s:staged_groups() of its own: each download is already its own
" single-(account, mailbox) call (there being no way to batch several
" messages' own attachments into one goda_himalaya#download_attachments()
" call regardless of whether they share an (account, mailbox) or not),
" so grouping by it first would buy nothing. No-op if nothing is
" staged.
function! goda_himalaya#mailbox#download_attachments_staged(dir) abort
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
    let key = s:staged_key(envelope)
    if !has_key(staged, key)
      continue
    endif
    let n = goda_himalaya#download_attachments(envelope.account, envelope.mailbox,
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

" goda_himalaya#envelope#open_in_browser_current()'s equivalent here.
" No-op if none. Always exactly the envelope under the cursor, never
" the staged set -- see goda_himalaya#mailbox#open_in_browser()'s own
" doc comment for that dispatch.
function! goda_himalaya#mailbox#open_in_browser_current() abort
  let envelope = goda_himalaya#mailbox#current()
  if !empty(envelope)
    call goda_himalaya#open_in_browser(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" goda_himalaya#envelope#open_in_browser_staged()'s equivalent here.
" No-op if nothing is staged.
function! goda_himalaya#mailbox#open_in_browser_staged() abort
  let staged = get(b:, 'himalaya_staged', {})
  if empty(staged)
    return
  endif
  let bufnr = bufnr('%')
  let opened = 0
  for i in range(len(b:himalaya_envelopes))
    let envelope = b:himalaya_envelopes[i]
    let key = s:staged_key(envelope)
    if !has_key(staged, key)
      continue
    endif
    if goda_himalaya#open_in_browser(envelope.account, envelope.mailbox, envelope.id)
      let opened += 1
      call remove(staged, key)
      call s:redraw_line(bufnr, i, envelope)
    endif
  endfor
  echomsg printf('himalaya: opened %d message(s) in the browser', opened)
endfunction

" goda_himalaya#envelope#open_in_browser()'s equivalent here.
function! goda_himalaya#mailbox#open_in_browser() abort
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#open_in_browser_staged()
  else
    call goda_himalaya#mailbox#open_in_browser_current()
  endif
endfunction

" Moves the envelope under the cursor to mailbox {to} in its own
" account, then reloads. No-op if none.
function! goda_himalaya#mailbox#move_current(to) abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#move(envelope.account, envelope.mailbox, a:to, [envelope.id])
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" goda_himalaya#mailbox#move_current()'s range equivalent. Unlike
" goda_himalaya#mailbox#flag_range()/delete_range(), refuses outright (a
" message, no-op) when the selection spans more than one account: a
" single {to} mailbox name applied across different accounts' own
" folder structures (which may not even share that name) is not
" something this guesses at, unlike flag/delete which stay unambiguous
" per (account, mailbox) group regardless.
function! goda_himalaya#mailbox#move_range(to, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: move_range refuses a selection spanning more than one account'
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#move(g.account, g.mailbox, a:to, g.ids)
      let changed = v:true
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" goda_himalaya#mailbox#move_current()'s staged-set equivalent, with the
" same single-account restriction as move_range() -- see
" goda_himalaya#mailbox#flag_staged()'s own doc comment for the rest.
function! goda_himalaya#mailbox#move_staged(to) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: move_staged refuses a staged set spanning more than one account'
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#move(g.account, g.mailbox, a:to, g.ids)
      let changed = v:true
      call s:unstage_group(g)
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" Moves {to} the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#mailbox#toggle_seen()/toggle_flagged() use.
function! goda_himalaya#mailbox#move(to) abort
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#move_staged(a:to)
  else
    call goda_himalaya#mailbox#move_current(a:to)
  endif
endfunction

" Sets the envelope under the cursor to Apple Mail's own colored-flag
" {color} (see goda_himalaya#set_flag_color()), applying the same flag
" change locally (mark_flags_locally(), no re-fetch) once the server
" call itself succeeds. No-op if none.
function! goda_himalaya#mailbox#set_flag_color_current(color) abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#set_flag_color(envelope.account, envelope.mailbox, [envelope.id], a:color)
    let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
    call goda_himalaya#mailbox#mark_flags_locally(bufnr('%'), line('.') - 1, add_flags, remove_flags)
  endif
endfunction

" goda_himalaya#mailbox#set_flag_color_current()'s staged-set equivalent --
" groups by (account, mailbox) the same way goda_himalaya#mailbox#flag_staged()
" itself does (unlike Move, there is no single destination to resolve
" here, so a staged set spanning several accounts/mailboxes is never
" refused the way goda_himalaya#mailbox#move_staged() refuses one).
function! goda_himalaya#mailbox#set_flag_color_staged(color) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
  let index = s:index_by_key()
  for g in groups
    if goda_himalaya#set_flag_color(g.account, g.mailbox, g.ids, a:color)
      call s:unstage_group(g)
      call s:mark_group_locally(index, g, add_flags, remove_flags)
    endif
  endfor
endfunction

" Sets {color} on the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#mailbox#move() itself uses.
function! goda_himalaya#mailbox#set_flag_color(color) abort
  if !empty(goda_himalaya#mailbox#staged_envelopes())
    call goda_himalaya#mailbox#set_flag_color_staged(a:color)
  else
    call goda_himalaya#mailbox#set_flag_color_current(a:color)
  endif
endfunction

" {account, exclude} to pass to goda_himalaya#move#render() for whatever
" goda_himalaya#mailbox#move(to) above is about to act on -- the staged set
" if non-empty, else the envelope under the cursor. {} (silently --
" there is nothing wrong, just nothing to move) if there is nothing to
" move. {error: "..."} if the staged set spans more than one account:
" the picker only ever lists one account's own real mailboxes, so a
" multi-account staged set has no single list to show it for at all --
" refused right here with the exact same message
" goda_himalaya#mailbox#move_staged() would give anyway on selection, rather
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
function! goda_himalaya#mailbox#move_picker_params() abort
  let envelopes = goda_himalaya#mailbox#staged_envelopes()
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
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return {}
  endif
  return #{account: envelope.account, exclude: envelope.mailbox}
endfunction

" goda_himalaya#mailbox#move_range()'s non-destructive equivalent, with the
" same single-account restriction.
function! goda_himalaya#mailbox#copy_range(to, line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: copy_range refuses a selection spanning more than one account'
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#copy(g.account, g.mailbox, a:to, g.ids)
      let changed = v:true
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" goda_himalaya#mailbox#move_staged()'s non-destructive equivalent.
function! goda_himalaya#mailbox#copy_staged(to) abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  if len(s:range_accounts(groups)) > 1
    echomsg 'himalaya: copy_staged refuses a staged set spanning more than one account'
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#copy(g.account, g.mailbox, a:to, g.ids)
      let changed = v:true
      call s:unstage_group(g)
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" Deletes the envelope under the cursor, then reloads. No-op if none.
function! goda_himalaya#mailbox#delete_current() abort
  let envelope = goda_himalaya#mailbox#current()
  if empty(envelope)
    return
  endif
  if goda_himalaya#delete(envelope.account, envelope.mailbox, [envelope.id])
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" goda_himalaya#mailbox#delete_current()'s range equivalent -- see
" goda_himalaya#mailbox#flag_range()'s own doc comment for the grouping.
function! goda_himalaya#mailbox#delete_range(line1, line2) abort
  let groups = s:range_groups(a:line1, a:line2)
  if empty(groups)
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#delete(g.account, g.mailbox, g.ids)
      let changed = v:true
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" goda_himalaya#mailbox#delete_current()'s staged-set equivalent -- see
" goda_himalaya#mailbox#flag_staged()'s own doc comment for the grouping.
function! goda_himalaya#mailbox#delete_staged() abort
  let groups = s:staged_groups()
  if empty(groups)
    return
  endif
  let changed = v:false
  for g in groups
    if goda_himalaya#delete(g.account, g.mailbox, g.ids)
      let changed = v:true
      call s:unstage_group(g)
    endif
  endfor
  if changed
    call goda_himalaya#mailbox#refresh_all()
  endif
endfunction

" See goda_himalaya#envelope#delete()'s own doc comment.
function! goda_himalaya#mailbox#delete() abort
  let n = len(goda_himalaya#mailbox#staged_envelopes())
  if n > 0
    let ok = input(printf('Delete %d staged message(s)? (y/N) ', n)) ==? 'y'
    redraw | echo
    if ok
      call goda_himalaya#mailbox#delete_staged()
    endif
    return
  endif
  if empty(goda_himalaya#mailbox#current())
    return
  endif
  let ok = input('Delete this message? (y/N) ') ==? 'y'
  redraw | echo
  if ok
    call goda_himalaya#mailbox#delete_current()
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
        \ a:envelope.sender, a:envelope.subject)
endfunction
