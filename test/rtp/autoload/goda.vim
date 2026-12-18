" A stand-in for goda.vim, for test/envelope_model.vim: every request the
" plugin makes goes to g:GodaFakeRequest(method, args) instead of a binary.
" Nothing here knows anything about mail; the model lives in the test.
function! goda#request(plugin, method, ...) abort
  return call(g:GodaFakeRequest, [a:method, a:000])
endfunction
function! goda#request_wait(...) abort
  return {}
endfunction
" A test that sets g:GodaFakeNotify(method, args) sees every notification.
function! goda#notify(plugin, method, ...) abort
  if exists('g:GodaFakeNotify')
    call call(g:GodaFakeNotify, [a:method, a:000])
  endif
endfunction
function! goda#is_running(...) abort
  return 1
endfunction
function! goda#outdated(...) abort
  return 0
endfunction
function! goda#register(...) abort
endfunction
function! goda#rebuild(...) abort
endfunction
function! goda#start(...) abort
  return []
endfunction
function! goda#stop(...) abort
endfunction
