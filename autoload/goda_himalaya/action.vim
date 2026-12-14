" A generic "pick one line, see it close" action menu. Built on
" autoload/goda_himalaya/picker.vim's own "pick one line from a flat list"
" framework; see its own file header for what that does and does not
" cover. Unlike the account picker/move-target pickers (whose own items are
" account/mailbox NAMES the plugin itself resolves), this module has
" no opinion at all about which actions exist: {actions} (a list of
" {label, Action}/{label, Chain}) is entirely the caller's own
" responsibility -- see goda_himalaya#envelope#actions()/
" goda_himalaya#mailbox#actions()/goda_himalaya#read#actions()/
" goda_himalaya#draft#actions() for this plugin's own, one per buffer kind.
"
" Each item is one of:
"   {label, Action}  a func() with no arguments. select() closes this
"                     window, returns to its own anchor window (same
"                     as the account and move-target pickers), THEN calls
"                     Action() there -- so an Action written the same
"                     way as any other "runs back in the anchor
"                     window" callback in this plugin (e.g.
"                     goda_himalaya#account_picker#open_mailbox()'s own) just
"                     works, and in particular needs no snapshot of
"                     its own: by the time it runs, the anchor
"                     window's cursor/staged set is exactly what it
"                     was when this menu was opened (nothing else
"                     could have touched it while this had focus).
"                     This is goda_himalaya#picker#finish()'s own ordinary
"                     close-return-callback, {Action} itself being the
"                     callback render() below registers.
"   {label, Chain}    a func(anchor) -- {anchor} being this menu's own
"                     w:himalaya_picker_anchor. select() does NOT
"                     close this window first; {Chain} takes over
"                     THIS SAME window instead (typically by calling
"                     another picker's own render(), e.g.
"                     goda_himalaya#move#render() -- which itself only ever
"                     :edit/:buffers into whatever window is current,
"                     never opening one of its own), so one picker
"                     hands off to the next in place rather than
"                     closing and reopening a separate window for it.
"                     Used for e.g. "Move", whose own target picker is
"                     the one piece that genuinely needs a window --
"                     reusing this already-open one rather than
"                     needing a fresh one of its own. This is the one
"                     respect in which this module is not a plain
"                     goda_himalaya#picker#render()-based picker: select()
"                     itself has to check for it before ever reaching
"                     goda_himalaya#picker#finish().
"
" This plugin opens no window of its own for this either (see
" goda-himalaya-account-picker's own file header); wrap goda_himalaya#action#render()
" in whatever window you like.

" Renders {actions} (see the file header) into the current buffer
" (bufname goda-himalaya://action; bufhidden=wipe, see
" ftplugin/goda-himalaya-action-picker.vim, so it starts over every time this is
" called into a fresh window). The cursor starts on the first one.
function! goda_himalaya#action#render(actions, anchor = 0) abort
  call goda_himalaya#picker#open('goda-himalaya://action',
        \ 'goda-himalaya-action-picker', a:anchor, {item -> item.Action()},
        \ 'goda_himalaya#action#select')
  call goda_himalaya#picker#render('Actions', a:actions, {item -> item.label})
  call goda_himalaya#popup#goto(0)
endfunction

" The item under the cursor, or {} if none (e.g. {actions} was empty).
function! goda_himalaya#action#current() abort
  if &filetype !=# 'goda-himalaya-action-picker'
    return {}
  endif
  let item = goda_himalaya#picker#current()
  return item is v:null ? {} : item
endfunction

" See the file header for {label, Action} vs {label, Chain}. No-op if
" there is no item under the cursor.
function! goda_himalaya#action#select() abort
  let item = goda_himalaya#action#current()
  if empty(item)
    return
  endif
  if has_key(item, 'Chain')
    call item.Chain(w:himalaya_picker_anchor)
    return
  endif
  " goda_himalaya#picker#finish() calls back with {item} itself, and
  " render()'s own callback above is {item -> item.Action()}, so this
  " ends up calling item.Action() back in the anchor window, same as
  " before.
  call goda_himalaya#picker#finish(item)
endfunction
