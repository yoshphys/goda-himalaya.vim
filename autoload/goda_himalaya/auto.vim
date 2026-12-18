" Automatic fetching of new mail (goda_himalaya#config()'s
" auto_fetch_interval).
"
" A heartbeat timer looks every s:heartbeat_ms at the envelope and bundle
" lists shown in the current tab page, and starts a fetch of new mail
" (goda_himalaya#envelope#fetch_new_mail_for() /
" goda_himalaya#bundle#fetch_new_mail_for() with #{auto: v:true}) for the
" one whose last fetch is the oldest, once that is at least the interval
" ago. Hence:
"
"   - At most one automatic fetch runs at a time, across every list:
"     each one logs into the server through its own himalaya process,
"     and several lists showing at once would otherwise all start
"     together on the same tick.
"   - A list nobody can see is not fetched for. Once it is shown again
"     its fetch is due at the next heartbeat, if the interval has
"     passed by then, so coming back to a list (or waking from sleep)
"     catches up within one heartbeat.
"   - "Last fetch" is b:himalaya_fetched_at, which every fetch of new
"     mail and every refresh stamps when it starts -- gR, <C-l> and
"     opening the list included, load-more not -- so a list the user has
"     just refreshed is not fetched again right away. A failed fetch
"     counts too: the next attempt waits for the interval like any other.
"   - Nothing is started while the user is busy: outside Normal mode, in
"     the command-line window, or while the list itself has anything
"     running (goda_himalaya#header#busy(): a fetch, a load-more, a move).
"     A search-results view is never fetched for. An answer that would
"     redraw the whole list (a bundle's, or a fallback to refreshing)
"     and lands while the user is busy in that list is put off to the
"     next heartbeat rather than applied under them.
"   - A fetch that never answers does not stop the automatic fetch for
"     good. The Go side kills its himalaya process after
"     s:timeout_s and answers with an error; should even that answer
"     never come, the heartbeat gives up on the fetch after
"     s:watchdog_s, discarding it (its answer is dropped if it comes
"     after all) and reporting it once.
"   - The heartbeat never starts the Go binary: while it is not running
"     (e.g. before any request, or after it crashed) a tick does nothing.
"     It stops itself once the interval is 0 or no list buffer is left,
"     and goda_himalaya#auto#ensure() starts it again.
"
" What an automatic fetch does differently from one the user asked for
" with gR: it runs on its own, often, and usually while the user is doing
" something else, so it says nothing about what it finds; only an error
" is reported, and only when it differs from the last one reported for
" the same list (a network that is down would otherwise repeat the same
" error on every fetch).

const s:heartbeat_ms = 10000

" How long an automatic fetch may take on the Go side (seconds).
const s:timeout_s = 120

" How long the heartbeat waits for an automatic fetch to answer before
" giving up on it (seconds): longer than s:timeout_s, so that the Go
" side's own timeout normally answers first.
const s:watchdog_s = s:timeout_s + 30

const s:list_filetypes = ['goda-himalaya-envelope', 'goda-himalaya-bundle']

let s:timer = -1

" The automatic fetch running, as {bufnr, started, request} (when it
" started, and its list request's id), or {} when none is.
let s:running = {}

" goda_himalaya#auto#timeout(): how long, in seconds, an automatic fetch
" may run on the Go side before it is cut short with an error.
function! goda_himalaya#auto#timeout() abort
  return s:timeout_s
endfunction

" Starts the heartbeat if goda_himalaya#config()'s auto_fetch_interval
" asks for one and it is not running yet, or stops it when the interval
" is 0. Called whenever a list is opened and whenever the configuration
" changes; cheap enough to call any time.
function! goda_himalaya#auto#ensure() abort
  if goda_himalaya#auto_fetch_interval() <= 0
    call s:stop()
    return
  endif
  if s:timer < 0
    let s:timer = timer_start(s:heartbeat_ms, {-> s:tick()}, #{repeat: -1})
  endif
endfunction

function! s:stop() abort
  if s:timer >= 0
    call timer_stop(s:timer)
    let s:timer = -1
  endif
endfunction

" Whether the heartbeat is running.
function! goda_himalaya#auto#running() abort
  return s:timer >= 0
endfunction

" Stamps {bufnr} as fetched for now (see the file header).
function! goda_himalaya#auto#stamp(bufnr) abort
  if bufexists(a:bufnr)
    call setbufvar(a:bufnr, 'himalaya_fetched_at', localtime())
  endif
endfunction

" The heartbeat's own callback. An error escaping a repeating timer's
" callback three times in a row would stop the timer for good, so none
" escapes: it is reported once and the heartbeat goes on.
function! s:tick() abort
  try
    call goda_himalaya#auto#_tick(localtime())
  catch
    call goda_himalaya#auto#report_error(bufnr('%'), 'himalaya: automatic fetch: ' . v:exception)
  endtry
endfunction

" Whether to look at what the user is doing (see
" goda_himalaya#auto#user_busy()); off only for tests, which run in Ex
" mode.
let s:check_user = v:true

function! goda_himalaya#auto#_set_check_user(on) abort
  let s:check_user = a:on
endfunction

" Whether the user is in the middle of something an automatic fetch must
" not start under, or (with {bufnr}) must not redraw {bufnr} under: outside
" Normal mode -- a Visual selection, above all, which a redraw would lose
" -- or in the command-line window. With {bufnr}, only when the current
" window shows it.
function! goda_himalaya#auto#user_busy(bufnr = -1) abort
  if !s:check_user || (a:bufnr >= 0 && winbufnr(0) != a:bufnr)
    return v:false
  endif
  return mode() !=# 'n' || getcmdwintype() !=# ''
endfunction

" Puts off an automatic fetch's answer for {bufnr} the user was busy
" under (goda_himalaya#auto#user_busy()): nothing is applied, and the
" next heartbeat fetches again.
function! goda_himalaya#auto#put_off(bufnr) abort
  if bufexists(a:bufnr)
    call setbufvar(a:bufnr, 'himalaya_fetched_at', 0)
  endif
endfunction

" One heartbeat at time {now} (seconds, as localtime()). Returns the buffer
" a fetch was started for, or -1.
function! goda_himalaya#auto#_tick(now) abort
  let interval = goda_himalaya#auto_fetch_interval()
  if interval <= 0 || !s:any_list_buffer()
    call s:stop()
    return -1
  endif
  if !exists('*goda#is_running') || !goda#is_running('himalaya')
    return -1
  endif
  if !empty(s:running)
    if bufexists(s:running.bufnr) && goda_himalaya#header#busy(s:running.bufnr)
      if a:now - s:running.started < s:watchdog_s
        return -1
      endif
      call s:give_up(s:running)
      let s:running = {}
      return -1
    endif
    let s:running = {}
  endif
  if goda_himalaya#auto#user_busy()
    return -1
  endif
  let bufnr = s:due(a:now, interval)
  if bufnr < 0
    return -1
  endif
  let kind = s:kind(bufnr)
  call call('goda_himalaya#' . kind . '#fetch_new_mail_for', [bufnr, #{auto: v:true}])
  let s:running = #{bufnr: bufnr, started: a:now,
        \ request: call('goda_himalaya#' . kind . '#request_id', [bufnr])}
  return bufnr
endfunction

" "envelope" or "bundle", for {bufnr}'s own autoload functions.
function! s:kind(bufnr) abort
  return getbufvar(a:bufnr, '&filetype') ==# 'goda-himalaya-envelope' ? 'envelope' : 'bundle'
endfunction

" Gives up on {running}, an automatic fetch that has not answered within
" s:watchdog_s: discards its list request, unless something else (gR, a
" refresh) has superseded it since and is what is running now.
function! s:give_up(running) abort
  let kind = s:kind(a:running.bufnr)
  if call('goda_himalaya#' . kind . '#request_id', [a:running.bufnr]) != a:running.request
    return
  endif
  call call('goda_himalaya#' . kind . '#invalidate_inflight', [a:running.bufnr])
  call goda_himalaya#auto#report_error(a:running.bufnr,
        \ printf('himalaya: checking mail got no answer within %ds; gave up', s:watchdog_s))
endfunction

" The list shown in the current tab page whose automatic fetch is due at
" {now} (the one fetched longest ago, when several are), or -1.
function! s:due(now, interval) abort
  let best = -1
  let best_at = 0
  for bufnr in uniq(sort(tabpagebuflist()))
    if index(s:list_filetypes, getbufvar(bufnr, '&filetype')) < 0
          \ || getbufvar(bufnr, 'himalaya_search_active', v:false)
          \ || goda_himalaya#header#busy(bufnr)
      continue
    endif
    let at = getbufvar(bufnr, 'himalaya_fetched_at', 0)
    if a:now - at < a:interval
      continue
    endif
    if best < 0 || at < best_at
      let best = bufnr
      let best_at = at
    endif
  endfor
  return best
endfunction

" Whether any envelope or bundle list buffer exists at all.
function! s:any_list_buffer() abort
  for info in getbufinfo()
    if index(s:list_filetypes, getbufvar(info.bufnr, '&filetype')) >= 0
      return v:true
    endif
  endfor
  return v:false
endfunction

" Reports {msg}, an error an automatic fetch for {bufnr} ran into, unless
" it is the one reported last for {bufnr}.
function! goda_himalaya#auto#report_error(bufnr, msg) abort
  if !bufexists(a:bufnr) || getbufvar(a:bufnr, 'himalaya_auto_error', '') ==# a:msg
    return
  endif
  call setbufvar(a:bufnr, 'himalaya_auto_error', a:msg)
  echomsg a:msg
endfunction

" Records that an automatic fetch for {bufnr} succeeded, so that the
" next error it runs into is reported again even if it is the same one.
function! goda_himalaya#auto#succeeded(bufnr) abort
  if bufexists(a:bufnr)
    call setbufvar(a:bufnr, 'himalaya_auto_error', '')
  endif
endfunction
