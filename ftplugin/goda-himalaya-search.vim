" Buffer options for the search query-builder form (see autoload/
" himalaya/search.vim). A directly-editable buffer, but buftype=nofile
" (not left at its default): its own bufname (goda-himalaya://search) is
" not a real path, so :w/:wa always fail on it (E212) and a plain :qa
" with it still modified fails too (E162) -- nofile is this plugin's
" own usual way of saying "there is nothing here :w could ever mean"
" (see ftplugin/goda-himalaya-envelope.vim/goda-himalaya-mailbox.vim), same as
" this form's own q mapping already uses :close! rather than :close
" for the equivalent reason (the user's own config binds "q" the same way).
" No keymaps here otherwise: bind goda_himalaya#search#submit() yourself.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=wipe
setlocal noswapfile

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile<'
