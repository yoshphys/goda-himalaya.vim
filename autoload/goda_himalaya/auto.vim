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
"     A search-results view is never fetched for.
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

const s:list_filetypes = ['goda-himalaya-envelope', 'goda-himalaya-bundle']

let s:timer = -1

" The automatic fetch running, as {bufnr}, or {} when none is.
let s:running = {}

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
    call goda_himalaya#auto#_tick(localtime(), v:true)
  catch
    call goda_himalaya#auto#report_error(bufnr('%'), 'himalaya: automatic fetch: ' . v:exception)
  endtry
endfunction

" One heartbeat at time {now} (seconds, as localtime()). {check_user}
" false skips the checks on what the user is doing (for tests, which run
" in Ex mode). Returns the buffer a fetch was started for, or -1.
function! goda_himalaya#auto#_tick(now, check_user = v:true) abort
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
      return -1
    endif
    let s:running = {}
  endif
  if a:check_user && (mode() !=# 'n' || getcmdwintype() !=# '')
    return -1
  endif
  let bufnr = s:due(a:now, interval)
  if bufnr < 0
    return -1
  endif
  let s:running = #{bufnr: bufnr}
  if getbufvar(bufnr, '&filetype') ==# 'goda-himalaya-envelope'
    call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
  else
    call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  endif
  return bufnr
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
