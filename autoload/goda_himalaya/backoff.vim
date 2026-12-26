" Holding a load-more off for a while after it could not get anywhere.
"
" A list loads older mail when the cursor nears its last row, and the
" cursor of a short list is always near its last row: without a pause, a
" load-more that failed (the account's server is down) or could add
" nothing (only a source that failed has more to give) would be asked for
" again on every cursor movement, each one logging into every server the
" list reads from.
"
" There is no timer here. A list keeps the time before which it will not
" try again, and looks at the clock when something next asks for a
" load-more (autoload/goda_himalaya/bundle.vim's s:maybe_load_more(),
" goda_himalaya#envelope#maybe_load_more()): an idle list retries nothing.
" The wait starts at s:first_s seconds and doubles with every attempt in
" a row that got no further, up to s:max_s.

const s:first_s = 30
const s:max_s = 300

" What tells the time, or v:null for localtime() (see
" goda_himalaya#backoff#_set_clock()).
let s:Clock = v:null

" The time now, in seconds, as localtime() counts them.
function! goda_himalaya#backoff#now() abort
  return s:Clock is v:null ? localtime() : s:Clock()
endfunction

" Makes goda_himalaya#backoff#now() answer with {Clock}() instead of the
" real time, or with the real time again when {Clock} is v:null. Only for
" tests, which cannot wait out a pause.
function! goda_himalaya#backoff#_set_clock(Clock) abort
  let s:Clock = a:Clock
endfunction

" How long to wait, in seconds, after one more attempt got nowhere, when
" the wait before it was {delay} (0 or less for the first such attempt).
function! goda_himalaya#backoff#next(delay) abort
  return a:delay <= 0 ? s:first_s : min([s:max_s, a:delay * 2])
endfunction
