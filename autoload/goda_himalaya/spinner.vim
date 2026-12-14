" A shared " {frame} {label}" animated placeholder for a buffer's own
" content while something with no bound on how long it takes
" (goda_himalaya#mailbox_view_more()/goda_himalaya#search_async(), both uncached
" operations that can run minutes against a slow backend) is in
" flight -- goda_himalaya#spinner#start()/stop()/fail() replace the whole
" buffer this way (an open/reload/search); goda_himalaya#spinner#
" start_trailing()/stop_trailing() instead only ever append or remove
" one line at the end, for a load-more that must not disturb whatever
" is already shown above it. Every line this module ever writes starts
" with one space before anything else, frame glyph included: wherever
" the buffer's own cursor happens to land (column 1 for a full
" replacement, since that is also where the cursor already was for a
" load-more), it then sits on that leading space rather than directly
" on top of the frame glyph itself. The frames are cli-spinners' own
" "dots" pattern -- the same one fidget.nvim defaults to (lua/fidget/
" spinner/patterns.lua's own M.dots); vim-lese's own built-in theme
" instead defaults to a plain ASCII "- \ | /", set s:frames below to
" that if preferred.
"
" Not buffer-local: driven by one timer per bufnr (s:timers/
" s:trailing_timers), reaching into the buffer directly via
" set/getbufvar()/setbufline() rather than switching windows -- these
" need no window showing the buffer at all, so the animation (and the
" eventual replacement with real content) works the same whether one
" currently does or not.

let s:frames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏']
" How often the frame advances, in ms.
let s:interval = 100

let s:timers = {} " bufnr -> timer id
let s:trailing_timers = {} " bufnr -> timer id
let s:trailing_lines = {} " bufnr -> the 1-based line number it occupies

" The same glyph sequence start()/start_trailing() themselves animate
" with, {n} wrapped into it -- for a caller animating several
" independent lines of its own rather than the single fixed line (or
" trailing line) this module itself manages, e.g. goda-himalaya-account-picker's
" own per-account/custom_mailbox spinners (one glyph per still-loading
" row, each advancing independently of when any other one started).
function! goda_himalaya#spinner#glyph(n) abort
  return s:frames[a:n % len(s:frames)]
endfunction

" The same tick interval (ms) start()/start_trailing() themselves
" animate at, for a caller driving its own timer in step with them.
function! goda_himalaya#spinner#interval() abort
  return s:interval
endfunction

function! s:render(bufnr) abort
  let frame = s:frames[getbufvar(a:bufnr, 'himalaya_spinner_frame', 0)]
  let label = getbufvar(a:bufnr, 'himalaya_spinner_label', '')
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent! call deletebufline(a:bufnr, 1, '$')
  " The leading space, same reason goda_himalaya#spinner#start_trailing()'s
  " own line gets one: cursor(1, 1), wherever this buffer's own cursor
  " lands, would otherwise sit right on top of the frame glyph itself.
  call setbufline(a:bufnr, 1, ' ' . frame . ' ' . label)
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

function! s:tick(bufnr) abort
  if !bufexists(a:bufnr)
    " The buffer is gone (e.g. wiped); nothing left to animate into, and
    " nothing will ever call goda_himalaya#spinner#stop() for it now. Without
    " this, the timer would just keep re-firing, a no-op each time, for
    " as long as Vim itself runs.
    call goda_himalaya#spinner#stop(a:bufnr)
    return
  endif
  if !has_key(s:timers, a:bufnr)
    return
  endif
  call setbufvar(a:bufnr, 'himalaya_spinner_frame',
        \ (getbufvar(a:bufnr, 'himalaya_spinner_frame', 0) + 1) % len(s:frames))
  call s:render(a:bufnr)
endfunction

" Replaces {bufnr}'s own buffer content outright with an animated
" " {frame} {label}" line, restarting the animation from its first frame
" if one was already running. The caller's own eventual real
" (re-)render overwrites this the same way it would any other stale
" content; call goda_himalaya#spinner#stop() first only if something needs
" to run in between without the animation still ticking underneath it.
" Also stops a trailing animation (goda_himalaya#spinner#start_trailing())
" still running on the same buffer: a full replacement like this one is
" about to make its own remembered line number meaningless (the buffer
" is wiped down to one line right below), and nothing else guarantees a
" caller that goes straight from a trailing fetch to a full one (e.g. a
" reload superseding an in-flight load-more) ever stops it otherwise.
function! goda_himalaya#spinner#start(bufnr, label) abort
  call goda_himalaya#spinner#stop(a:bufnr)
  call goda_himalaya#spinner#stop_trailing(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_spinner_frame', 0)
  call setbufvar(a:bufnr, 'himalaya_spinner_label', a:label)
  call s:render(a:bufnr)
  let s:timers[a:bufnr] = timer_start(s:interval, {-> s:tick(a:bufnr)}, #{repeat: -1})
endfunction

" Stops {bufnr}'s own animation, if one is running. Does not touch its
" current text -- the caller replaces it with real content right after
" (or, on failure, its own error message).
function! goda_himalaya#spinner#stop(bufnr) abort
  if has_key(s:timers, a:bufnr)
    call timer_stop(s:timers[a:bufnr])
    call remove(s:timers, a:bufnr)
  endif
endfunction

" Stops {bufnr}'s own animation (if running) and replaces its content
" outright with a single " ({label}: {detail})" line -- for a failed
" fetch, in place of the real content that would otherwise have gone
" there.
function! goda_himalaya#spinner#fail(bufnr, label, detail) abort
  call goda_himalaya#spinner#stop(a:bufnr)
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent! call deletebufline(a:bufnr, 1, '$')
  call setbufline(a:bufnr, 1, printf(' (%s: %s)', a:label, a:detail))
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

function! s:render_trailing(bufnr) abort
  if !has_key(s:trailing_lines, a:bufnr)
    return
  endif
  let frame = s:frames[getbufvar(a:bufnr, 'himalaya_trailing_spinner_frame', 0)]
  let label = getbufvar(a:bufnr, 'himalaya_trailing_spinner_label', '')
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, s:trailing_lines[a:bufnr], ' ' . frame . ' ' . label)
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
endfunction

function! s:tick_trailing(bufnr) abort
  if !bufexists(a:bufnr)
    " See s:tick()'s own comment: without this, a wiped buffer leaves
    " this timer firing forever, a no-op each time.
    call goda_himalaya#spinner#stop_trailing(a:bufnr)
    return
  endif
  if !has_key(s:trailing_timers, a:bufnr)
    return
  endif
  call setbufvar(a:bufnr, 'himalaya_trailing_spinner_frame',
        \ (getbufvar(a:bufnr, 'himalaya_trailing_spinner_frame', 0) + 1) % len(s:frames))
  call s:render_trailing(a:bufnr)
endfunction

" Appends an animated " {frame} {label}" line right after {bufnr}'s own
" current last line, as a placeholder for more still loading, without
" touching anything already there -- unlike goda_himalaya#spinner#start(),
" which replaces the whole buffer. The leading space keeps the frame
" glyph itself from sitting under the cursor's own block: this is for
" a load-more, which starts with the cursor already at or near the
" last line, exactly where this then appears.
" goda_himalaya#spinner#stop_trailing() removes it again.
function! goda_himalaya#spinner#start_trailing(bufnr, label) abort
  call goda_himalaya#spinner#stop_trailing(a:bufnr)
  call setbufvar(a:bufnr, 'himalaya_trailing_spinner_frame', 0)
  call setbufvar(a:bufnr, 'himalaya_trailing_spinner_label', a:label)
  let s:trailing_lines[a:bufnr] = len(getbufline(a:bufnr, 1, '$')) + 1
  call setbufvar(a:bufnr, '&modifiable', 1)
  call appendbufline(a:bufnr, '$', ' ' . s:frames[0] . ' ' . a:label)
  call setbufvar(a:bufnr, '&modifiable', 0)
  call setbufvar(a:bufnr, '&modified', 0)
  let s:trailing_timers[a:bufnr] = timer_start(s:interval, {-> s:tick_trailing(a:bufnr)}, #{repeat: -1})
endfunction

" Stops {bufnr}'s own trailing animation (see goda_himalaya#spinner#
" start_trailing()), if one is running, and removes the line it
" occupied -- but only if that line still looks like this module's own
" (" {frame} {label}", a leading space then one of s:frames) rather than
" content something else already wrote there by the time this runs
" (e.g. a full re-render, see goda_himalaya#spinner#start()'s own call to
" this, landing between start_trailing() and a stop_trailing() some
" caller forgot): deleting on trust alone, by remembered line number
" only, risks deleting a real row instead. The caller's own real
" content (if any) goes where that line was, appended normally right
" after this returns.
function! goda_himalaya#spinner#stop_trailing(bufnr) abort
  if has_key(s:trailing_timers, a:bufnr)
    call timer_stop(s:trailing_timers[a:bufnr])
    call remove(s:trailing_timers, a:bufnr)
  endif
  if has_key(s:trailing_lines, a:bufnr)
    let lnum = remove(s:trailing_lines, a:bufnr)
    let line = get(getbufline(a:bufnr, lnum), 0, '')
    if line =~# '^ [' . join(s:frames, '') . ']\%(\s\|$\)'
      call setbufvar(a:bufnr, '&modifiable', 1)
      silent! call deletebufline(a:bufnr, lnum)
      call setbufvar(a:bufnr, '&modifiable', 0)
      call setbufvar(a:bufnr, '&modified', 0)
    endif
  endif
endfunction
