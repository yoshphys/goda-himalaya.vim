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
" Line 1 is the header (autoload/goda_himalaya/header.vim) -- what kind of
" draft this is and for which account -- and the draft itself starts on
" line 2. The header is ordinary text in this editable buffer; it is left
" out when the draft is read back (s:draft_lines()), so editing it does no
" harm. Fetching the draft (a reply's quote needs the source message),
" sending and saving all run in the background, the header saying so;
" the buffer cannot be edited while a send or save is in flight, so that
" nothing typed meanwhile is lost with it.
"
" Buffer-local state: b:himalaya_account, b:himalaya_draft_mode
" ('compose'|'reply'|'forward'), b:himalaya_draft_source_id and
" b:himalaya_draft_source_mailbox (reply/forward only, '' for compose).

" Opens a fresh compose buffer, prefilled from goda_himalaya#compose_draft()
" once that has been fetched.
function! goda_himalaya#draft#compose(account = '') abort
  call s:open(a:account, 'compose', '', '', 'composeDraft', [a:account])
endfunction

" Opens a fresh compose buffer prefilled from goda_himalaya#reply_draft() for
" message {id} in {mailbox}.
function! goda_himalaya#draft#reply(account, mailbox, id) abort
  call s:open(a:account, 'reply', a:mailbox, a:id, 'replyDraft', [a:account, a:mailbox, a:id])
endfunction

" goda_himalaya#draft#reply()'s forward equivalent.
function! goda_himalaya#draft#forward(account, mailbox, id) abort
  call s:open(a:account, 'forward', a:mailbox, a:id, 'forwardDraft', [a:account, a:mailbox, a:id])
endfunction

" This buffer's draft text: every line after the header -- or every line,
" if line 1 is no longer the header (deleted while editing, say).
function! s:draft_lines() abort
  let lines = getline(1, '$')
  if !empty(lines) && lines[0] ==# goda_himalaya#header#text(goda_himalaya#header#tag(bufnr('%')))
    call remove(lines, 0)
  endif
  return lines
endfunction

" This buffer parsed into what goda_himalaya#send()/save_draft() take, or {}
" (the error already reported).
function! s:draft(extra) abort
  let fields = goda_himalaya#parse_draft(s:draft_lines())
  if empty(fields)
    return {}
  endif
  return extend(extend(fields, #{
        \ account: b:himalaya_account,
        \ mode: b:himalaya_draft_mode,
        \ sourceId: b:himalaya_draft_source_id,
        \ sourceMailbox: b:himalaya_draft_source_mailbox,
        \ }), a:extra)
endfunction

" Runs {Start}({Done}) -- a send or a save -- with {label} in the header
" and the buffer locked against edits; on success says {done} and closes
" the buffer, otherwise leaves it as it was (the error already reported),
" so nothing written is lost.
function! s:submit(label, done, Start) abort
  if get(b:, 'himalaya_draft_busy', v:false)
    echomsg 'himalaya: this draft is already being sent or saved'
    return
  endif
  let bufnr = bufnr('%')
  let b:himalaya_draft_busy = v:true
  setlocal nomodifiable
  let job = goda_himalaya#header#begin(bufnr, a:label)
  let done = a:done
  if !a:Start({ok -> s:submitted(bufnr, job, ok, done)})
    call s:submitted(bufnr, job, v:false, '')
  endif
endfunction

function! s:submitted(bufnr, job, ok, done) abort
  call goda_himalaya#header#end(a:bufnr, a:job)
  if !bufexists(a:bufnr)
    return
  endif
  call setbufvar(a:bufnr, 'himalaya_draft_busy', v:false)
  call setbufvar(a:bufnr, '&modifiable', 1)
  if !a:ok
    return
  endif
  echomsg a:done
  let wins = win_findbuf(a:bufnr)
  if empty(wins)
    execute 'bwipeout!' a:bufnr
  else
    call win_execute(wins[0], 'call s:close()')
  endif
endfunction

" Parses the current goda-himalaya-compose buffer and sends it via
" goda_himalaya#send_async(). Wipes the buffer on success; leaves it as is
" (with the error already reported) on failure, so nothing written is lost.
function! goda_himalaya#draft#send() abort
  if &filetype !=# 'goda-himalaya-compose'
    return
  endif
  let draft = s:draft(#{save: ''})
  if !empty(draft)
    call s:submit('sending...', 'himalaya: sent',
          \ {Done -> goda_himalaya#send_async(draft, Done)})
  endif
endfunction

" Parses this goda-himalaya-compose buffer and saves it to the account's own
" Drafts mailbox via goda_himalaya#save_draft_async(), WITHOUT sending it.
" Wipes the buffer on success (the draft is now safely persisted
" server-side, nothing left here to lose); leaves it as is (with the error
" already reported) on failure, so nothing written is lost.
function! goda_himalaya#draft#save() abort
  if &filetype !=# 'goda-himalaya-compose'
    return
  endif
  let draft = s:draft({})
  if !empty(draft)
    call s:submit('saving...', 'himalaya: saved as a draft',
          \ {Done -> goda_himalaya#save_draft_async(draft, Done)})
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

" Opens a new compose buffer at once -- only its header, saying the draft
" is loading -- and fills it in once {method}({args}) (composeDraft,
" replyDraft or forwardDraft) has answered. If that fails, the buffer
" says so and is left empty.
function! s:open(account, mode, mailbox, id, method, args) abort
  enew
  setlocal filetype=goda-himalaya-compose
  let bufnr = bufnr('%')
  let b:himalaya_account = a:account
  let b:himalaya_draft_mode = a:mode
  let b:himalaya_draft_source_mailbox = a:mailbox
  let b:himalaya_draft_source_id = a:id
  let kind = a:mode ==# 'compose' ? 'New message' : a:mode ==# 'reply' ? 'Reply' : 'Forward'
  let b:himalaya_header_tag = kind . '  ' . (empty(a:account) ? '(default account)' : a:account)
        \ . (empty(a:mailbox) ? '' : '/' . a:mailbox)
  setlocal nomodifiable
  call goda_himalaya#header#replace(bufnr, [])
  let job = goda_himalaya#header#begin(bufnr, 'loading...')
  if !goda_himalaya#async(a:method, a:args, {draft, error -> s:draft_loaded(bufnr, job, draft, error)})
    call goda_himalaya#header#end(bufnr, job)
    call goda_himalaya#header#replace(bufnr, ['(could not prepare this draft)'])
  endif
endfunction

function! s:draft_loaded(bufnr, job, draft, error) abort
  call goda_himalaya#header#end(a:bufnr, a:job)
  if !bufexists(a:bufnr)
    return
  endif
  if !empty(a:error) || empty(a:draft)
    echohl ErrorMsg
    echomsg 'himalaya: preparing the draft failed' . (empty(a:error) ? '' : ': ' . a:error)
    echohl None
    call goda_himalaya#header#replace(a:bufnr, ['(could not prepare this draft)'])
    return
  endif
  let layout = goda_himalaya#format_draft(a:draft)
  if empty(layout)
    return
  endif
  " Laid in with undo off, so that undoing edits stops at the draft as it
  " was prepared rather than going back to an empty buffer.
  let undolevels = getbufvar(a:bufnr, '&undolevels')
  call setbufvar(a:bufnr, '&undolevels', -1)
  call goda_himalaya#header#replace(a:bufnr, layout.lines)
  call setbufvar(a:bufnr, '&undolevels', undolevels)
  call setbufvar(a:bufnr, '&modifiable', 1)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, printf('call cursor(%d, 1)',
          \ layout.bodyLine + goda_himalaya#header#lines()))
  endfor
  " A plain `User` autocmd (a listener reads b:himalaya_account/
  " _draft_mode itself, no payload), the compose/reply/forward
  " equivalent of goda-himalaya-envelope's own GodaHimalaya:EnvelopesListed. Not
  " fired when preparing the draft failed: nothing was actually opened
  " in that case.
  for winid in win_findbuf(a:bufnr)[: 0]
    call win_execute(winid, 'call s:fire_compose_opened()')
  endfor
endfunction

function! s:fire_compose_opened() abort
  if exists('#User#GodaHimalaya:ComposeOpened')
    doautocmd <nomodeline> User GodaHimalaya:ComposeOpened
  endif
endfunction
