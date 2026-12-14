" Buffer options for the account/mailbox tree (goda_himalaya#account_picker#render()).
"
" <CR> (goda_himalaya#account_picker#select()) and q are bound by the plugin itself, from
" render() and before 'filetype' is set -- so an autocmd on this FileType runs
" afterwards and can override either of them. One autocmd can cover the whole
" family, since every picker filetype is named goda-himalaya-*-picker; see
" :help goda-himalaya-picker.
"
" goda_himalaya#account_picker#toggle_expand() (expand/collapse the entry under
" the cursor) is NOT bound: the flat pickers have no counterpart to it, so
" it is left to you like everything else past <CR>/q.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

call goda_himalaya#picker#ftplugin()
