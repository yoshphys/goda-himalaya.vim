" Buffer options for the flag-colour picker (goda_himalaya#flagcolor#render()).
"
" <CR> (goda_himalaya#flagcolor#select()) and q are bound by the plugin itself, from
" render() and before 'filetype' is set -- so an autocmd on this FileType runs
" afterwards and can override either of them. One autocmd can cover the whole
" family, since every picker filetype is named goda-himalaya-*-picker; see
" :help goda-himalaya-picker.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

call goda_himalaya#picker#ftplugin()
