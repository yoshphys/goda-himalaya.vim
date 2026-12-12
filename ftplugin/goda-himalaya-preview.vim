" Buffer options for the list-view preview pane (see
" autoload/goda_himalaya/preview.vim). No keymaps here: bind
" goda_himalaya#preview#*() yourself.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=wipe
setlocal noswapfile
setlocal nomodifiable
setlocal wrap linebreak
setlocal nonumber norelativenumber

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable< wrap< linebreak<'
      \ . ' number< relativenumber<'
