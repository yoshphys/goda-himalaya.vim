" Buffer options for the mailbox-move target picker window. Nothing to
" bind yourself: <CR>/q are already handled by
" goda_himalaya#picker#bind_keymaps() (called from render() itself).
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=wipe
setlocal noswapfile
setlocal nomodifiable
setlocal nowrap
setlocal nonumber norelativenumber
setlocal cursorline

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable<'
      \ . ' wrap< number< relativenumber< cursorline<'
