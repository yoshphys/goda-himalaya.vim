" The message-read buffer: one buffer per (account, mailbox, id), filetype
" goda-himalaya-read. Shows the readable, user-level view by default
" (goda_himalaya#readable()); goda_himalaya#read#toggle_detail() switches to/from
" the raw RFC 5322 bytes (goda_himalaya#read()). Defines no keymaps; bind your
" own -- including "close this" itself (goda_himalaya#read#close(), not a
" bare :bwipeout; see its own doc comment for why).
"
" goda_himalaya#read#open() opens a genuinely separate buffer per
" (account, mailbox, id) (bufhidden=hide leaves each one around, hidden,
" once it is no longer the one being read); goda_himalaya#read#next()/prev()
" instead overwrite THIS SAME buffer in place with the neighboring
" message, never opening another one -- seeing several messages in a
" row via next()/prev() therefore still only ever adds the one buffer
" (and the one entry in whichever window's own buffer history) that the
" first, direct open already did.
"
" Buffer-local state: b:himalaya_account, b:himalaya_mailbox, b:himalaya_id,
" b:himalaya_read_detail (whether the raw/detail view is currently shown),
" b:himalaya_read_ok (whether the most recent reload()'s own fetch -- and
" so its own mark-seen request, see reload()'s own comment -- actually
" succeeded; checked by goda_himalaya#envelope#open_current()/
" goda_himalaya#mailbox#open_current() before mirroring that seen state into
" their own list view, rather than assuming it unconditionally),
" b:himalaya_read_origin ({bufnr, idx}, the goda-himalaya-envelope/
" goda-himalaya-mailbox buffer and 0-based row this was opened from, if any
" -- see goda_himalaya#read#open()/next()/prev()/close()). {idx} always
" tracks the CURRENTLY shown message's own row, kept up to date by
" every next()/prev() along the way, not just whatever it was on the
" very first open.

" Opens (or reuses) a read buffer named for {account}/{mailbox}/{id}
" (never literally the same buffer object across two different ids;
" bufhidden=hide just leaves each one around, hidden, once its own id
" is no longer the one being read), fetching and marking it seen.
" {origin} ({bufnr, idx}, optional) becomes b:himalaya_read_origin when
" given, or is cleared otherwise: every caller that actually has one
" (goda_himalaya#envelope#open_current()/goda_himalaya#mailbox#open_current(),
" and s:jump() below) always passes it, so a direct open with none
" (e.g. via the finder) means this particular visit genuinely has no
" list to step next()/prev() through -- leaving a stale origin from an
" earlier visit to this exact (account, mailbox, id) in place would
" otherwise wrongly imply one still does. Returns the buffer number.
function! goda_himalaya#read#open(account, mailbox, id, origin = {}) abort
  let name = printf('goda-himalaya-read://%s/%s/%s', a:account, a:mailbox, a:id)
  " goda_himalaya#bufnr_exact(), not a plain bufnr(): message ids are often
  " short decimal UIDs ("5" is a substring of "51", "500", ...), so
  " without this, opening one while another's read buffer happens to
  " still be open (bufhidden leaves it around) could use bufnr()'s own
  " fallback to a partial match (see :help bufname()) to silently
  " reuse -- and so overwrite, in whichever window(s) show it -- that
  " unrelated buffer instead of opening a fresh one.
  let bufnr = goda_himalaya#bufnr_exact(name)
  if bufnr ==# -1
    execute 'edit' fnameescape(name)
  else
    execute 'buffer' bufnr
  endif
  setlocal filetype=goda-himalaya-read
  let b:himalaya_account = a:account
  let b:himalaya_mailbox = a:mailbox
  let b:himalaya_id = a:id
  let b:himalaya_read_detail = v:false
  if !empty(a:origin)
    let b:himalaya_read_origin = a:origin
  elseif exists('b:himalaya_read_origin')
    unlet b:himalaya_read_origin
  endif
  call goda_himalaya#read#reload()
  return bufnr('%')
endfunction

" Re-fetches (marking seen) and re-renders the current goda-himalaya-read
" buffer, in whichever view (readable or detail) is currently shown.
" Sets b:himalaya_read_ok to whether this fetch actually succeeded --
" goda_himalaya#read()/goda_himalaya#readable() both already use an empty
" return ('' / {}) as their own failure sentinel (a real message is
" never truly empty), so this reuses that rather than needing its own
" separate error channel. Fires a `User GodaHimalaya:EmailRead` autocmd (a
" listener reads b:himalaya_account/_mailbox/_id itself, no payload)
" when it succeeded -- never on failure, there being nothing to call
" "read" in that case.
function! goda_himalaya#read#reload() abort
  if &filetype !=# 'goda-himalaya-read' || !exists('b:himalaya_id')
    return
  endif
  if get(b:, 'himalaya_read_detail', v:false)
    let raw = goda_himalaya#read(b:himalaya_account, b:himalaya_mailbox, b:himalaya_id, v:true)
    let b:himalaya_read_ok = !empty(raw)
    call s:set_lines(split(substitute(raw, "\r", '', 'g'), "\n"))
  else
    let msg = goda_himalaya#readable(b:himalaya_account, b:himalaya_mailbox, b:himalaya_id, v:true)
    let b:himalaya_read_ok = !empty(msg)
    call s:set_lines(goda_himalaya#format_readable(msg))
  endif
  if b:himalaya_read_ok && exists('#User#GodaHimalaya:EmailRead')
    doautocmd <nomodeline> User GodaHimalaya:EmailRead
  endif
endfunction

" Toggles between the readable (user-level) view and the raw RFC 5322
" detail view, re-fetching for whichever is now shown. No-op outside a
" goda-himalaya-read buffer.
function! goda_himalaya#read#toggle_detail() abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  let b:himalaya_read_detail = get(b:, 'himalaya_read_detail', v:false) ? v:false : v:true
  call goda_himalaya#read#reload()
endfunction

" Overwrites THIS read buffer in place with {account}/{mailbox}/{id}
" (renaming it, rather than :edit/:buffer-ing a *different* buffer the
" way goda_himalaya#read#open() does for a fresh open from the list) and
" carries {origin} along. Used only by s:jump() (next()/prev()): this
" way, stepping through several messages never pushes anything extra
" into this window's own buffer history -- goda_himalaya#read#close() (one
" "q") always lands back on whatever this window showed before reading
" started at all, not one step back per message visited along the way.
" If a buffer already exists under the target name (e.g. stepping back
" onto a message that still has its own separate, hidden buffer from
" an earlier *direct* open elsewhere), that one is wiped first -- two
" buffers can never share one name, and this one is about to take over
" that exact slot. Returns the buffer number (always this same one,
" just renamed).
function! s:overwrite(account, mailbox, id, origin) abort
  let name = printf('goda-himalaya-read://%s/%s/%s', a:account, a:mailbox, a:id)
  let this_bufnr = bufnr('%')
  let old_name = bufname(this_bufnr)
  let existing = goda_himalaya#bufnr_exact(name)
  if existing !=# -1 && existing !=# this_bufnr
    execute 'bwipeout!' existing
  endif
  execute 'file' fnameescape(name)
  " :file leaves a ghost, unlisted-and-unloaded buffer behind under the
  " OLD name (Vim's own :file behavior, so an alternate-file reference
  " to it still resolves to *something*) -- wipe it right away, or
  " this would grow one extra hidden buffer per message visited, the
  " exact pile-up this function exists to avoid in the first place.
  let ghost = goda_himalaya#bufnr_exact(old_name)
  if ghost !=# -1 && ghost !=# this_bufnr
    execute 'bwipeout!' ghost
  endif
  let b:himalaya_account = a:account
  let b:himalaya_mailbox = a:mailbox
  let b:himalaya_id = a:id
  let b:himalaya_read_detail = v:false
  let b:himalaya_read_origin = a:origin
  call goda_himalaya#read#reload()
  return bufnr('%')
endfunction

" {envelopes} (an origin list's own b:himalaya_envelopes)'s own index
" whose identity matches ({account}, {mailbox}, {id}), or -1 if none
" does. goda-himalaya-mailbox's own rows carry their own account/mailbox
" fields (it is a merged, multi-account view, see mailbox.vim's own
" UnifiedEnvelope); a goda-himalaya-envelope origin's rows do not -- that
" buffer has only one account/mailbox of its own (a plain
" goda_himalaya#list()/list_more()/search_async() envelope, himalayacli.
" Envelope, Go side, carries neither) -- so there {account}/{mailbox}
" are simply not compared, {id} alone already being unambiguous within
" it.
function! s:find_envelope_idx(origin_ft, envelopes, account, mailbox, id) abort
  for i in range(len(a:envelopes))
    let e = a:envelopes[i]
    if e.id !=# a:id
      continue
    endif
    if a:origin_ft ==# 'goda-himalaya-mailbox' && (e.account !=# a:account || e.mailbox !=# a:mailbox)
      continue
    endif
    return i
  endfor
  return -1
endfunction

" Opens the next ({dir} +1) or previous ({dir} -1) envelope from this
" buffer's own b:himalaya_read_origin, reusing this read buffer's own
" name (goda_himalaya#read#open(), carrying the updated origin along)
" rather than going back to the list to pick it. No-op, with a
" message, if there is no origin, its own list buffer is gone, or
" there is no such neighbor (start/end of the list) -- never an error,
" since both are ordinary, expected stopping points, not failures.
function! s:jump(dir) abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  let origin = get(b:, 'himalaya_read_origin', {})
  if empty(origin) || !bufexists(origin.bufnr)
    echomsg 'himalaya: no origin list to navigate from'
    return
  endif
  let envelopes = getbufvar(origin.bufnr, 'himalaya_envelopes', [])
  let origin_ft = getbufvar(origin.bufnr, '&filetype')
  " Re-locate the currently open message's own position by identity
  " first, rather than trusting the stored origin.idx blindly: the
  " origin list's own ordering can shift between opens (e.g. a
  " load-more re-merging a goda-himalaya-mailbox view), which would
  " otherwise silently land one off, or back on the same message,
  " after that happens. Falls back to the stored idx only if this
  " message is no longer found there at all (e.g. it just moved out).
  let current_idx = s:find_envelope_idx(origin_ft, envelopes,
        \ b:himalaya_account, b:himalaya_mailbox, b:himalaya_id)
  let base_idx = current_idx >=# 0 ? current_idx : origin.idx
  let idx = base_idx + a:dir
  if idx < 0 || idx >= len(envelopes)
    echomsg 'himalaya: no ' . (a:dir > 0 ? 'next' : 'previous') . ' message'
    return
  endif
  let envelope = envelopes[idx]
  let account = origin_ft ==# 'goda-himalaya-mailbox' ? envelope.account : getbufvar(origin.bufnr, 'himalaya_account')
  let mailbox = origin_ft ==# 'goda-himalaya-mailbox' ? envelope.mailbox : getbufvar(origin.bufnr, 'himalaya_mailbox')
  let read_bufnr = s:overwrite(account, mailbox, envelope.id,
        \ #{bufnr: origin.bufnr, idx: idx})
  " Mirrors the seen state into the origin list right away, same as
  " goda_himalaya#envelope#open_current()/goda_himalaya#mailbox#open_current() --
  " and gated the same way, on whether this fetch's own mark-seen
  " actually succeeded, not unconditionally.
  if getbufvar(read_bufnr, 'himalaya_read_ok', v:false)
    if origin_ft ==# 'goda-himalaya-envelope'
      call goda_himalaya#envelope#mark_seen_locally(origin.bufnr, idx)
    elseif origin_ft ==# 'goda-himalaya-mailbox'
      call goda_himalaya#mailbox#mark_seen_locally(origin.bufnr, idx)
    endif
  endif
  " Keeps a later <C-^>/gO back to the list landing on the same row this
  " navigated to, the same courtesy goda_himalaya#envelope#open_current()'s
  " own cursor position already gives on a plain open.
  for winid in win_findbuf(origin.bufnr)
    call win_execute(winid, 'call cursor(' . (idx + 1) . ', 1)')
  endfor
endfunction

" goda_himalaya#read#next()/prev(): see s:jump()'s own doc comment.
function! goda_himalaya#read#next() abort
  call s:jump(1)
endfunction

function! goda_himalaya#read#prev() abort
  call s:jump(-1)
endfunction

" This message's own position in its own origin list
" (b:himalaya_read_origin), re-located by identity (see s:jump()'s own
" comment for why, not just trusted idx) -- {} if there is none, its
" own list buffer is gone, or this message is no longer loaded there
" at all. {bufnr, ft, idx} otherwise. Used by flag()/stage()/unstage()
" below; unlike s:jump(), these have no "fall back to the last known
" idx" of their own to make sense of -- there being nowhere to jump
" to, just a specific row to mirror into (or stage) if one still
" exists.
function! s:locate_in_origin() abort
  let origin = get(b:, 'himalaya_read_origin', {})
  if empty(origin) || !bufexists(origin.bufnr)
    return {}
  endif
  let envelopes = getbufvar(origin.bufnr, 'himalaya_envelopes', [])
  let ft = getbufvar(origin.bufnr, '&filetype')
  let idx = s:find_envelope_idx(ft, envelopes,
        \ b:himalaya_account, b:himalaya_mailbox, b:himalaya_id)
  if idx < 0
    return {}
  endif
  return #{bufnr: origin.bufnr, ft: ft, idx: idx}
endfunction

" goda_himalaya#envelope#reply_current()/forward_current()'s goda-himalaya-read
" equivalent -- simpler than theirs: this buffer already names exactly
" one message (b:himalaya_account/_mailbox/_id), never a cursor
" position to resolve first.
function! goda_himalaya#read#reply() abort
  if &filetype ==# 'goda-himalaya-read'
    call goda_himalaya#draft#reply(b:himalaya_account, b:himalaya_mailbox, b:himalaya_id)
  endif
endfunction

function! goda_himalaya#read#forward() abort
  if &filetype ==# 'goda-himalaya-read'
    call goda_himalaya#draft#forward(b:himalaya_account, b:himalaya_mailbox, b:himalaya_id)
  endif
endfunction

" Sets ({add} true) or clears ({add} false) flag {iana} on this
" message, server-side, then mirrors the change into its own origin
" list's display right away if it still has one loaded (see
" s:locate_in_origin()) -- the same courtesy mark_seen_locally()-style
" mirroring already gets elsewhere, generalized to any flag via
" goda_himalaya#envelope#mark_flag_locally()/goda_himalaya#mailbox#mark_flag_locally().
" An explicit set/clear, not a toggle, unlike a list buffer's own
" toggle_flag_current(): goda_himalaya#readable()'s own result carries no
" flags at all, so this buffer has nothing of its own to toggle
" against. No-op outside a goda-himalaya-read buffer. Silent (not an error)
" if there is no origin, or this message is no longer loaded there --
" the server-side change itself still went through either way; only
" the immediate local mirroring is skipped, same as any other display
" that simply has not reloaded since.
function! goda_himalaya#read#flag(add, iana) abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  if !goda_himalaya#flag(b:himalaya_account, b:himalaya_mailbox, a:add, [a:iana], [b:himalaya_id])
    return
  endif
  let origin = s:locate_in_origin()
  if empty(origin)
    return
  endif
  if origin.ft ==# 'goda-himalaya-envelope'
    call goda_himalaya#envelope#mark_flag_locally(origin.bufnr, origin.idx, a:iana, a:add)
  elseif origin.ft ==# 'goda-himalaya-mailbox'
    call goda_himalaya#mailbox#mark_flag_locally(origin.bufnr, origin.idx, a:iana, a:add)
  endif
endfunction

" Stages ({stage} true) or unstages ({stage} false) this message in
" its own origin list (see goda_himalaya#envelope#stage_current()/
" goda_himalaya#mailbox#stage_current() for what "staged" means) via
" goda_himalaya#envelope#stage_at()/goda_himalaya#mailbox#stage_at(). Unlike
" flag() above, this is meaningless without an origin -- there being
" no staged set of its own to add this message to otherwise -- so,
" unlike flag(), says so rather than quietly doing nothing.
function! s:stage(stage) abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  let origin = s:locate_in_origin()
  if empty(origin)
    echomsg 'himalaya: no origin list to stage this message in'
    return
  endif
  if origin.ft ==# 'goda-himalaya-envelope'
    call goda_himalaya#envelope#stage_at(origin.bufnr, origin.idx, a:stage)
  elseif origin.ft ==# 'goda-himalaya-mailbox'
    call goda_himalaya#mailbox#stage_at(origin.bufnr, origin.idx, a:stage)
  endif
endfunction

function! goda_himalaya#read#stage() abort
  call s:stage(v:true)
endfunction

function! goda_himalaya#read#unstage() abort
  call s:stage(v:false)
endfunction

" Saves this message's own attachments ({attachment_ids}, all of them
" when empty) to {dir} -- see goda_himalaya#envelope#download_attachments_current()
" for the full doc comment, this is its goda-himalaya-read equivalent.
function! goda_himalaya#read#download_attachments(attachment_ids = [], dir = '') abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  let n = goda_himalaya#download_attachments(b:himalaya_account, b:himalaya_mailbox,
        \ b:himalaya_id, a:attachment_ids, a:dir)
  if n < 0
    return
  endif
  echomsg printf('himalaya: saved %d attachment(s)%s', n,
        \ empty(a:dir) ? '' : ' to ' . a:dir)
endfunction

" goda_himalaya#envelope#download_attachments_prompt()'s equivalent here.
function! goda_himalaya#read#download_attachments_prompt() abort
  let dir = input('Download attachments to (blank: himalaya default): ', '', 'dir')
  redraw | echo
  call goda_himalaya#read#download_attachments([], dir)
endfunction

" goda_himalaya#envelope#open_in_browser_current()'s goda-himalaya-read equivalent.
function! goda_himalaya#read#open_in_browser() abort
  if &filetype ==# 'goda-himalaya-read'
    call goda_himalaya#open_in_browser(b:himalaya_account, b:himalaya_mailbox, b:himalaya_id)
  endif
endfunction

" See goda_himalaya#envelope#actions()'s own doc comment (no keymap hints
" in the labels, for the same reason). No "Move"/"Delete" here --
" goda-himalaya-read has neither concept of its own.
function! goda_himalaya#read#actions() abort
  return [
        \ #{label: 'Reply', Action: {-> goda_himalaya#read#reply()}},
        \ #{label: 'Forward', Action: {-> goda_himalaya#read#forward()}},
        \ #{label: 'Flag', Action: {-> goda_himalaya#read#flag(v:true, 'flagged')}},
        \ #{label: 'Unflag', Action: {-> goda_himalaya#read#flag(v:false, 'flagged')}},
        \ #{label: 'Mark unseen', Action: {-> goda_himalaya#read#flag(v:false, 'seen')}},
        \ #{label: 'Stage', Action: {-> goda_himalaya#read#stage()}},
        \ #{label: 'Unstage', Action: {-> goda_himalaya#read#unstage()}},
        \ #{label: 'Toggle detail view', Action: {-> goda_himalaya#read#toggle_detail()}},
        \ #{label: 'Download attachments', Action: {-> goda_himalaya#read#download_attachments_prompt()}},
        \ #{label: 'Open in browser', Action: {-> goda_himalaya#read#open_in_browser()}},
        \ ]
endfunction

" Closes this read buffer. goda_himalaya#read#open() got here via :edit,
" replacing whatever this window showed before (see its own doc
" comment) -- so a bare :bwipeout! is not enough: wiping the CURRENT
" buffer out of its own window closes that window outright instead of
" reverting it, as soon as another window exists anywhere (confirmed
" empirically; the same quirk goda_himalaya#preview#close_for()'s own doc
" comment already covers). A sibling window (e.g. a preview or search
" split next to this one) is exactly the ordinary case where that
" would otherwise take this window down with it, so this switches the
" window back explicitly FIRST -- an ordinary :buffer, which triggers
" none of that -- to b:himalaya_read_origin's own list buffer and row
" if there is one, else the alternate buffer (same idea, just nothing
" specific to restore a cursor onto). Only once nothing here still
" shows the read buffer does :bwipeout! run, by {bufnr} rather than
" '%' (the current buffer has already changed by then). No-op outside
" a goda-himalaya-read buffer.
function! goda_himalaya#read#close() abort
  if &filetype !=# 'goda-himalaya-read'
    return
  endif
  let origin = get(b:, 'himalaya_read_origin', {})
  let bufnr = bufnr('%')
  if !empty(origin) && bufexists(origin.bufnr)
    execute 'buffer' origin.bufnr
    call cursor(origin.idx + 1, 1)
  else
    let alt = bufnr('#')
    if alt !=# -1 && alt !=# bufnr && bufexists(alt)
      execute 'buffer' alt
    endif
  endif
  execute 'bwipeout!' bufnr
endfunction

function! s:set_lines(lines) abort
  setlocal modifiable
  silent %delete _
  call append(0, a:lines)
  silent $delete _
  setlocal nomodifiable
  let &l:modified = 0
  call cursor(1, 1)
endfunction
