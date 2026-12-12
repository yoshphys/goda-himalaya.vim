" The draft/compose buffer: a plain, directly-editable Neovim buffer (no
" $EDITOR shell-out, no separate modal composer widget), filetype
" goda-himalaya-compose. Defines no keymaps; bind goda_himalaya#draft#send()/
" save()/discard() yourself.
"
" Format: From:/To:/Cc:/Bcc:/Subject: header lines, a blank line, then the
" body. From: is shown for information only and is never read back on send
" (the account's own identity is always used as the sender). The format
" itself, both ways (laying a draft out, parsing the edited text back,
" address lists included), is the Go side's (draft.go), via
" goda_himalaya#format_draft()/goda_himalaya#parse_draft(): this file only moves
" lines in and out of the buffer.
"
" Buffer-local state: b:himalaya_account, b:himalaya_draft_mode
" ('compose'|'reply'|'forward'), b:himalaya_draft_source_id and
" b:himalaya_draft_source_mailbox (reply/forward only, '' for compose).

" Opens a fresh compose buffer prefilled from goda_himalaya#compose_draft().
function! goda_himalaya#draft#compose(account = '') abort
  call s:open(a:account, 'compose', '', '', goda_himalaya#compose_draft(a:account))
endfunction

" Opens a fresh compose buffer prefilled from goda_himalaya#reply_draft() for
" message {id} in {mailbox}.
function! goda_himalaya#draft#reply(account, mailbox, id) abort
  call s:open(a:account, 'reply', a:mailbox, a:id,
        \ goda_himalaya#reply_draft(a:account, a:mailbox, a:id))
endfunction

" goda_himalaya#draft#reply()'s forward equivalent.
function! goda_himalaya#draft#forward(account, mailbox, id) abort
  call s:open(a:account, 'forward', a:mailbox, a:id,
        \ goda_himalaya#forward_draft(a:account, a:mailbox, a:id))
endfunction

" Parses the current goda-himalaya-compose buffer and sends it via
" goda_himalaya#send(). Wipes the buffer on success; leaves it as is (with the
" error already reported) on failure, so nothing written is lost.
function! goda_himalaya#draft#send() abort
  if &filetype !=# 'goda-himalaya-compose'
    return
  endif
  let fields = goda_himalaya#parse_draft(getline(1, '$'))
  if empty(fields)
    return
  endif
  let draft = extend(fields, #{
        \ account: b:himalaya_account,
        \ mode: b:himalaya_draft_mode,
        \ sourceId: b:himalaya_draft_source_id,
        \ sourceMailbox: b:himalaya_draft_source_mailbox,
        \ save: '',
        \ })
  if goda_himalaya#send(draft)
    echomsg 'himalaya: sent'
    call s:close()
  endif
endfunction

" Parses this goda-himalaya-compose buffer and saves it to the account's own
" Drafts mailbox via goda_himalaya#save_draft(), WITHOUT sending it -- same
" field-building as goda_himalaya#draft#send()'s own, just a different RPC
" and success message. Wipes the buffer on success (the draft is now
" safely persisted server-side, nothing left here to lose); leaves it
" as is (with the error already reported) on failure, so nothing
" written is lost.
function! goda_himalaya#draft#save() abort
  if &filetype !=# 'goda-himalaya-compose'
    return
  endif
  let fields = goda_himalaya#parse_draft(getline(1, '$'))
  if empty(fields)
    return
  endif
  let draft = extend(fields, #{
        \ account: b:himalaya_account,
        \ mode: b:himalaya_draft_mode,
        \ sourceId: b:himalaya_draft_source_id,
        \ sourceMailbox: b:himalaya_draft_source_mailbox,
        \ })
  if goda_himalaya#save_draft(draft)
    echomsg 'himalaya: saved as a draft'
    call s:close()
  endif
endfunction

" Discards this draft without saving or sending it: just closes the
" buffer. No confirmation of its own -- see
" goda_himalaya#envelope#delete_current() for the same split between this
" plugin (the plain action) and a caller's own confirm()/input()-based
" prompt around it (see goda_himalaya#draft#discard_prompt() below).
function! goda_himalaya#draft#discard() abort
  if &filetype ==# 'goda-himalaya-compose'
    call s:close()
  endif
endfunction

" s:open() got here via enew, replacing whatever this window showed
" before -- so a bare :bwipeout! is not enough: wiping the CURRENT
" buffer out of its own window closes that window outright instead of
" reverting it, as soon as another window exists anywhere (same quirk
" goda_himalaya#read#close()'s own doc comment covers, e.g. a preview or
" search split left open next to this one). Unlike read.vim, nothing
" here tracks where this compose buffer was actually opened from, so
" this falls back to the alternate buffer (whatever was in this
" window right before enew put the compose buffer here) instead of a
" precise origin.
function! s:close() abort
  let bufnr = bufnr('%')
  let alt = bufnr('#')
  if alt !=# -1 && alt !=# bufnr && bufexists(alt)
    " The bang matters: by the time this runs, the compose buffer may
    " still be &modified (nothing before this point ever clears it,
    " and this itself is about to discard it regardless -- the
    " content was already sent/saved, or is being discarded on
    " purpose), and a plain :buffer refuses to switch away from a
    " modified buffer (E37) with 'nohidden' (the default).
    execute 'buffer!' alt
  endif
  " ftplugin/goda-himalaya-compose.vim sets bufhidden=wipe, so switching
  " away above (when there was an alternate buffer to switch to) may
  " already have wiped {bufnr} out on its own -- confirmed empirically
  " that an explicit :bwipeout! on an already-gone buffer number then
  " errors (E517). Only still needed when there was nothing to switch
  " to (no alternate), in which case {bufnr} is still the current one.
  if bufexists(bufnr)
    execute 'bwipeout!' bufnr
  endif
endfunction

" Confirms (input(), "y"/anything else) before actually discarding --
" there being drafted content to lose here, unlike e.g.
" goda-himalaya-search's own disposable q. goda_himalaya#draft#discard() itself
" stays the plain, unconfirmed action (same split as
" goda_himalaya#envelope#delete_current() vs. goda_himalaya#envelope#delete()).
function! goda_himalaya#draft#discard_prompt() abort
  let ok = input('Discard this draft? (y/N) ') ==? 'y'
  redraw | echo
  if ok
    call goda_himalaya#draft#discard()
  endif
endfunction

" See goda_himalaya#envelope#actions()'s own doc comment.
" See goda_himalaya#envelope#actions()'s own doc comment (no keymap hints
" in the labels, for the same reason).
function! goda_himalaya#draft#actions() abort
  return [
        \ #{label: 'Send', Action: {-> goda_himalaya#draft#send()}},
        \ #{label: 'Save as draft', Action: {-> goda_himalaya#draft#save()}},
        \ #{label: 'Discard', Action: {-> goda_himalaya#draft#discard_prompt()}},
        \ ]
endfunction

" Opens a new compose buffer laid out from {draft}, unless fetching the
" draft failed ({draft} empty, the error already reported).
function! s:open(account, mode, mailbox, id, draft) abort
  if empty(a:draft)
    return
  endif
  let layout = goda_himalaya#format_draft(a:draft)
  if empty(layout)
    return
  endif
  enew
  setlocal filetype=goda-himalaya-compose
  let b:himalaya_account = a:account
  let b:himalaya_draft_mode = a:mode
  let b:himalaya_draft_source_mailbox = a:mailbox
  let b:himalaya_draft_source_id = a:id
  call setline(1, layout.lines)
  let &l:modified = 0
  call cursor(layout.bodyLine, 1)
  " A plain `User` autocmd (a listener reads b:himalaya_account/
  " _draft_mode itself, no payload), the compose/reply/forward
  " equivalent of goda-himalaya-envelope's own GodaHimalaya:EnvelopesListed. Not
  " fired on an empty {draft}/{layout} above: nothing was actually
  " opened in that case.
  if exists('#User#GodaHimalaya:ComposeOpened')
    doautocmd <nomodeline> User GodaHimalaya:ComposeOpened
  endif
endfunction
