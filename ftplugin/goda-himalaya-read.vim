" Buffer options for the message-read buffer. No keymaps here: bind
" goda_himalaya#read#*()/goda_himalaya#open() yourself.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=hide
setlocal noswapfile
setlocal nomodifiable
setlocal wrap linebreak

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable< wrap< linebreak<'
