function! s:nop(...) abort
  return 0
endfunction
function! goda#configured#new(name, opts = {}) abort
  return #{register: function('s:nop'), start: function('s:nop'),
        \  build: function('s:nop'), binary: function('s:nop'),
        \  config_dir: function('s:nop')}
endfunction
