" Automatic fetching of new mail (goda_himalaya#config()'s
" auto_fetch_interval): what a fetch started by it does differently from
" one the user asked for with gR. It runs on its own, often, and usually
" while the user is doing something else, so it says nothing about what
" it finds; only an error is reported, and only when it differs from the
" last one reported for the same list (a network that is down would
" otherwise repeat the same error on every fetch).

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
