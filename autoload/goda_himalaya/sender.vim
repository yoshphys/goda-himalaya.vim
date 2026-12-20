" A sending-account picker: lists the accounts a new message can be sent
" from and hands the chosen one's name back via a callback -- opening the
" compose buffer for it (goda_himalaya#draft#compose()) is the caller's
" job; this buffer only ever picks a name. Built on
" autoload/goda_himalaya/picker.vim's own "pick one line from a flat list"
" framework; like goda-himalaya-move, it manages no window of its own.
"
" Meant for a goda-himalaya-bundle buffer, whose merged view spans several
" accounts: the cursor starts on the account of the message the list's
" cursor was on, so <CR> alone writes from that one, as composing straight
" from it would.

" The accounts to offer, in the order they are shown: the accounts
" registry's (goda_himalaya#accounts_registry()), or, when none are
" registered, every account himalaya's own config.toml declares. {account},
" the one the cursor is to start on, is added after them when it is not
" among them -- a bundle's sources may name an account the registry leaves
" out, and <CR> alone must still write from that one, not from whichever
" happens to be listed first.
function! s:accounts(account) abort
  let names = map(copy(goda_himalaya#accounts_registry()), 'v:val.name')
  if empty(names)
    let names = map(copy(goda_himalaya#accounts()), 'v:val.name')
  endif
  if !empty(a:account) && index(names, a:account) < 0
    call add(names, a:account)
  endif
  return names
endfunction

" Renders the accounts into the current buffer (bufname
" goda-himalaya://sender; bufhidden=wipe, see
" ftplugin/goda-himalaya-sender-picker.vim, so it starts over every time
" this is called into a fresh window), the cursor on {account} -- listed
" last if it was not among them -- or on the first one if {account} is ''.
" goda_himalaya#sender#select() calls {callback} (a func(account)) with
" the chosen one, back in {anchor} (default the previous window), then
" closes this one.
function! goda_himalaya#sender#render(account, callback, anchor = 0) abort
  call goda_himalaya#picker#open('goda-himalaya://sender',
        \ 'goda-himalaya-sender-picker', a:anchor, a:callback,
        \ 'goda_himalaya#sender#select')
  let accounts = s:accounts(a:account)
  call goda_himalaya#picker#render('Send from', accounts,
        \ function('goda_himalaya#account_label'), '(no accounts)')
  call goda_himalaya#popup#goto(max([index(accounts, a:account), 0]))
endfunction

" The account name under the cursor, or '' if none (e.g. the cursor is
" on the title line).
function! goda_himalaya#sender#current() abort
  if &filetype !=# 'goda-himalaya-sender-picker'
    return ''
  endif
  let item = goda_himalaya#picker#current()
  return item is v:null ? '' : item
endfunction

" Closes this window, returns to its own anchor window, and calls its
" own callback there with the account name under the cursor. No-op if
" there is none under the cursor.
function! goda_himalaya#sender#select() abort
  let account = goda_himalaya#sender#current()
  if empty(account)
    return
  endif
  call goda_himalaya#picker#finish(account)
endfunction
