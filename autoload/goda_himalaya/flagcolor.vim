" A flag-color picker: lists Apple Mail's own 7 colored-flag names (see
" goda_himalaya#flag_color(), autoload/goda_himalaya.vim) and hands the selected
" one back via a callback -- goda_himalaya#set_flag_color() itself, and
" everything around it (which ids, reloading afterward, ...), is
" entirely the caller's own job; this buffer only ever picks a color
" name. Built on autoload/goda_himalaya/picker.vim's own "pick one line
" from a flat list" framework; see its own file header for what that
" does and does not cover, and autoload/goda_himalaya/move.vim's own file header for a
" worked example of wrapping one of these in a window.
"
" Unlike the move-target picker, there is nothing to fetch -- the 7 colors are a
" fixed, local list -- so this renders synchronously, no spinner
" involved.
"
" The list itself is not colored (plain text, like the move-target picker's own
" mailbox names): the point of this picker is picking a name, not a
" preview of it.

" The 7 colors, in a fixed display order -- not
" goda_himalaya#flag_color()'s own s:flag_colors Dictionary iteration order,
" which Vim does not guarantee (confirmed empirically, see
" autoload/goda_himalaya.vim's own goda_himalaya#accounts_registry() doc
" comment).
let s:colors = ['red', 'orange', 'yellow', 'green', 'blue', 'purple', 'gray']

" Renders the 7 colors into the current buffer (bufname goda-himalaya://flagcolor;
" bufhidden=wipe, see ftplugin/goda-himalaya-flag-picker.vim, so it starts over
" every time this is called into a fresh window). The cursor starts on the
" first one.
" goda_himalaya#flagcolor#select() calls {callback} (a func(color)) with
" the chosen one, back in {anchor} (default the previous window), then
" closes this one.
function! goda_himalaya#flagcolor#render(callback, anchor = 0) abort
  call goda_himalaya#picker#open('goda-himalaya://flagcolor',
        \ 'goda-himalaya-flag-picker', a:anchor, a:callback,
        \ 'goda_himalaya#flagcolor#select')
  call goda_himalaya#picker#render('Flag color', copy(s:colors), {c -> c})
  call goda_himalaya#popup#goto(0)
endfunction

" The color name under the cursor, or '' if none (e.g. the cursor is
" on the title line).
function! goda_himalaya#flagcolor#current() abort
  if &filetype !=# 'goda-himalaya-flag-picker'
    return ''
  endif
  let item = goda_himalaya#picker#current()
  return item is v:null ? '' : item
endfunction

" Closes this window, returns to its own anchor window, and calls its
" own callback there with the color name under the cursor. No-op if
" there is none under the cursor.
function! goda_himalaya#flagcolor#select() abort
  let color = goda_himalaya#flagcolor#current()
  if empty(color)
    return
  endif
  call goda_himalaya#picker#finish(color)
endfunction
