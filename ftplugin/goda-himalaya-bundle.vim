" Buffer options for a bundle buffer. No keymaps here: bind
" goda_himalaya#bundle#*() yourself.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=hide
setlocal noswapfile
setlocal nomodifiable
setlocal nowrap
setlocal nonumber norelativenumber
setlocal cursorline
" See ftplugin/goda-himalaya-envelope.vim's own comment.
setlocal undolevels=-1

" See ftplugin/goda-himalaya-envelope.vim's own comment on its identical
" augroup.
augroup himalaya_bundle_flags
  autocmd BufWinEnter,WinEnter <buffer> call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
  autocmd BufWinLeave <buffer> call goda_himalaya#flag_color_clear()
augroup END

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable<'
      \ . ' wrap< number< relativenumber< cursorline< undolevels<'
      \ . ' | autocmd! himalaya_bundle_flags * <buffer>'
