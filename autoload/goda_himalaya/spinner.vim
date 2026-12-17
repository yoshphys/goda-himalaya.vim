" The spinner animation shared by everything that shows background work:
" its frames and pace. The frames are cli-spinners' own "dots" pattern --
" the same one fidget.nvim defaults to (lua/fidget/spinner/patterns.lua's
" own M.dots); set s:frames below to a plain ASCII "- \ | /" if preferred.
" Callers drive their own timers; this module draws nothing itself.

let s:frames = ['⠋', '⠙', '⠹', '⠸', '⠼', '⠴', '⠦', '⠧', '⠇', '⠏']
" How often the frame advances, in ms.
let s:interval = 100

" Frame {n} of the animation, {n} wrapped into it -- for the buffer
" header's status (autoload/goda_himalaya/header.vim) and for
" goda-himalaya-account-picker's own per-account/custom_mailbox spinners
" (one glyph per still-loading row, each advancing independently of when
" any other one started).
function! goda_himalaya#spinner#glyph(n) abort
  return s:frames[a:n % len(s:frames)]
endfunction

" How often (ms) a caller's own timer should advance the frame.
function! goda_himalaya#spinner#interval() abort
  return s:interval
endfunction
