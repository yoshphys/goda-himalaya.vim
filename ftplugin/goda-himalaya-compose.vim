" Buffer options for the draft/compose buffer. A normal, directly-editable
" buffer (buftype left at its default): no keymaps here, bind
" goda_himalaya#draft#send() yourself.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal bufhidden=wipe
setlocal noswapfile

let b:undo_ftplugin = 'setlocal bufhidden< swapfile<'
