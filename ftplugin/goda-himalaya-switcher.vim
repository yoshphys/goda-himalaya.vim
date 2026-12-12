" Buffer options for the account/mailbox switcher window. Nothing to
" bind yourself: <CR>/q plus its own <C-o> are already handled by
" render() itself (goda_himalaya#picker#bind_keymaps() plus one extra
" mapping of its own).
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
