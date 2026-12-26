" The envelope-list buffer: one buffer per (account, mailbox), filetype
" goda-himalaya-envelope. Defines no keymaps; bind the functions below to
" whatever keys you like in your own config.
"
" Envelopes are loaded a page (goda_himalaya#list()'s own pagination) at a
" time and appended to the buffer as the cursor nears the bottom (see
" goda_himalaya#envelope#maybe_load_more(),
" goda_himalaya#config()'s envelope_prefetch_margin) rather than all at once, so
" opening a large mailbox stays cheap. That fetch itself runs in the
" background, so Vim does not block while it runs, the header (line 1,
" autoload/goda_himalaya/header.vim) saying "loading more..." meanwhile.
"
" Buffer-local state:
"   b:himalaya_account    the account this buffer lists
"   b:himalaya_mailbox    the mailbox this buffer lists
"   b:himalaya_envelopes  the envelopes this buffer lists, in display
"     order; line N+1 <-> this[N]. A contiguous prefix of the mailbox's
"     own newest-first ordering, deduplicated by id. Deliberately NOT a
"     list of server pages (it was, once): an index that doubles as a page
"     number cannot survive prepending what arrived above it, and server
"     pagination shifts under every arrival and departure anyway -- see
"     goda_himalaya#envelope#fetch_new_mail().
"   b:himalaya_has_more   whether a next, not yet loaded, page might exist
"   b:himalaya_fetched_pages  how many pages goda_himalaya#envelope#
"     refresh_all() last rebuilt this list from, used only while
"     b:himalaya_page_size is still unknown (see s:covered_pages())
"   b:himalaya_load_shift  how far the mailbox was found to have moved under
"     this list at the last load-more, as a hint for aiming the next
"     overlapping window (see goda_himalaya#envelope#maybe_load_more()).
"     Never trusted: every window is checked against the list it overlaps,
"     so a wrong hint costs a refresh, never a wrong row
"   b:himalaya_page_size  the effective page size, observed from the
"     longest page actually returned: goda_himalaya#account_page_size() is
"     0 unless the user set one, himalaya's own default answering instead,
"     so only an answer reveals it. 0 until one comes back.
"   b:himalaya_search_active  b:himalaya_envelopes is actually a
"     goda_himalaya#envelope#show_results() search result, not a prefix of
"     the mailbox at all; fetch_new_mail()/refresh_all() check this to
"     re-run that search instead of fetching pages over it
"   b:himalaya_search_query  the query goda_himalaya#search#submit() last ran
"     here, for s:refresh_search() to re-run instead of fetching a real
"     "page 1" over it
"   b:himalaya_loading_more  guards against two concurrent load-mores
"   b:himalaya_load_more_retry_at  the time (goda_himalaya#backoff#now())
"     before which no load-more starts, after one that failed; 0 while
"     none is held off (see s:hold_load_more())
"   b:himalaya_load_more_delay  how many seconds that wait was, 0 for none
"     yet: the next one in a row is twice as long
"   b:himalaya_load_more_error  the load-more error said last, so that it
"     is said once rather than for every retry failing the same way
"   b:himalaya_load_more_request_id  bumped (goda_himalaya#envelope#
"     invalidate_inflight()) on every load-more, and by fetch_new_mail()/
"     refresh_all()/show_results()/show_results_bufnr()/
"     goda_himalaya#search#submit()/s:refresh_search(), every one of which
"     can otherwise race one already in flight, so a stale answer --
"     one a later such call has superseded, or one for a buffer
"     already gone -- can be told apart and discarded; see
"     goda_himalaya#envelope#_more_loaded()/goda_himalaya#search#_result_loaded().
"   b:himalaya_staged  {key: true}, the envelopes currently staged (see
"     goda_himalaya#envelope#stage_current()), keyed by s:staged_key() --
"     independent of what fetch_new_mail()/refresh_all()/load-more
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

" Opens (or reuses) the envelope-list buffer for {account}/{mailbox} and
" starts loading it in the background (goda_himalaya#envelope#refresh_all()):
" a fresh buffer shows only its header, busy, until the first rows land.
" Returns the buffer number.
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
  if fresh || !exists('b:himalaya_envelopes')
    let b:himalaya_envelopes = []
    let b:himalaya_has_more = v:true
    let b:himalaya_fetched_pages = 0
    let b:himalaya_load_shift = 0
    let b:himalaya_page_size = 0
    let b:himalaya_loaded = v:false
  endif
  if get(b:, 'himalaya_search_active', v:false)
    " Coming back to a buffer still showing search results (e.g. through
    " the account picker): what was asked for is this mailbox's own
    " listing, not that search, so drop it rather than let
    " goda_himalaya#envelope#refresh_all() re-run it. b:himalaya_has_more
    " was forced false for the search's single result set and has to be
    " opened back up, or load-more here would never work again.
    let b:himalaya_search_active = v:false
    let b:himalaya_envelopes = []
    let b:himalaya_has_more = v:true
    let b:himalaya_fetched_pages = 0
    let b:himalaya_load_shift = 0
    let b:himalaya_loaded = v:false
  endif
  if fresh || line('$') < s:first_lnum() || !goda_himalaya#header#shows(bufnr('%'), s:tag(bufnr('%')))
    call s:draw(bufnr('%'))
  endif
  call goda_himalaya#envelope#refresh_all()
  call goda_himalaya#auto#ensure()
  " The sender column shows recipients in a sent or drafts mailbox, which
  " takes the mailbox's role; redrawn once it is known.
  let bufnr = bufnr('%')
  call goda_himalaya#load_mailbox_roles(a:account, {-> s:redraw_rows(bufnr)})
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

" What {bufnr}'s header says: which account and mailbox it lists, and the
" query when it is showing a search's results instead.
function! s:tag(bufnr) abort
  let tag = goda_himalaya#account_label(getbufvar(a:bufnr, 'himalaya_account'))
        \ . '/' . getbufvar(a:bufnr, 'himalaya_mailbox')
  if getbufvar(a:bufnr, 'himalaya_search_active', v:false)
    let query = getbufvar(a:bufnr, 'himalaya_search_query', '')
    let tag .= empty(query) ? '  (search)' : '  search: ' . query
  endif
  return tag
endfunction

" Invalidates any list request already in flight for {bufnr} -- a
" load-more, a refresh, a fetch of new mail or a search: bumps
" b:himalaya_load_more_request_id (so the answer, whenever it lands, is
" told apart from and discarded by whichever callback receives it -- were
" it applied instead, it would put stale data on top of whatever replaced
" it), clears b:himalaya_loading_more, and ends that request's header
" status. Public (not s:): goda-himalaya-search's own submit() goes
" through goda_himalaya#envelope#start_search(), which calls this on its
" TARGET envelope buffer, not its own.
"
" Does NOT itself start a new request -- every caller that starts one
" calls this first (s:begin_list_request() does), then reads the bumped
" value back as its own request's id.
function! goda_himalaya#envelope#invalidate_inflight(bufnr) abort
  call setbufvar(a:bufnr, 'himalaya_load_more_request_id',
        \ getbufvar(a:bufnr, 'himalaya_load_more_request_id', 0) + 1)
  call setbufvar(a:bufnr, 'himalaya_loading_more', v:false)
  call s:end_list_request(a:bufnr)
endfunction

" The id of {bufnr}'s latest list request (see s:current_request()).
function! goda_himalaya#envelope#request_id(bufnr) abort
  return getbufvar(a:bufnr, 'himalaya_load_more_request_id', 0)
endfunction

" Starts a new list request for {bufnr}, superseding any in flight, with
" {label} in its header while it runs. Returns the request's id, which its
" callback compares against b:himalaya_load_more_request_id (see
" s:current_request()).
function! s:begin_list_request(bufnr, label) abort
  call goda_himalaya#envelope#invalidate_inflight(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_list_job', goda_himalaya#header#begin(a:bufnr, a:label))
  " Removals made from here on may not be reflected in what this request
  " brings back (see s:remove_locally()).
  call setbufvar(a:bufnr, 'himalaya_gone', {})
  return getbufvar(a:bufnr, 'himalaya_load_more_request_id')
endfunction

" Ends the header status of {bufnr}'s list request, if one is showing.
function! s:end_list_request(bufnr) abort
  let job = getbufvar(a:bufnr, 'himalaya_list_job', 0)
  if job
    call goda_himalaya#header#end(a:bufnr, job)
    call setbufvar(a:bufnr, 'himalaya_list_job', 0)
  endif
endfunction

" Holds {bufnr}'s load-more off for a while after one failed with {error}
" (the account's server is down, say): goda_himalaya#envelope#
" maybe_load_more() starts none until goda_himalaya#backoff#next()
" seconds have passed, longer with every failure in a row, and the first
" one after that is the retry. Without it the load-more would be asked
" for again on every cursor movement near the end of the list. Returns
" whether {error} is new, that is, not the one said last.
function! s:hold_load_more(bufnr, error) abort
  let delay = goda_himalaya#backoff#next(getbufvar(a:bufnr, 'himalaya_load_more_delay', 0))
  call setbufvar(a:bufnr, 'himalaya_load_more_delay', delay)
  call setbufvar(a:bufnr, 'himalaya_load_more_retry_at', goda_himalaya#backoff#now() + delay)
  let new = getbufvar(a:bufnr, 'himalaya_load_more_error', '') !=# a:error
  call setbufvar(a:bufnr, 'himalaya_load_more_error', a:error)
  return new
endfunction

" Lets {bufnr}'s load-more start again at once (see s:hold_load_more()):
" the mailbox has answered, or the user has asked for a refresh.
function! s:release_load_more(bufnr) abort
  call setbufvar(a:bufnr, 'himalaya_load_more_delay', 0)
  call setbufvar(a:bufnr, 'himalaya_load_more_retry_at', 0)
  call setbufvar(a:bufnr, 'himalaya_load_more_error', '')
endfunction

" Whether {bufnr}'s load-more is held off right now (s:hold_load_more()).
function! s:load_more_held(bufnr) abort
  let retry_at = getbufvar(a:bufnr, 'himalaya_load_more_retry_at', 0)
  return retry_at > 0 && goda_himalaya#backoff#now() < retry_at
endfunction

" Whether a list request is running for {bufnr}.
function! s:list_request_running(bufnr) abort
  return getbufvar(a:bufnr, 'himalaya_list_job', 0) != 0
endfunction

" Whether the answer to request {request_id} of {bufnr} is still wanted.
function! s:current_request(bufnr, request_id) abort
  return bufexists(a:bufnr)
        \ && getbufvar(a:bufnr, 'himalaya_load_more_request_id', -1) ==# a:request_id
endfunction

" {rows} without the ones this list has dropped (moved or deleted from
" here) while the request that fetched them was running: such a request
" may well have read the mailbox before the move landed.
function! s:without_gone(bufnr, rows) abort
  let gone = getbufvar(a:bufnr, 'himalaya_gone', {})
  return empty(gone) ? a:rows : filter(copy(a:rows), '!has_key(gone, v:val.id)')
endfunction

" How many whole server pages {bufnr}'s list spans, rounded UP: the page a
" partial last page sits in is one this buffer covers, and
" s:refresh_all() without {reset} has to re-fetch it or the list would
" come back shorter than it went in (s:remove_locally() and
" fetch_new_mail() both leave a partial page behind, so that is the normal
" case, not the exception).
function! s:covered_pages(bufnr) abort
  let size = getbufvar(a:bufnr, 'himalaya_page_size', 0)
  if size <= 0
    return max([1, getbufvar(a:bufnr, 'himalaya_fetched_pages', 0)])
  endif
  return max([1, (len(getbufvar(a:bufnr, 'himalaya_envelopes', [])) + size - 1) / size])
endfunction

" Records {rows}' own length as {bufnr}'s effective page size if it is the
" longest page seen so far. The last page of a mailbox is short, so the
" maximum -- not the most recent -- is the one that means anything.
function! s:observe_page_size(bufnr, rows) abort
  call setbufvar(a:bufnr, 'himalaya_page_size',
        \ max([getbufvar(a:bufnr, 'himalaya_page_size', 0), len(a:rows)]))
endfunction

" Appends {rows} to {into}, skipping any id already in {seen} (a
" {id: true} set, extended as it goes). Overlap is expected rather than
" exceptional: server pagination shifts whenever mail arrives or leaves,
" so a page fetched now can repeat rows an earlier fetch already placed --
" dropping the repeat is what keeps the list a clean prefix of the mailbox
" instead of growing duplicates.
function! s:extend_unique(into, seen, rows) abort
  for envelope in a:rows
    if has_key(a:seen, envelope.id)
      continue
    endif
    let a:seen[envelope.id] = v:true
    call add(a:into, envelope)
  endfor
endfunction

" {bufnr}'s own ids as a {id: true} set.
function! s:id_set(bufnr) abort
  let seen = {}
  for envelope in getbufvar(a:bufnr, 'himalaya_envelopes', [])
    let seen[envelope.id] = v:true
  endfor
  return seen
endfunction

" The [page, size] of the window a load-more asks for, given {aim} -- where
" this list is expected to end in the mailbox now (its length plus
" b:himalaya_load_shift) -- and the effective page size {size}. himalaya
" serves [size*(page-1), size*page), so choosing both places the window.
" It must START at least a few rows ABOVE {aim} (min({aim}, max(3, {size}/2))
" of them), so the answer overlaps rows this list already holds and can
" prove it continues them, and it must END below {aim}, or nothing new comes
" back. Among the sizes in [{size}, 2*{size}) that satisfy both, the one
" reaching furthest past {aim} wins; if none does, one window from the top
" down past {aim} ([1, {aim}+{size}]). With an empty list ({aim} 0) there is
" nothing to overlap, and it is simply page 1.
function! s:overlap_window(aim, size) abort
  if a:aim <= 0
    return [1, a:size]
  endif
  let m = min([a:aim, max([3, a:size / 2])])
  let best = [1, a:aim + a:size, a:size]
  let found = 0
  for q in range(a:size, 2 * a:size - 1)
    let p = (a:aim - m) / q + 1
    let gain = q * p - a:aim
    if gain > 0 && (!found || gain > best[2])
      let best = [p, q, gain]
      let found = 1
    endif
  endfor
  return best[0 : 1]
endfunction

" The index of the LAST row of {rows} that {seen} already holds, or -1 when
" it holds none of them. -1 means the window does not overlap this list at
" all and cannot be appended; otherwise everything after that index is new
" (see goda_himalaya#envelope#_more_loaded()).
function! s:last_held(seen, rows) abort
  let last = -1
  for i in range(len(a:rows))
    if has_key(a:seen, a:rows[i].id)
      let last = i
    endif
  endfor
  return last
endfunction

" Fetches whatever has arrived above this list's own first row, in the
" background, and prepends it, leaving every row already loaded exactly
" where it is (and every window's cursor on the envelope it was on).
"
" Pages forward from page 1 until the first row it finds that this buffer
" already holds, and keeps only what sat above that -- so the cost follows
" how much new mail there is, not how far down the list the cursor has
" gone. Only ever ADDS at the top: replacing page 1 instead would drop
" whatever the arrivals pushed off its end (3 arrivals push 3 rows into
" what was page 2, which this buffer would then be missing outright).
"
" Says so when nothing arrived. When that first row cannot be found within
" goda_himalaya#config()'s fetch_new_mail_max_pages (default 10) -- moved, deleted
" or expunged from another client, so there is no boundary to stop at --
" there is nothing to prepend onto and goda_himalaya#envelope#refresh_all()
" takes over instead. That cap is also what stops this paging forever.
"
" On a goda_himalaya#envelope#show_results() view this re-runs that search
" instead: its rows are not a prefix of the mailbox, so no page of the
" mailbox contains a boundary to stop at.
function! goda_himalaya#envelope#fetch_new_mail() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_account')
    return
  endif
  call goda_himalaya#envelope#fetch_new_mail_for(bufnr('%'))
endfunction

" goda_himalaya#envelope#fetch_new_mail() for {bufnr}, which needs neither
" to be current nor to be in a window.
"
" {opts}.auto set means the fetch was started by the automatic fetch
" (autoload/goda_himalaya/auto.vim): its header says "checking mail...",
" it reports nothing but an error that differs from the last one (see
" goda_himalaya#auto#report_error()), a search-results view is left
" alone (re-running the search on every tick would be far too costly),
" and once it is over every window on {bufnr} gets the load-more the
" fetch held off.
function! goda_himalaya#envelope#fetch_new_mail_for(bufnr, opts = {}) abort
  if !bufexists(a:bufnr)
        \ || getbufvar(a:bufnr, '&filetype') !=# 'goda-himalaya-envelope'
        \ || getbufvar(a:bufnr, 'himalaya_account', '') ==# ''
    return
  endif
  let auto = get(a:opts, 'auto', v:false)
  if getbufvar(a:bufnr, 'himalaya_search_active', v:false)
    if !auto
      call s:refresh_search(a:bufnr)
    endif
    return
  endif
  if empty(getbufvar(a:bufnr, 'himalaya_envelopes', []))
    " Nothing to anchor on: refreshed instead. Once the list has loaded,
    " what that brings into it is new mail (s:arrivals()).
    call s:refresh_all(a:bufnr, v:true, auto, getbufvar(a:bufnr, 'himalaya_loaded', v:false))
    return
  endif
  call goda_himalaya#auto#stamp(a:bufnr)
  let st = #{bufnr: a:bufnr, page: 1, arrived: [], auto: auto,
        \ cap: max([1, goda_himalaya#option('fetch_new_mail_max_pages')]),
        \ requestId: s:begin_list_request(a:bufnr,
        \   auto ? 'checking mail...' : 'fetching new mail...')}
  call s:list_page(st, function('s:new_mail_page'))
endfunction

" Says {msg} about list request {st}: always for one the user asked for,
" and for an automatic one (see goda_himalaya#envelope#fetch_new_mail_for())
" only when it is an {error}.
function! s:report(st, msg, error = v:false) abort
  if !get(a:st, 'auto', v:false)
    echomsg a:msg
  elseif a:error
    call goda_himalaya#auto#report_error(a:st.bufnr, a:msg)
  endif
endfunction

" Ends automatic list request {st} (a no-op for any other): an error-free
" end clears the last error reported, and every window on its buffer gets
" the load-more that could not start while the request ran (load-more is
" CursorMoved-driven, so nothing else would start it before the cursor
" moves).
function! s:auto_settled(st, ok) abort
  if !get(a:st, 'auto', v:false) || !bufexists(a:st.bufnr)
    return
  endif
  if a:ok
    call goda_himalaya#auto#succeeded(a:st.bufnr)
  endif
  for winid in win_findbuf(a:st.bufnr)
    call win_execute(winid, 'call goda_himalaya#envelope#maybe_load_more()')
  endfor
endfunction

" Asks for page {st}.page of {st}.bufnr's mailbox in the background and
" hands it to {Then}({st}, {rows}, {error}) -- unless a later list request
" has superseded {st}.requestId by then, in which case nothing happens.
function! s:list_page(st, Then) abort
  let account = getbufvar(a:st.bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:st.bufnr, 'himalaya_mailbox')
  let st = a:st
  let Then = a:Then
  if !goda_himalaya#async('list', [account, mailbox, st.page, v:true,
        \ goda_himalaya#account_page_size(account)],
        \ {rows, error -> s:current_request(st.bufnr, st.requestId)
        \   ? Then(st, rows is v:null ? [] : rows, error) : 0},
        \ get(st, 'auto', v:false) ? goda_himalaya#auto#timeout() : 0)
    call s:end_list_request(a:st.bufnr)
  endif
endfunction

function! s:new_mail_page(st, rows, error) abort
  let bufnr = a:st.bufnr
  if !empty(a:error)
    call s:end_list_request(bufnr)
    call s:report(a:st, 'himalaya: fetching page ' . a:st.page
          \ . ' failed; nothing added: ' . a:error, v:true)
    call s:auto_settled(a:st, v:false)
    return
  endif
  call s:observe_page_size(bufnr, a:rows)
  let seen = s:id_set(bufnr)
  let found = v:false
  if !empty(a:rows)
    " The boundary is the first row this buffer ALREADY HOLDS, not its own
    " first row specifically: the list is an ordered prefix, so either
    " stops in the same place, but a head that another client deleted would
    " otherwise never turn up and send this paging to the cap and then into
    " a full refresh -- for one missing message.
    let idx = -1
    for i in range(len(a:rows))
      if has_key(seen, a:rows[i].id)
        let idx = i
        break
      endif
    endfor
    if idx >= 0
      " idx 0 means nothing arrived above it. NOT an unguarded
      " rows[0 : idx - 1]: Vim reads a -1 slice end as the last item,
      " which would take the whole page instead of none of it.
      if idx > 0
        call extend(a:st.arrived, a:rows[0 : idx - 1])
      endif
      let found = v:true
    else
      call extend(a:st.arrived, a:rows)
      if a:st.page < a:st.cap
        let a:st.page += 1
        call s:list_page(a:st, function('s:new_mail_page'))
        return
      endif
    endif
  endif
  call s:end_list_request(bufnr)
  if !found
    call s:report(a:st, 'himalaya: nothing this list holds is in the first '
          \ . a:st.cap . ' pages any more; refreshing all of it')
    call s:refresh_all(bufnr, v:false, get(a:st, 'auto', v:false), v:true)
    return
  endif
  " The mailbox answered, so a load-more held off after failing may go
  " again (s:hold_load_more()).
  call s:release_load_more(bufnr)
  let prepend = []
  call s:extend_unique(prepend, seen, s:without_gone(bufnr, a:st.arrived))
  if !empty(prepend)
    call s:prepend_rows(bufnr, prepend)
  endif
  call s:announce_arrivals(a:st, prepend)
  call s:auto_settled(a:st, v:true)
endfunction

" Announces {arrived}, the new mail a fetch has just put into list
" request {st}'s list: read ahead, the count reported, and
" `User GodaHimalaya:NewMail` fired for them. With {scroll}, every window
" showing the list also scrolls up so what arrived is in view, the cursor
" on the envelope it was on (goda_himalaya#show_newest()). Without it
" nothing scrolls: for rows s:prepend_rows() put in, which has scrolled
" already.
"
" {arrived} is v:null when what arrived cannot be told (s:arrivals()):
" nothing is scrolled or announced, and only that much is said.
function! s:announce_arrivals(st, arrived, scroll = v:false) abort
  let bufnr = a:st.bufnr
  if type(a:arrived) != v:t_list
    call s:report(a:st, 'himalaya: refreshed; cannot tell what is new')
    return
  endif
  if empty(a:arrived)
    call s:report(a:st, 'himalaya: no new mail')
    return
  endif
  if a:scroll
    for winid in win_findbuf(bufnr)
      call win_execute(winid, 'call goda_himalaya#show_newest()')
    endfor
  endif
  call s:prefetch_arrivals(bufnr, a:arrived)
  call s:report(a:st, printf('himalaya: %d new', len(a:arrived)))
  call goda_himalaya#_fire_new_mail(bufnr, a:arrived, get(a:st, 'auto', v:false))
endfunction

" The rows of {after} above the first of {before}'s rows still in it:
" what a refresh standing in for a fetch of new mail brought in, the same
" rows that fetch would have taken (s:new_mail_page()). Rows further down
" that {before} lacked are gaps in it filling in, not arrivals. v:null,
" not [], when no row of a non-empty {before} is left in a non-empty
" {after}, or when {before} is empty but was not {complete} (all the
" mailbox had, no further page left): then nothing can be told apart -- the usual case, since the fetch fell back
" on not finding one in its first pages.
function! s:arrivals(before, after, complete) abort
  if empty(a:after)
    return []
  elseif empty(a:before)
    " A loaded list that held nothing: all of it arrived if that was all
    " there was; if not, what it lacked may be what is coming in now.
    return a:complete ? copy(a:after) : v:null
  endif
  let held = {}
  for envelope in a:before
    let held[envelope.id] = v:true
  endfor
  for i in range(len(a:after))
    if has_key(held, a:after[i].id)
      " NOT an unguarded after[0 : i - 1]: Vim reads a -1 slice end as the
      " last item.
      return i > 0 ? a:after[0 : i - 1] : []
    endif
  endfor
  return v:null
endfunction

" Re-fetches the first page in the background, bypassing the cache, and
" replaces the list with it -- back to the size a fresh open has, however
" far load-more and fetch_new_mail() had grown it, so a list left open for
" days costs no more to refresh than a new one. Load-more fills the rest
" back in as the cursor nears the end. Every window's cursor goes back
" on the envelope it was on (by id) if that is still in the list. Unlike
" goda_himalaya#envelope#fetch_new_mail() this also picks up what changed
" in rows already loaded -- flags set from another client, messages that
" left the mailbox. The rows already drawn stay until the answer replaces
" them.
"
" On a goda_himalaya#envelope#show_results() view this re-runs that search
" instead, for the same reason fetch_new_mail() does.
function! goda_himalaya#envelope#refresh_all() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_account')
    return
  endif
  call s:refresh_all(bufnr('%'))
endfunction

" goda_himalaya#envelope#refresh_all() for {bufnr}, which needs neither to
" be current nor to be in a window. With {reset} false it re-fetches every
" page the list currently covers instead (s:covered_pages()): for
" recovering from a list that drifted from the mailbox, where shrinking it
" would throw the cursor off whatever the user had scrolled to. {auto}:
" started by (or on behalf of) an automatic fetch, see
" goda_himalaya#envelope#fetch_new_mail_for(). {fetching}: standing in for
" a fetch of new mail that could not find where this list's rows begin,
" so what the refresh brings in above them is new mail, shown and
" announced as such (s:announce_arrivals()).
function! s:refresh_all(bufnr, reset = v:true, auto = v:false, fetching = v:false) abort
  if getbufvar(a:bufnr, 'himalaya_search_active', v:false)
    if !a:auto
      call s:refresh_search(a:bufnr)
    endif
    return
  endif
  call goda_himalaya#auto#stamp(a:bufnr)
  if !a:auto
    " Asked for by hand: a load-more held off after failing
    " (s:hold_load_more()) may try again as soon as this is over.
    call s:release_load_more(a:bufnr)
  endif
  let loaded = getbufvar(a:bufnr, 'himalaya_loaded', v:false)
  let depth = a:reset ? 1 : s:covered_pages(a:bufnr)
  let label = a:auto ? 'checking mail...' : loaded ? 'refreshing...' : 'loading...'
  let st = #{bufnr: a:bufnr, page: 1, depth: depth, rows: [], seen: {}, auto: a:auto,
        \ fetching: a:fetching,
        \ complete: !getbufvar(a:bufnr, 'himalaya_has_more', v:true), requestId: s:begin_list_request(a:bufnr, label)}
  call s:list_page(st, function('s:refresh_page'))
endfunction

function! s:refresh_page(st, rows, error) abort
  let bufnr = a:st.bufnr
  if !empty(a:error)
    " Not the end of the mailbox, just a page that did not come back.
    " Taking the rows gathered so far would truncate the list to
    " whatever answered, and marking it exhausted would stop load-more
    " ever filling the rest in. Leave what is on screen alone.
    call s:end_list_request(bufnr)
    call s:report(a:st, 'himalaya: refreshing page ' . a:st.page
          \ . ' failed; keeping what is loaded: ' . a:error, v:true)
    call s:auto_settled(a:st, v:false)
    return
  endif
  call s:observe_page_size(bufnr, a:rows)
  if !empty(a:rows)
    call s:extend_unique(a:st.rows, a:st.seen, a:rows)
    if a:st.page < a:st.depth
      let a:st.page += 1
      call s:list_page(a:st, function('s:refresh_page'))
      return
    endif
  endif
  call s:end_list_request(bufnr)
  if get(a:st, 'auto', v:false) && goda_himalaya#auto#user_busy(bufnr)
    call goda_himalaya#auto#put_off(bufnr)
    return
  endif
  call setbufvar(bufnr, 'himalaya_fetched_pages', a:st.depth)
  call setbufvar(bufnr, 'himalaya_load_shift', 0)
  " The mailbox answered: see s:new_mail_page().
  call s:release_load_more(bufnr)
  " A page that came back empty is the end of the mailbox; otherwise there
  " may well be another one past the ones just re-fetched.
  call setbufvar(bufnr, 'himalaya_has_more', !empty(a:rows))
  call setbufvar(bufnr, 'himalaya_loaded', v:true)
  let before = getbufvar(bufnr, 'himalaya_envelopes', [])
  let after = s:without_gone(bufnr, a:st.rows)
  call s:replace_rows(bufnr, after)
  if get(a:st, 'fetching', v:false)
    call s:announce_arrivals(a:st, s:arrivals(before, after, a:st.complete), v:true)
  endif
  call s:auto_settled(a:st, v:true)
endfunction

" Drops {ids} from {bufnr}'s own list and redraws, fetching nothing:
" move/delete took them out of this mailbox, so those rows are simply
" gone. A flat list has no page boundary to keep filled, and the next
" load-more picks up from wherever the list now ends.
"
" A refresh or fetch of new mail still running is let finish: it may have
" read the mailbox before the removal landed, so {ids} are remembered
" (b:himalaya_gone) and kept out of whatever it brings back. A load-more
" is cancelled instead: it asked for a window computed before these rows
" left, and letting it land would append from the wrong boundary.
function! s:remove_locally(bufnr, ids) abort
  if empty(a:ids) || !bufexists(a:bufnr)
    return
  endif
  let drop = {}
  for id in a:ids
    let drop[id] = v:true
  endfor
  if getbufvar(a:bufnr, 'himalaya_loading_more', v:false)
    call goda_himalaya#envelope#invalidate_inflight(a:bufnr)
  endif
  call setbufvar(a:bufnr, 'himalaya_gone', extend(getbufvar(a:bufnr, 'himalaya_gone', {}), drop))
  " Where each cursor is, not what is under it: what is under it is
  " usually one of the rows about to go, and falling back on a vanished id
  " drops the cursor to the very last line -- which then sits inside the
  " load-more margin and fetches on every single deletion.
  let wins = win_findbuf(a:bufnr)
  let lnums = map(copy(wins), {_, w -> getcurpos(w)[1]})
  let envelopes = filter(copy(getbufvar(a:bufnr, 'himalaya_envelopes', [])), '!has_key(drop, v:val.id)')
  call setbufvar(a:bufnr, 'himalaya_envelopes', envelopes)
  " The list just got shorter, so whatever the last load-more measured about
  " where the mailbox sits under it no longer holds.
  call setbufvar(a:bufnr, 'himalaya_load_shift', 0)
  call s:draw(a:bufnr)
  for i in range(len(wins))
    call win_execute(wins[i], printf('call cursor(%d, 1)', lnums[i]))
    call win_execute(wins[i], 'call s:clamp_cursor()')
    " The cursor may well have landed near the bottom (the row it was on is
    " gone), where the load-more just cancelled is the one that would have
    " filled the rest in.
    call win_execute(wins[i], 'call goda_himalaya#envelope#maybe_load_more()')
  endfor
endfunction

" Re-runs {bufnr}'s own last search (see goda_himalaya#search#submit(),
" which stashes b:himalaya_search_query there for exactly this) in the
" background, same as submit() itself does, so that fetching new mail or
" refreshing a search-results view refreshes that same search instead of
" abandoning it for the plain mailbox listing.
function! s:refresh_search(bufnr) abort
  call goda_himalaya#envelope#start_search(a:bufnr,
        \ getbufvar(a:bufnr, 'himalaya_search_query', ''))
endfunction

" Starts a background search of {bufnr}'s own account/mailbox for {query}
" (himalaya's own query language) whose results replace {bufnr}'s rows
" when they land (goda_himalaya#envelope#show_results_bufnr()), superseding
" any list request in flight; the rows already drawn stay meanwhile, with
" the header saying a search is running. For goda-himalaya-search's own
" submit(), and for re-running the search a results view came from.
" Returns false (with a message) when it could not even be started.
function! goda_himalaya#envelope#start_search(bufnr, query) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  " For s:refresh_search() to re-run this exact query later.
  call setbufvar(a:bufnr, 'himalaya_search_query', a:query)
  let request_id = s:begin_list_request(a:bufnr, 'searching...')
  let token = #{bufnr: a:bufnr, requestId: request_id}
  if !goda_himalaya#search_async('goda_himalaya#search#_result_loaded', token, account, mailbox, a:query)
    echomsg 'himalaya: could not start the search'
    call s:end_list_request(a:bufnr)
    return v:false
  endif
  return v:true
endfunction

" Whether the answer to search {token} (see start_search()) is still
" wanted -- for goda_himalaya#search#_result_loaded().
function! goda_himalaya#envelope#search_current(token) abort
  return s:current_request(a:token.bufnr, a:token.requestId)
endfunction

" Ends the header status of the search {token} belongs to, which failed.
function! goda_himalaya#envelope#search_failed(token) abort
  if goda_himalaya#envelope#search_current(a:token)
    call s:end_list_request(a:token.bufnr)
  endif
endfunction

" Replaces this goda-himalaya-envelope buffer's own list with {envelopes}
" outright (one page, nothing more to load) and re-renders, cursor on the
" first row -- for pushing search results into the buffer they are for.
" See show_results_bufnr() for one that is not current.
" No-op outside a goda-himalaya-envelope buffer.
function! goda_himalaya#envelope#show_results(envelopes) abort
  if &filetype !=# 'goda-himalaya-envelope'
    return
  endif
  call goda_himalaya#envelope#show_results_bufnr(bufnr('%'), a:envelopes)
endfunction

" goda_himalaya#envelope#show_results() for {bufnr}, which needs neither to
" be current nor to be in a window: every window that does show it has its
" cursor put on the first row. No-op if {bufnr} is no longer a real
" buffer.
function! goda_himalaya#envelope#show_results_bufnr(bufnr, envelopes) abort
  if !bufexists(a:bufnr)
    return
  endif
  call goda_himalaya#envelope#invalidate_inflight(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_has_more', v:false)
  " So goda_himalaya#envelope#open() knows to throw these rows away and
  " start over, rather than mistake them for a prefix of the mailbox, the
  " next time it runs (e.g. coming back to this same buffer later through
  " the account picker) -- without this, b:himalaya_has_more above would
  " stay stuck false forever, this buffer's own load more never working
  " again even long after the search is gone.
  call setbufvar(a:bufnr, 'himalaya_search_active', v:true)
  call setbufvar(a:bufnr, 'himalaya_loaded', v:true)
  call setbufvar(a:bufnr, 'himalaya_envelopes', a:envelopes)
  call s:draw(a:bufnr)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, printf('call cursor(%d, 1)', s:first_lnum()))
  endfor
endfunction

" Starts (in the background, see goda_himalaya#list_more(); Vim does not
" block while it runs) a fetch of the next not-yet-loaded page once the
" cursor comes within goda_himalaya#config()'s envelope_prefetch_margin (default 5)
" lines of the end of what is loaded, saying "loading more..." in the
" header meanwhile. No-op if there is no more, any list request is already
" underway (a refresh landing would make this one's window meaningless),
" the last load-more failed too recently to try again (s:hold_load_more()),
" or this is not a goda-himalaya-envelope buffer. Meant to be called on
" CursorMoved (see ftplugin/goda-himalaya-envelope.vim); this is buffer
" behaviour, not a keymap. See goda_himalaya#envelope#_more_loaded() for
" what happens once the fetch this starts comes back.
function! goda_himalaya#envelope#maybe_load_more() abort
  if &filetype !=# 'goda-himalaya-envelope' || !get(b:, 'himalaya_has_more', v:false)
        \ || !get(b:, 'himalaya_loaded', v:false)
        \ || s:list_request_running(bufnr('%'))
        \ || s:load_more_held(bufnr('%'))
    return
  endif
  if line('$') - line('.') > goda_himalaya#option('envelope_prefetch_margin')
    return
  endif
  let bufnr = bufnr('%')
  let request_id = s:begin_list_request(bufnr, 'loading more...')
  let b:himalaya_loading_more = v:true
  let aim = max([0, len(b:himalaya_envelopes) + get(b:, 'himalaya_load_shift', 0)])
  let [page, q] = s:overlap_window(aim, max([get(b:, 'himalaya_page_size', 0), 1]))
  let token = #{bufnr: bufnr, requestId: request_id, page: page, size: q}
  if !goda_himalaya#list_more('goda_himalaya#envelope#_more_loaded', token,
        \ b:himalaya_account, b:himalaya_mailbox, page, q)
    let b:himalaya_loading_more = v:false
    call s:end_list_request(bufnr)
  endif
endfunction

" Starts warming the Go side's own message-body cache (see
" goda_himalaya#prefetch_read(), cache.go's own bodyCache), in the
" background, for every envelope within goda_himalaya#config()'s read_prefetch_radius
" (default 3) lines of the cursor not already warmed over this buffer's
" own lifetime (b:himalaya_prefetched) -- so that e.g. goda-himalaya-preview
" opening on one of them finds it already fetched rather than paying
" for the round trip right then. 0 (or less) disables this outright.
" Meant to be called on CursorMoved (see ftplugin/goda-himalaya-envelope.vim),
" same as maybe_load_more() above; this is buffer behaviour, not a
" keymap. Cheap and safe to call unconditionally: b:himalaya_prefetched
" means a call whose whole window is already warmed sends nothing at
" all.
function! goda_himalaya#envelope#maybe_prefetch_body() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_envelopes')
    return
  endif
  let radius = goda_himalaya#option('read_prefetch_radius')
  if radius <= 0
    return
  endif
  let b:himalaya_prefetched = get(b:, 'himalaya_prefetched', {})
  let bufnr = bufnr('%')
  let items = []
  for lnum in range(max([s:first_lnum(), line('.') - radius]), min([line('$'), line('.') + radius]))
    let envelope = get(b:himalaya_envelopes, s:idx(lnum), {})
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

" Warms the message-body cache for mail that just arrived in {bufnr}
" ({arrived}, newest first), which no CursorMoved would otherwise warm:
" Vim fires none for a cursor that new rows above it moved, and the
" arrivals are rarely within read_prefetch_radius of it anyway. First
" around every window's cursor, as goda_himalaya#envelope#
" maybe_prefetch_body() does on CursorMoved; then the newest
" 2 * read_prefetch_radius + 1 arrivals themselves, the likeliest to be
" read next. Nothing once read_prefetch_radius is 0 or below.
function! s:prefetch_arrivals(bufnr, arrived) abort
  let radius = goda_himalaya#option('read_prefetch_radius')
  if radius <= 0
    return
  endif
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call goda_himalaya#envelope#maybe_prefetch_body()')
  endfor
  let prefetched = getbufvar(a:bufnr, 'himalaya_prefetched', {})
  call setbufvar(a:bufnr, 'himalaya_prefetched', prefetched)
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let items = []
  for envelope in a:arrived[: 2 * radius]
    let key = s:staged_key(a:bufnr, envelope)
    if !has_key(prefetched, key)
      let prefetched[key] = v:true
      call add(items, #{account: account, mailbox: mailbox, id: envelope.id})
    endif
  endfor
  if !empty(items)
    call goda_himalaya#prefetch_read(items)
  endif
endfunction

" goda_himalaya#list_more()'s callback, called back (via goda.vim's own
" Notify mechanism, so asynchronously, on its own timer tick) once the
" fetch goda_himalaya#envelope#maybe_load_more() started finishes. {token}
" is exactly what that call passed: {bufnr, requestId, page, size}, the
" last two being the window s:overlap_window() chose. Discarded as
" stale (not applied) if {bufnr} is no longer a real buffer, or its
" b:himalaya_load_more_request_id has moved on (a later list request
" superseded this one) by the time this runs.
"
" Appends in place via appendbufline()/setbufvar(): this only ever adds
" rows after what is already there, which needs no window showing the
" buffer -- it works the same whether one is or not. When the window
" shares no row with this list, so cannot be shown to continue it, the
" whole list is refreshed instead (s:needs_refresh()).
"
" A fetch that failed adds nothing and holds the next load-more off for a
" while (s:hold_load_more()); one that answered lets it go again.
function! goda_himalaya#envelope#_more_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !s:current_request(bufnr, a:token.requestId)
    return
  endif
  call s:end_list_request(bufnr)
  call setbufvar(bufnr, 'himalaya_loading_more', v:false)
  if !empty(get(a:result, 'error', ''))
    " Held off for a while rather than asked for again on the cursor's
    " next move, and said once for as long as it stays the same error.
    if s:hold_load_more(bufnr, a:result.error)
      echomsg 'himalaya: load more failed: ' . a:result.error
    endif
    return
  endif
  call s:release_load_more(bufnr)
  let rows = a:result.envelopes
  let envelopes = getbufvar(bufnr, 'himalaya_envelopes')
  if empty(envelopes) && empty(rows)
    call setbufvar(bufnr, 'himalaya_has_more', v:false)
    return
  endif
  let pos = {}
  for i in range(len(envelopes))
    let pos[envelopes[i].id] = i
  endfor
  let idx = s:last_held(pos, rows)
  if idx < 0
    call setbufvar(bufnr, 'himalaya_load_shift', 0)
    call s:needs_refresh(bufnr, 'the list no longer lines up with the mailbox')
    return
  endif
  call setbufvar(bufnr, 'himalaya_load_shift',
        \ (a:token.page - 1) * a:token.size + idx - pos[rows[idx].id])
  let added = rows[idx + 1 :]
  call extend(envelopes, added)
  call setbufvar(bufnr, 'himalaya_envelopes', envelopes)
  if len(rows) < a:token.size
    call setbufvar(bufnr, 'himalaya_has_more', v:false)
  endif
  if empty(added)
    return
  endif
  call setbufvar(bufnr, '&modifiable', 1)
  call appendbufline(bufnr, '$', map(copy(added), {_, e -> s:render_line(bufnr, e)}))
  call setbufvar(bufnr, '&modifiable', 0)
  call setbufvar(bufnr, '&modified', 0)
  for winid in win_findbuf(bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
  endfor
  call s:fire_envelopes_listed(bufnr)
endfunction

" Says {why} and refreshes {bufnr}'s whole list: it and the mailbox have
" drifted too far apart for a load-more to bridge.
function! s:needs_refresh(bufnr, why) abort
  echomsg 'himalaya: ' . a:why . '; refreshing'
  call s:refresh_all(a:bufnr, v:false)
endfunction

" Fires `User GodaHimalaya:EnvelopesListed` in {bufnr}'s own context, via
" win_execute() against every window currently showing it (there may be
" none, one, or several): this list is often drawn without being the
" current buffer, so a plain `doautocmd` would fire against whatever
" buffer happens to be current instead -- and its listeners (expected to
" read b:himalaya_account and friends) would read the wrong buffer's
" state entirely.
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
" buffer's own b:himalaya_envelopes -- a plain wrapper (no arguments,
" reading b: directly) so it can be called via win_execute() for a buffer
" that is not current.
function! s:highlight_flags() abort
  call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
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
    let lines = getbufvar(a:bufnr, 'himalaya_loaded', v:false) ? ['(no messages)'] : []
  endif
  call setbufvar(a:bufnr, 'himalaya_header_tag', s:tag(a:bufnr))
  call goda_himalaya#header#replace(a:bufnr, lines)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
  endfor
  " A plain `User` autocmd, not a bespoke pub/sub: a listener reads this
  " buffer's own state (b:himalaya_account/_mailbox/_envelopes) rather than
  " being handed a payload.
  call s:fire_envelopes_listed(a:bufnr)
endfunction

" s:draw() of the current buffer.
function! s:render_all() abort
  call s:draw(bufnr('%'))
endfunction

" Replaces {bufnr}'s rows with {envelopes} and redraws it, every window
" showing it keeping its cursor on the envelope it was on, at the same
" place on screen (goda_himalaya#keep_screen_row()) -- read from each
" window before the swap, since the rows the cursors' line numbers index
" change with it.
function! s:replace_rows(bufnr, envelopes) abort
  let wins = win_findbuf(a:bufnr)
  let ids = map(copy(wins), {_, w -> s:id_at(a:bufnr, getcurpos(w)[1])})
  let rows = map(copy(wins), {_, w -> getcurpos(w)[1] - getwininfo(w)[0].topline})
  call setbufvar(a:bufnr, 'himalaya_envelopes', a:envelopes)
  call s:draw(a:bufnr)
  for i in range(len(wins))
    call win_execute(wins[i], 'call s:restore_cursor(' . string(ids[i]) . ')')
    call win_execute(wins[i], 'call goda_himalaya#keep_screen_row(' . rows[i] . ')')
  endfor
endfunction

" Puts {rows} above {bufnr}'s own rows, inserting their lines rather than
" redrawing the buffer: Vim then moves every window's cursor, marks and
" Visual selection down with the lines they were on, so nothing the user
" had their cursor on or had selected shifts under them, which matters
" most when this runs on its own (goda_himalaya#auto). Every window
" showing the list then scrolls up as far as its cursor allows
" (goda_himalaya#show_newest()), so what arrived is in view.
function! s:prepend_rows(bufnr, rows) abort
  let at = goda_himalaya#header#lines()
  call setbufvar(a:bufnr, 'himalaya_envelopes',
        \ a:rows + getbufvar(a:bufnr, 'himalaya_envelopes', []))
  let modifiable = getbufvar(a:bufnr, '&modifiable')
  call setbufvar(a:bufnr, '&modifiable', 1)
  call appendbufline(a:bufnr, at, map(copy(a:rows), {_, e -> s:render_line(a:bufnr, e)}))
  call setbufvar(a:bufnr, '&modifiable', modifiable)
  call setbufvar(a:bufnr, '&modified', 0)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:highlight_flags()')
    call win_execute(winid, 'call goda_himalaya#show_newest()')
  endfor
  call s:fire_envelopes_listed(a:bufnr)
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

" The id of the row {bufnr} draws on line {lnum}, or ''.
function! s:id_at(bufnr, lnum) abort
  let idx = s:idx(a:lnum)
  return idx < 0 ? '' : get(get(getbufvar(a:bufnr, 'himalaya_envelopes', []), idx, {}), 'id', '')
endfunction

" Puts the cursor back on the envelope {id} was on, or, if it is gone
" (e.g. moved/deleted from under it), the closest line still in range.
function! s:restore_cursor(id) abort
  if !empty(a:id)
    let idx = index(map(copy(b:himalaya_envelopes), 'v:val.id'), a:id)
    if idx >= 0
      call cursor(s:lnum(idx), 1)
      return
    endif
  endif
  call s:clamp_cursor()
endfunction

" Keeps the cursor off the header and inside the buffer.
function! s:clamp_cursor() abort
  call cursor(max([min([line('.'), line('$')]), min([s:first_lnum(), line('$')])]), 1)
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
" none (the cursor on the header, the buffer is empty, or outside this
" filetype).
function! goda_himalaya#envelope#current() abort
  if &filetype !=# 'goda-himalaya-envelope' || !exists('b:himalaya_envelopes')
    return {}
  endif
  let idx = s:idx(line('.'))
  return idx < 0 ? {} : get(b:himalaya_envelopes, idx, {})
endfunction

" Opens a read buffer for the envelope under the cursor, passing this
" buffer/row along as goda_himalaya#open()'s own {origin}: the read buffer
" shows the message as seen here once fetching it has marked it seen
" server-side (see goda_himalaya#read#reload()), and
" goda_himalaya#read#next()/prev() step to the neighboring envelope without
" coming back here. No-op if none.
function! goda_himalaya#envelope#open_current() abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  call goda_himalaya#open(b:himalaya_account, b:himalaya_mailbox, envelope.id,
        \ #{bufnr: bufnr('%'), idx: s:idx(line('.'))})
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
" just that one line (b:himalaya_envelopes holds the same Dict by
" reference, so this updates both at once). No-op if {idx} is out of
" range (e.g. the list changed in between) or nothing actually changes.
" Public (not s:) so goda_himalaya#read#flag() can call it too.
" mark_flags_by_id() is the one to use once the list may have changed
" since {idx} was read -- any time an answer comes back from the
" background.
function! goda_himalaya#envelope#mark_flags_locally(bufnr, idx, add_flags, remove_flags) abort
  if s:apply_flags(a:bufnr, a:idx, a:add_flags, a:remove_flags)
    call s:rehighlight_if_colored(a:bufnr, a:add_flags + a:remove_flags)
  endif
endfunction

" mark_flags_locally() for every row of {bufnr} whose id is in {ids},
" wherever those rows are by now -- for an operation whose answer comes
" back in the background, after the list may have grown, shrunk or been
" refreshed. Rows no longer in the list are simply skipped.
function! goda_himalaya#envelope#mark_flags_by_id(bufnr, ids, add_flags, remove_flags) abort
  if !bufexists(a:bufnr)
    return
  endif
  let want = {}
  for id in a:ids
    let want[id] = v:true
  endfor
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  let changed = v:false
  for i in range(len(envelopes))
    if has_key(want, envelopes[i].id)
      let changed = s:apply_flags(a:bufnr, i, a:add_flags, a:remove_flags) || changed
    endif
  endfor
  if changed
    call s:rehighlight_if_colored(a:bufnr, a:add_flags + a:remove_flags)
  endif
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

" goda_himalaya#envelope#mark_flags_locally()'s own single-flag case: most
" callers only ever add or remove exactly one at a time, so this spares
" them a 1-element List literal on both sides.
function! goda_himalaya#envelope#mark_flag_locally(bufnr, idx, iana, add) abort
  call goda_himalaya#envelope#mark_flags_locally(a:bufnr, a:idx,
        \ a:add ? [a:iana] : [], a:add ? [] : [a:iana])
endfunction

" goda_himalaya#envelope#mark_flag_locally()'s own "seen" case.
function! goda_himalaya#envelope#mark_seen_locally(bufnr, idx) abort
  call goda_himalaya#envelope#mark_flag_locally(a:bufnr, a:idx, 'seen', v:true)
endfunction

" Runs an operation on {bufnr}'s rows in the background, saying {label} in
" its header until it finishes. {Start}({Done}) starts it, returning whether
" it could; the operation calls {Done}({x}) when it finishes, which ends
" the header status and then calls {Then}({x}) -- unless {bufnr} is gone
" by then. This is what lets an action (from the action menu, say) return
" to the list at once, the list showing the change only when it is real.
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

" Adds ({add} true) or removes {iana} on {ids} of {bufnr} in the
" background, then shows the change on whichever of those rows are still
" in the list and un-stages them (when {unstage}). The list is left alone
" if it fails.
function! s:flag_ids(bufnr, ids, add, iana, unstage) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let bufnr = a:bufnr
  let ids = a:ids
  let add = a:add
  let iana = a:iana
  let unstage = a:unstage
  call s:run(a:bufnr, s:flag_label(a:add, a:iana),
        \ {Done -> goda_himalaya#flag_async(account, mailbox, add, [iana], ids, Done)},
        \ {ok -> ok ? s:flagged(bufnr, ids, add ? [iana] : [], add ? [] : [iana], unstage) : 0})
endfunction

function! s:flagged(bufnr, ids, add_flags, remove_flags, unstage) abort
  if a:unstage
    call s:unstage_ids(a:bufnr, a:ids)
  endif
  call goda_himalaya#envelope#mark_flags_by_id(a:bufnr, a:ids, a:add_flags, a:remove_flags)
endfunction

" Toggles flag {iana} ('seen'|'flagged'|'answered'|'draft') on the
" envelope under the cursor, in the background; the row changes once the
" server has made the change. No-op if none.
function! goda_himalaya#envelope#toggle_flag_current(iana) abort
  let envelope = goda_himalaya#envelope#current()
  if empty(envelope)
    return
  endif
  call s:flag_ids(bufnr('%'), [envelope.id], index(envelope.flags, a:iana) < 0, a:iana, v:false)
endfunction

" Adds ({add} true) or removes flag {iana} on the staged set if it is
" non-empty, else on the envelope under the cursor -- the same
" staged-set-first dispatch move()/delete() use. Explicit rather than a
" toggle: a staged set's rows may each be in a different state, and the
" menu entry says which way it goes either way. No-op with neither.
function! goda_himalaya#envelope#mark(add, iana) abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#flag_staged(a:add, a:iana)
    return
  endif
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:flag_ids(bufnr('%'), [envelope.id], a:add, a:iana, v:false)
  endif
endfunction

" {line1}..{line2} (1-based buffer lines, inclusive, e.g. line("'<")/
" line("'>") for a visual selection)'s own envelope ids, in order,
" skipping the header and any line past the end of b:himalaya_envelopes
" (a stale selection outliving a refresh that shrank the list contributes
" nothing past it rather than erroring). An unset line("'<") (0, e.g. no
" visual selection has ever been made in this buffer) contributes
" nothing either: get()'s own List indexing would read a negative index
" as counting from the end, so those are skipped outright.
function! s:range_ids(line1, line2) abort
  let ids = []
  for lnum in range(max([a:line1, s:first_lnum()]), a:line2)
    let envelope = get(b:himalaya_envelopes, s:idx(lnum), {})
    if !empty(envelope)
      call add(ids, envelope.id)
    endif
  endfor
  return ids
endfunction

" goda_himalaya#envelope#toggle_flag_current()'s range equivalent, for a
" visual selection: adds ({add} true) or removes ({add} false) {iana}
" on every envelope in {line1}..{line2} with one background flag call,
" then shows the change on each. {add} is explicit here, unlike
" toggle_flag_current()'s own per-envelope inference from the cursor: a
" multi-row selection has no single "currently has it or not" of its own
" to toggle from. No-op if the range is empty.
function! goda_himalaya#envelope#flag_range(add, iana, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if !empty(ids)
    call s:flag_ids(bufnr('%'), ids, a:add, a:iana, v:false)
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
" line -- (bufnr, idx)-explicit, current-not-required, for
" goda_himalaya#read#stage()/unstage(), which reach a specific envelope in
" their own origin list without that buffer necessarily being current.
" No-op if {idx} is out of range (in particular {idx} < 0: the header,
" or an unset Vim mark -- line("'<")/line("'>") read as 0 before any
" visual selection has ever been made in this buffer -- which get()'s own
" List indexing would otherwise read as counting from the end).
function! goda_himalaya#envelope#stage_at(bufnr, idx, stage) abort
  if a:idx < 0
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
  call goda_himalaya#envelope#stage_at(bufnr('%'), s:idx(a:lnum), a:stage)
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

" Un-stages every row of {bufnr} whose id is in {ids}, redrawing just
" those -- what a staged-set action does once it has succeeded. Only
" those: whatever was staged while it ran stays staged.
function! s:unstage_ids(bufnr, ids) abort
  let staged = getbufvar(a:bufnr, 'himalaya_staged', {})
  if empty(staged)
    return
  endif
  let want = {}
  for id in a:ids
    let want[id] = v:true
  endfor
  let envelopes = getbufvar(a:bufnr, 'himalaya_envelopes', [])
  for i in range(len(envelopes))
    let key = s:staged_key(a:bufnr, envelopes[i])
    if has_key(want, envelopes[i].id) && has_key(staged, key)
      call remove(staged, key)
      call s:redraw_line(a:bufnr, i, envelopes[i])
    endif
  endfor
  call setbufvar(a:bufnr, 'himalaya_staged', staged)
endfunction

" Un-stages everything in this buffer and redraws so every '»' marker
" disappears, restoring the cursor onto the same envelope it was on.
" Called from goda-himalaya-account-picker's own s:open_and_close() when
" switching to a genuinely different mailbox (not on every BufLeave:
" merely opening a message to read must not drop staging that was never
" actually abandoned -- see |goda-himalaya-account-picker|). Also exposed
" directly to abandon a staging mistake without acting on it. No-op if
" nothing is staged.
function! goda_himalaya#envelope#clear_staged() abort
  if &filetype !=# 'goda-himalaya-envelope' || empty(get(b:, 'himalaya_staged', {}))
    return
  endif
  let b:himalaya_staged = {}
  call s:replace_rows(bufnr('%'), b:himalaya_envelopes)
endfunction

" This buffer's own currently staged envelopes' ids, from whichever of
" b:himalaya_envelopes still match b:himalaya_staged's own keys -- a
" staged envelope no longer among what is currently loaded (e.g. it
" already moved out some other way) contributes nothing, rather than
" erroring.
function! s:staged_ids() abort
  return map(goda_himalaya#envelope#staged_envelopes(), 'v:val.id')
endfunction

" goda_himalaya#envelope#toggle_flag_current()'s staged-set equivalent: one
" background flag call covering every currently staged envelope (see the
" file header); once it succeeds, those are un-staged and show the change.
" {add} is explicit, same reason as goda_himalaya#envelope#flag_range()'s
" own. No-op if nothing is staged.
function! goda_himalaya#envelope#flag_staged(add, iana) abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:flag_ids(bufnr('%'), ids, a:add, a:iana, v:true)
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

" Saves the attachments of every message in {ids} ({attachment_ids}, all
" of them when empty -- only meaningful for a single message) to {dir}
" (himalaya's own configured downloads-dir when empty), in the
" background, one request per message: {attachment_ids} is a
" single-message concept, so this cannot batch into one call the way
" flag()/move()/copy() do. Reports the combined total once all have
" finished; "0 attachment(s)" is not treated as an error (a message with
" none at all is not a failure). The messages that succeeded are
" un-staged when {unstage}.
function! s:download_ids(bufnr, ids, attachment_ids, dir, unstage) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let tally = #{left: len(a:ids), total: 0, ok: [], failed: 0}
  let bufnr = a:bufnr
  let dir = a:dir
  let attachment_ids = a:attachment_ids
  let unstage = a:unstage
  for id in a:ids
    call s:run(a:bufnr, 'downloading attachments...',
          \ {Done -> goda_himalaya#download_attachments_async(account, mailbox, id, attachment_ids, dir, Done)},
          \ {n -> s:downloaded(bufnr, tally, id, n, dir, unstage)})
  endfor
endfunction

function! s:downloaded(bufnr, tally, id, n, dir, unstage) abort
  let a:tally.left -= 1
  if a:n < 0
    let a:tally.failed += 1
  else
    let a:tally.total += a:n
    call add(a:tally.ok, a:id)
  endif
  if a:tally.left > 0
    return
  endif
  if a:unstage
    call s:unstage_ids(a:bufnr, a:tally.ok)
  endif
  echomsg printf('himalaya: saved %d attachment(s)%s%s%s', a:tally.total,
        \ len(a:tally.ok) + a:tally.failed > 1 ? printf(' from %d message(s)', len(a:tally.ok)) : '',
        \ empty(a:dir) ? '' : ' to ' . a:dir,
        \ a:tally.failed > 0 ? printf(' (%d failed)', a:tally.failed) : '')
endfunction

" Saves the envelope under the cursor's own attachments ({attachment_ids},
" all of them when empty) to {dir} (himalaya's own configured
" downloads-dir when empty; prompting for one, if wanted, is the caller's
" own job -- see goda_himalaya#envelope#move_current()'s {to} for the same
" split), in the background. No-op if none.
function! goda_himalaya#envelope#download_attachments_current(attachment_ids = [], dir = '') abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:download_ids(bufnr('%'), [envelope.id], a:attachment_ids, a:dir, v:false)
  endif
endfunction

" goda_himalaya#envelope#download_attachments_current()'s own interactive
" entry point: prompts for {dir} via input() (blank keeps himalaya's
" own configured downloads-dir) once, then downloads the staged set's
" own attachments if it is non-empty, else the envelope under the
" cursor's -- the same staged-set-first dispatch
" goda_himalaya#envelope#move()/mark() use. The prompt itself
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
" equivalent: every staged message's attachments, each un-staged once its
" own download succeeded. No-op if nothing is staged.
function! goda_himalaya#envelope#download_attachments_staged(dir) abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:download_ids(bufnr('%'), ids, [], a:dir, v:true)
  endif
endfunction

" Opens the text/html part of every message in {ids} in the system's own
" browser, fetching each in the background; the ones that had one are
" un-staged when {unstage}.
function! s:browse_ids(bufnr, ids, unstage) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let bufnr = a:bufnr
  let unstage = a:unstage
  for id in a:ids
    call s:run(a:bufnr, 'opening in the browser...',
          \ {Done -> goda_himalaya#open_in_browser_async(account, mailbox, id, Done)},
          \ {ok -> ok && unstage ? s:unstage_ids(bufnr, [id]) : 0})
  endfor
endfunction

" Opens the envelope under the cursor's own text/html part in the
" system's own browser (goda_himalaya#open_in_browser_async()). No-op if
" none.
function! goda_himalaya#envelope#open_in_browser_current() abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:browse_ids(bufnr('%'), [envelope.id], v:false)
  endif
endfunction

" goda_himalaya#envelope#open_in_browser_current()'s staged-set
" equivalent: one browser tab per staged message that actually has an
" HTML part; the rest (goda_himalaya#open_in_browser_async() says "this
" message has no HTML part" for each) stay staged. No-op if nothing is
" staged.
function! goda_himalaya#envelope#open_in_browser_staged() abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:browse_ids(bufnr('%'), ids, v:true)
  endif
endfunction

" Opens the staged set's own text/html parts in the browser if it is
" non-empty (open_in_browser_staged()), else the envelope under the
" cursor's (open_in_browser_current()) -- the same staged-set-first
" dispatch goda_himalaya#envelope#move()/mark() use.
function! goda_himalaya#envelope#open_in_browser() abort
  if !empty(goda_himalaya#envelope#staged_envelopes())
    call goda_himalaya#envelope#open_in_browser_staged()
  else
    call goda_himalaya#envelope#open_in_browser_current()
  endif
endfunction

" Moves {ids} of {bufnr} to mailbox {to} in the background, and drops
" their rows from the list once that has succeeded (s:remove_locally()):
" they are no longer in this mailbox, whether this list shows the mailbox
" itself or a search over it.
function! s:move_ids(bufnr, ids, to) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let bufnr = a:bufnr
  let ids = a:ids
  let to = a:to
  call s:run(a:bufnr, printf('moving to %s...', a:to),
        \ {Done -> goda_himalaya#move_async(account, mailbox, to, ids, Done)},
        \ {ok -> ok ? s:remove_locally(bufnr, ids) : 0})
endfunction

" Moves the envelope under the cursor (not this buffer/mailbox itself) to
" mailbox {to}, then drops its row from this list. No-op if none.
function! goda_himalaya#envelope#move_current(to) abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:move_ids(bufnr('%'), [envelope.id], a:to)
  endif
endfunction

" goda_himalaya#envelope#move_current()'s range equivalent -- see
" goda_himalaya#envelope#flag_range()'s own doc comment for {line1}/{line2}.
function! goda_himalaya#envelope#move_range(to, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if !empty(ids)
    call s:move_ids(bufnr('%'), ids, a:to)
  endif
endfunction

" goda_himalaya#envelope#move_current()'s staged-set equivalent. The moved
" rows leave the list, and with it the staged set.
function! goda_himalaya#envelope#move_staged(to) abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:move_ids(bufnr('%'), ids, a:to)
  endif
endfunction

" Moves {to} the staged set if it is non-empty, else the envelope
" under the cursor -- the same staged-set-first dispatch
" goda_himalaya#envelope#mark() uses. {to} itself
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

" Sets {ids} of {bufnr} to Apple Mail's own colored-flag {color} (see
" goda_himalaya#set_flag_color()) in the background, and shows it on
" those rows once it has succeeded, un-staging them when {unstage}.
function! s:color_ids(bufnr, ids, color, unstage) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
  let bufnr = a:bufnr
  let ids = a:ids
  let color = a:color
  let unstage = a:unstage
  call s:run(a:bufnr, printf('setting flag color %s...', a:color),
        \ {Done -> goda_himalaya#set_flag_color_async(account, mailbox, ids, color, Done)},
        \ {ok -> ok ? s:flagged(bufnr, ids, add_flags, remove_flags, unstage) : 0})
endfunction

" Sets the envelope under the cursor to Apple Mail's own colored-flag
" {color} (see goda_himalaya#set_flag_color()) in the background. No-op if
" none.
function! goda_himalaya#envelope#set_flag_color_current(color) abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:color_ids(bufnr('%'), [envelope.id], a:color, v:false)
  endif
endfunction

" goda_himalaya#envelope#set_flag_color_current()'s staged-set equivalent --
" see goda_himalaya#envelope#flag_staged()'s own doc comment.
function! goda_himalaya#envelope#set_flag_color_staged(color) abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:color_ids(bufnr('%'), ids, a:color, v:true)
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

" Copies {ids} of {bufnr} to {to} in the background. Nothing about {to}'s
" own rows is shown here, and the source rows' flags and presence never
" change from being copied, so all there is to show once it succeeds is
" the copied rows leaving the staged set (when {unstage}).
function! s:copy_ids(bufnr, ids, to, unstage) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let bufnr = a:bufnr
  let ids = a:ids
  let to = a:to
  let unstage = a:unstage
  call s:run(a:bufnr, printf('copying to %s...', a:to),
        \ {Done -> goda_himalaya#copy_async(account, mailbox, to, ids, Done)},
        \ {ok -> ok && unstage ? s:unstage_ids(bufnr, ids) : 0})
endfunction

" goda_himalaya#move()'s non-destructive equivalent, range version.
function! goda_himalaya#envelope#copy_range(to, line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if !empty(ids)
    call s:copy_ids(bufnr('%'), ids, a:to, v:false)
  endif
endfunction

" goda_himalaya#envelope#move_staged()'s non-destructive equivalent.
function! goda_himalaya#envelope#copy_staged(to) abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:copy_ids(bufnr('%'), ids, a:to, v:true)
  endif
endfunction

" Deletes {ids} of {bufnr} in the background, and drops their rows from
" the list once that has succeeded.
function! s:delete_ids(bufnr, ids) abort
  let account = getbufvar(a:bufnr, 'himalaya_account')
  let mailbox = getbufvar(a:bufnr, 'himalaya_mailbox')
  let bufnr = a:bufnr
  let ids = a:ids
  call s:run(a:bufnr, len(a:ids) > 1 ? printf('deleting %d messages...', len(a:ids)) : 'deleting...',
        \ {Done -> goda_himalaya#delete_async(account, mailbox, ids, Done)},
        \ {ok -> ok ? s:remove_locally(bufnr, ids) : 0})
endfunction

" Deletes the envelope under the cursor, then drops its row from this
" list. No-op if none.
function! goda_himalaya#envelope#delete_current() abort
  let envelope = goda_himalaya#envelope#current()
  if !empty(envelope)
    call s:delete_ids(bufnr('%'), [envelope.id])
  endif
endfunction

" goda_himalaya#envelope#delete_current()'s range equivalent.
function! goda_himalaya#envelope#delete_range(line1, line2) abort
  let ids = s:range_ids(a:line1, a:line2)
  if !empty(ids)
    call s:delete_ids(bufnr('%'), ids)
  endif
endfunction

" goda_himalaya#envelope#delete_current()'s staged-set equivalent.
function! goda_himalaya#envelope#delete_staged() abort
  let ids = s:staged_ids()
  if !empty(ids)
    call s:delete_ids(bufnr('%'), ids)
  endif
endfunction

" Confirms (input(), "y"/anything else) then deletes the staged set if
" non-empty, else the envelope under the cursor -- the same
" staged-set-first dispatch goda_himalaya#envelope#move()/mark() use.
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
" (account, mailbox, id) composite, the same shape goda_himalaya#bundle#'s
" own equivalent uses -- kept the same here too for the two to stay
" directly comparable, even though a single goda-himalaya-envelope buffer
" only ever has one (account, mailbox) of its own. {account}/{mailbox}
" come from {bufnr}'s own b:himalaya_account/_mailbox, NOT
" {envelope}'s: unlike goda-himalaya-bundle's own UnifiedEnvelope, a plain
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
" goda_himalaya#bundle#staged_envelopes().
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
" dispatch mark()/move()/delete() use. Used by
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
" fetch_new_mail()/refresh_all()/fulltext_index()/fulltext_status() covering
" the list-level actions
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
        \ #{label: 'Fetch new mail', Action: {-> goda_himalaya#envelope#fetch_new_mail()}},
        \ #{label: 'Refresh all', Action: {-> goda_himalaya#envelope#refresh_all()}},
        \ #{label: 'Index full-text', Action: {-> goda_himalaya#envelope#fulltext_index()}},
        \ #{label: 'Index status', Action: {-> goda_himalaya#envelope#fulltext_status()}},
        \ #{label: 'Reply', Action: {-> goda_himalaya#envelope#reply_current()}},
        \ #{label: 'Forward', Action: {-> goda_himalaya#envelope#forward_current()}},
        \ #{label: 'Mark seen', Action: {-> goda_himalaya#envelope#mark(v:true, 'seen')}},
        \ #{label: 'Mark unseen', Action: {-> goda_himalaya#envelope#mark(v:false, 'seen')}},
        \ #{label: 'Mark flagged', Action: {-> goda_himalaya#envelope#mark(v:true, 'flagged')}},
        \ #{label: 'Mark unflagged', Action: {-> goda_himalaya#envelope#mark(v:false, 'flagged')}},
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
  let who = goda_himalaya#correspondent(getbufvar(a:bufnr, 'himalaya_account'),
        \ getbufvar(a:bufnr, 'himalaya_mailbox'), a:envelope)
  return printf(fmt, staged, marks, a:envelope.date[:15], who, a:envelope.subject)
endfunction
