" A mailbox-move target picker: lists {account}'s own real mailboxes
" (goda_himalaya#mailboxes()), {exclude} left out, and hands the selected
" one's name back via a callback -- goda_himalaya#move() itself, and
" everything around it (which ids, reloading afterward, ...), is
" entirely the caller's own job; this buffer only ever picks a name.
" Built on autoload/goda_himalaya/picker.vim's own "pick one line from a
" flat list" framework; see its own file header for what that does
" and does not cover. Unlike every other buffer this plugin renders
" except goda-himalaya-account-picker, this one manages no window of its own
" either; wrap goda_himalaya#move#render() in whatever window you like --
" the same window goda-himalaya-account-picker's own gets wrapped in, ideally, so
" which of the two is open never changes where the user's eyes go; see
" that file's own header for a worked example.
"
" This works the same from a goda-himalaya-envelope buffer (one account) and
" a goda-himalaya-mailbox buffer (its merged view may span several accounts):
" the caller already knows which one its own current envelope belongs
" to (goda_himalaya#envelope#current()/goda_himalaya#mailbox#current()), and
" passes that account in -- this module itself never assumes there is
" only one.

" Renders {account}'s own real mailboxes, {exclude} (case-insensitive)
" left out, into the current buffer (bufname goda-himalaya://move;
" bufhidden=wipe, see ftplugin/goda-himalaya-destination-picker.vim, so it starts over
" every time this is called into a fresh window). goda_himalaya#move#select()
" calls {callback} (a func(mailbox_name)) with the chosen one, back in
" {anchor} (default the previous window), then closes this one.
"
" {account}'s own mailboxes are fetched in the background
" (goda_himalaya#mailboxes_async()): this buffer shows its own title plus a
" trailing spinner right away, then the real list (cursor on the
" first one) once it lands -- never only one account in flight at a
" time here, so unlike goda-himalaya-account-picker's own per-item spinners, a
" single trailing one (goda_himalaya#spinner#start_trailing()) is enough.
function! goda_himalaya#move#render(account, exclude, callback, anchor = 0) abort
  call goda_himalaya#picker#open('goda-himalaya://move',
        \ 'goda-himalaya-destination-picker', a:anchor, a:callback,
        \ 'goda_himalaya#move#select')
  let bufnr = bufnr('%')
  let b:himalaya_picker_items = []
  " '' here, not the default '(none)': there being nothing to show yet
  " is not the same as there being nothing to pick, see
  " goda_himalaya#popup#render()'s own comment -- the trailing spinner right
  " below reads as "loading" precisely because it is the only thing
  " under the title.
  call goda_himalaya#popup#render('Move picker', [], '')
  call goda_himalaya#spinner#start_trailing(bufnr, 'loading mailboxes...')
  if !goda_himalaya#mailboxes_async('goda_himalaya#move#_mailboxes_loaded',
        \ #{bufnr: bufnr, exclude: a:exclude}, a:account)
    call goda_himalaya#spinner#stop_trailing(bufnr)
    echomsg 'himalaya: could not start the request'
    call goda_himalaya#popup#render('Move picker', ['(could not start the request)'])
  endif
endfunction

" goda_himalaya#mailboxes_async()'s own callback for goda_himalaya#move#render()
" above. {token} is exactly what that call passed: {bufnr, exclude}.
" Dropped outright if {bufnr} no longer exists (bufhidden=wipe, see the
" file header -- closing the picker before this lands wipes it, making
" any answer still owed to it moot).
function! goda_himalaya#move#_mailboxes_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr)
    return
  endif
  call goda_himalaya#spinner#stop_trailing(bufnr)
  let error = get(a:result, 'error', '')
  if !empty(error)
    echomsg 'himalaya: load failed: ' . error
    call setbufvar(bufnr, 'himalaya_picker_items', [])
    for winid in win_findbuf(bufnr)
      call win_execute(winid, 'call s:render_failed()')
    endfor
    return
  endif
  let items = filter(copy(a:result.mailboxes),
        \ {_, m -> tolower(m.name) !=# tolower(a:token.exclude)})
  call setbufvar(bufnr, 'himalaya_picker_items', items)
  for winid in win_findbuf(bufnr)
    call win_execute(winid, 'call s:render_items()')
    call win_execute(winid, 'call goda_himalaya#popup#goto(0)')
  endfor
endfunction

" Draws this buffer's own b:himalaya_picker_items (set by render()'s
" own async callback, win_execute()'d into whichever window(s) show it
" -- see goda_himalaya#move#_mailboxes_loaded()).
function! s:render_items() abort
  call goda_himalaya#picker#render('Move picker', get(b:, 'himalaya_picker_items', []),
        \ function('s:format_item'))
endfunction

" goda_himalaya#move#_mailboxes_loaded()'s own error path: goes through
" goda_himalaya#picker#render() the same way s:render_items() above does
" (keeping b:himalaya_picker_items consistent, even though there is
" nothing to pick here), rather than a raw goda_himalaya#popup#render() of
" its own. {Format} is never actually called (there is nothing in the
" empty list to format), so s:format_item is just reused rather than
" writing a second, pointless one.
function! s:render_failed() abort
  call goda_himalaya#picker#render('Move picker', [], function('s:format_item'), '(load failed)')
endfunction

function! s:format_item(item) abort
  let unread = get(a:item, 'unread', v:null)
  return (unread isnot# v:null && unread > 0) ? printf('%s (%d)', a:item.name, unread) : a:item.name
endfunction

" The mailbox item (goda_himalaya#mailboxes()'s own fields) under the
" cursor, or {} if none (e.g. the list came up empty).
function! goda_himalaya#move#current() abort
  if &filetype !=# 'goda-himalaya-destination-picker'
    return {}
  endif
  let item = goda_himalaya#picker#current()
  return item is v:null ? {} : item
endfunction

" Closes this window, returns to its own anchor window, and calls its
" own callback there with the mailbox name under the cursor. No-op if
" there is none under the cursor.
function! goda_himalaya#move#select() abort
  let item = goda_himalaya#move#current()
  if empty(item)
    return
  endif
  call goda_himalaya#picker#finish(item.name)
endfunction
