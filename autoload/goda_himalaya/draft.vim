" The draft/compose buffer: a plain, directly-editable buffer (no $EDITOR
" shell-out, no separate modal composer widget), filetype
" goda-himalaya-compose. Defines no keymaps; bind goda_himalaya#draft#send()/
" save()/discard() yourself.
"
" The buffer holds the draft's VALUES only:
"
"        To: alice@example.com          line: alice@example.com
"        Cc:                            line: (empty)
"       Bcc:                            line: (empty)
"   Subject: Re: hello                  line: Re: hello
"   ──────────────────────────          (no line)
"   > quoted...                         line: > quoted...
"
" The labels are virtual text at the start of each field's line (an
" inline extmark on Neovim, a text property on Vim) and the rule above the
" body a virtual line, so none of them can be edited or deleted. A line
" opened under a field (o, or <CR> in it) continues that field, e.g. a
" long To list over several lines. From is shown in the header's tag
" only: it is never read back on send (the account's own identity is
" always the sender).
"
" Edits that would break this structure -- deleting a field's line,
" joining two fields, deleting the header line in 'buffer' header mode --
" are undone at once, with a message: s:check() runs after every change.
" Deleting the whole body just leaves an empty one. The structure is kept
" per undo state (b:himalaya_draft_layouts), so undo and redo bring the
" labels back to where they were.
"
" The draft is laid out from, and read back into, the Go side's own text
" format (draft.go, via goda_himalaya#format_draft()/goda_himalaya#parse_draft()):
" s:draft_lines() rebuilds the "Name: value" lines from the labels'
" positions.
"
" Fetching the draft (a reply's quote needs the source message), sending
" and saving all run in the background, the header saying so; the buffer
" cannot be edited while a send or save is in flight, so that nothing
" typed meanwhile is lost with it.
"
" Buffer-local state: b:himalaya_account, b:himalaya_draft_mode
" ('compose'|'reply'|'forward'), b:himalaya_draft_source_id and
" b:himalaya_draft_source_mailbox (reply/forward only, '' for compose),
" b:himalaya_draft_ready (the draft has been laid in), b:himalaya_draft_snapshot
" (the last valid state, what a breaking edit is undone to),
" b:himalaya_draft_layouts (undo sequence number -> where the fields were).

let s:fields = ['to', 'cc', 'bcc', 'subject']
let s:labels = #{to: 'To', cc: 'Cc', bcc: 'Bcc', subject: 'Subject'}
let s:width = max(map(values(s:labels), {_, l -> len(l)}))
let s:ns = has('nvim') ? nvim_create_namespace('goda_himalaya_draft') : 0
let s:pad_ns = has('nvim') ? nvim_create_namespace('goda_himalaya_draft_pad') : 0
let s:prop_prefix = 'goda_himalaya_draft_'

function! s:label(field) abort
  return printf('%*s: ', s:width, s:labels[a:field])
endfunction

function! s:rule() abort
  return repeat('─', 200)
endfunction

"   GodaHimalayaDraftLabel      the field labels (default: linked to Label)
"   GodaHimalayaDraftSeparator  the rule above the body (default: NonText)
function! s:define() abort
  highlight default link GodaHimalayaDraftLabel Label
  highlight default link GodaHimalayaDraftSeparator NonText
  if has('nvim')
    return
  endif
  for name in s:fields + ['pad']
    if empty(prop_type_get(s:prop_prefix . name))
      " start_incl: text typed at the very start of the line goes after
      " the label, not before it.
      call prop_type_add(s:prop_prefix . name, #{highlight: 'GodaHimalayaDraftLabel', start_incl: 1})
    endif
  endfor
  if empty(prop_type_get(s:prop_prefix . 'body'))
    call prop_type_add(s:prop_prefix . 'body', #{highlight: 'GodaHimalayaDraftSeparator'})
  endif
endfunction

" Draws the labels and the rule at {rows} ({to, cc, bcc, subject, body}:
" each field's first line and the body's) in {bufnr}, replacing any.
function! s:place(bufnr, rows) abort
  call s:define()
  if has('nvim')
    call nvim_buf_clear_namespace(a:bufnr, s:ns, 0, -1)
    for i in range(len(s:fields))
      let field = s:fields[i]
      " right_gravity off: text typed at the very start of the line goes
      " after the label, not before it.
      call nvim_buf_set_extmark(a:bufnr, s:ns, a:rows[field] - 1, 0, #{id: i + 1,
            \ virt_text: [[s:label(field), 'GodaHimalayaDraftLabel']],
            \ virt_text_pos: 'inline', right_gravity: v:false})
    endfor
    call nvim_buf_set_extmark(a:bufnr, s:ns, a:rows.body - 1, 0, #{id: len(s:fields) + 1,
          \ virt_lines: [[[s:rule(), 'GodaHimalayaDraftSeparator']]],
          \ virt_lines_above: v:true, right_gravity: v:false})
  else
    for name in s:fields + ['body']
      silent! call prop_remove(#{type: s:prop_prefix . name, bufnr: a:bufnr, all: 1})
    endfor
    for field in s:fields
      call prop_add(a:rows[field], 1, #{type: s:prop_prefix . field, bufnr: a:bufnr,
            \ text: s:label(field)})
    endfor
    call prop_add(a:rows.body, 0, #{type: s:prop_prefix . 'body', bufnr: a:bufnr,
          \ text: s:rule(), text_align: 'above', text_wrap: 'truncate'})
  endif
  call s:pad(a:bufnr, a:rows)
endfunction

" Indents a field's continuation lines to line up with its value.
function! s:pad(bufnr, rows) abort
  let firsts = map(copy(s:fields), {_, f -> a:rows[f]})
  let pad = repeat(' ', s:width + 2)
  if has('nvim')
    call nvim_buf_clear_namespace(a:bufnr, s:pad_ns, 0, -1)
  else
    silent! call prop_remove(#{type: s:prop_prefix . 'pad', bufnr: a:bufnr, all: 1})
  endif
  for lnum in range(a:rows.to + 1, a:rows.body - 1)
    if index(firsts, lnum) >= 0
      continue
    endif
    if has('nvim')
      call nvim_buf_set_extmark(a:bufnr, s:pad_ns, lnum - 1, 0, #{
            \ virt_text: [[pad, 'GodaHimalayaDraftLabel']],
            \ virt_text_pos: 'inline', right_gravity: v:false})
    else
      call prop_add(lnum, 1, #{type: s:prop_prefix . 'pad', bufnr: a:bufnr, text: pad})
    endif
  endfor
endfunction

" Where the labels and the rule are now: {name: [lnum, col]}, col 1-based
" (the rule's is meaningless); a name missing if it is gone (Vim drops a
" text property with its line), and v:null for the whole result if one is
" there twice.
function! s:positions(bufnr) abort
  let pos = {}
  if has('nvim')
    for i in range(len(s:fields) + 1)
      let name = i < len(s:fields) ? s:fields[i] : 'body'
      let mark = nvim_buf_get_extmark_by_id(a:bufnr, s:ns, i + 1, {})
      if !empty(mark)
        let pos[name] = [mark[0] + 1, mark[1] + 1]
      endif
    endfor
    return pos
  endif
  let types = map(s:fields + ['body'], {_, n -> s:prop_prefix . n})
  for prop in prop_list(1, #{bufnr: a:bufnr, end_lnum: -1, types: types})
    let name = prop.type[len(s:prop_prefix) :]
    if has_key(pos, name)
      return v:null
    endif
    let pos[name] = [prop.lnum, prop.col]
  endfor
  return pos
endfunction

" 'ok' if {pos} is a whole, ordered structure; 'body' if only the rule is
" lost or out of place (the body was deleted); 'bad' otherwise.
function! s:validate(bufnr, pos) abort
  if a:pos is v:null
    return 'bad'
  endif
  let h = goda_himalaya#header#lines()
  if h > 0 && get(getbufline(a:bufnr, 1), 0, v:null) isnot#
        \ goda_himalaya#header#text(goda_himalaya#header#tag(a:bufnr))
    return 'bad'
  endif
  let prev = h
  for field in s:fields
    let p = get(a:pos, field, [])
    if empty(p) || p[1] !=# 1 || p[0] <= prev || (field ==# 'to' && p[0] !=# h + 1)
      return 'bad'
    endif
    let prev = p[0]
  endfor
  let body = get(a:pos, 'body', [])
  if empty(body) || body[0] <= prev || body[0] > len(getbufline(a:bufnr, 1, '$'))
    return 'body'
  endif
  return 'ok'
endfunction

" The field line {lnum} of {bufnr} belongs to: 'to', 'cc', 'bcc',
" 'subject', or 'body' past the rule; '' above the fields (the header
" line) or when the structure is broken.
function! s:field_at(bufnr, lnum) abort
  let pos = s:positions(a:bufnr)
  if pos is v:null
    return ''
  endif
  let rows = s:rows(pos)
  if has_key(rows, 'body') && a:lnum >= rows.body
    return 'body'
  endif
  let found = ''
  let at = 0
  for field in s:fields
    let row = get(rows, field, 0)
    if row > at && row <= a:lnum
      let [found, at] = [field, row]
    endif
  endfor
  return found
endfunction

" The address fields, where a recipient is completed.
let s:address_fields = ['to', 'cc', 'bcc']

" Where the address being typed starts in {input}, the text of line
" {lnum} before the cursor (a 0-based byte index): past the last comma
" and the blanks after it. -1 when the cursor is not in an address field
" of the current buffer, a compose buffer.
function! s:address_start(lnum, input) abort
  if &filetype !=# 'goda-himalaya-compose'
        \ || index(s:address_fields, s:field_at(bufnr('%'), a:lnum)) < 0
    return -1
  endif
  return len(matchstr(a:input, '^\%(.*,\)\=\s*'))
endfunction

" The addresses in the address fields of the current buffer, a compose
" buffer, lowercased: every run of address text with an "@" in it, so
" one's display name and angle brackets are left out.
function! s:addresses_present() abort
  let pos = s:positions(bufnr('%'))
  let rows = pos is v:null ? {} : s:rows(pos)
  if !has_key(rows, 'to') || !has_key(rows, 'subject')
    return []
  endif
  " The address fields are the lines from To's first to Subject's.
  let text = tolower(join(getline(rows.to, rows.subject - 1), ','))
  return filter(split(text, '[[:space:]<>,;:"()[\]]\+'), 'stridx(v:val, "@") >= 0')
endfunction

" Completion items for a recipient starting with {base}, as Vim's
" complete-items: goda_himalaya#contacts()'s answer, less the addresses
" already in the address fields, each {word} the header text, {menu} how
" often one wrote to it ("sent N") and {info} the address and the counts.
function! s:address_items(base) abort
  let found = goda_himalaya#contacts(a:base)
  let present = s:addresses_present()
  let items = []
  for c in get(found, 'contacts', [])
    if index(present, tolower(c.address)) >= 0
      continue
    endif
    call add(items, #{word: c.word, abbr: c.word,
          \ menu: c.sentTo > 0 ? 'sent ' . c.sentTo : '',
          \ info: printf("%s\nwritten to %d, seen %d", c.address, c.sentTo, c.seen),
          \ dup: 1})
  endfor
  return #{items: items, complete: get(found, 'complete', v:true)}
endfunction

" 'omnifunc' of a compose buffer: completes a recipient in the To, Cc
" and Bcc fields from the addresses of the full-text index's mail (see
" goda_himalaya#contacts()); nothing anywhere else.
function! goda_himalaya#draft#omnifunc(findstart, base) abort
  if a:findstart
    " strpart(), not [: col - 2]: at column 1 that index is -1, the whole
    " line.
    let start = s:address_start(line('.'), strpart(getline('.'), 0, col('.') - 1))
    return start < 0 ? -3 : start
  endif
  return s:address_items(a:base).items
endfunction

" The same for a completion plugin: for line {lnum} of the current buffer
" and {input}, its text before the cursor, a dict {start, items,
" complete}: {start} the 0-based byte index in {input} the completed
" text replaces from (-1 when there is nothing to complete there), and
" {items} and {complete} as s:address_items() has them. goda-cmp's
" "himalaya" source (ext/source/himalaya) calls this.
function! goda_himalaya#draft#complete_addresses(lnum, input) abort
  let start = s:address_start(a:lnum, a:input)
  if start < 0
    return #{start: -1, items: [], complete: v:true}
  endif
  return extend(#{start: start}, s:address_items(a:input[start :]))
endfunction

function! s:rows(pos) abort
  let rows = {}
  for [name, p] in items(a:pos)
    let rows[name] = p[0]
  endfor
  return rows
endfunction

function! s:hash(bufnr) abort
  return sha256(join(getbufline(a:bufnr, 1, '$'), "\n"))
endfunction

" Runs after every change to the current (compose) buffer: keeps the
" structure whole (see the file header).
function! s:check() abort
  if !get(b:, 'himalaya_draft_ready', v:false)
    return
  endif
  let bufnr = bufnr('%')
  let pos = s:positions(bufnr)
  let state = s:validate(bufnr, pos)
  if state ==# 'bad'
    " Undo/redo back to a state seen before: put the labels back where
    " they were in it.
    let known = get(b:himalaya_draft_layouts, undotree().seq_cur, {})
    if !empty(known) && known.hash ==# s:hash(bufnr)
      call s:place(bufnr, known.rows)
      if goda_himalaya#header#lines() > 0
        call goda_himalaya#header#draw(bufnr)
      endif
      let pos = s:positions(bufnr)
      let state = s:validate(bufnr, pos)
    endif
  endif
  if state ==# 'bad'
    call s:revert()
    return
  endif
  let rows = s:rows(pos)
  if state ==# 'body'
    let body = b:himalaya_draft_snapshot.rows.body
    if body <= rows.subject || body > line('$')
      call append('$', '')
      let body = line('$')
    endif
    let rows.body = body
    call s:place(bufnr, rows)
  else
    call s:pad(bufnr, rows)
  endif
  call s:remember(bufnr, rows)
endfunction

function! s:remember(bufnr, rows) abort
  let b:himalaya_draft_layouts[undotree().seq_cur] = #{rows: copy(a:rows), hash: s:hash(a:bufnr)}
  let b:himalaya_draft_snapshot = #{lines: getline(1, '$'), rows: copy(a:rows), cursor: getcurpos()}
endfunction

" Undoes the change that broke the structure, by going back to the last
" valid state -- joined to that change's own undo step, so that undo never
" stops at the broken state in between.
function! s:revert() abort
  let snapshot = b:himalaya_draft_snapshot
  let bufnr = bufnr('%')
  try
    undojoin
  catch
  endtry
  silent! call deletebufline(bufnr, 1, '$')
  call setline(1, snapshot.lines)
  call s:place(bufnr, snapshot.rows)
  if goda_himalaya#header#lines() > 0
    call goda_himalaya#header#draw(bufnr)
  endif
  call setpos('.', snapshot.cursor)
  echohl WarningMsg
  echo 'himalaya: the To, Cc, Bcc and Subject lines can be edited but not removed or joined'
  echohl None
endfunction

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

" This buffer's draft in draft.go's own text format: "Name: value" lines,
" a field's continuation lines indented under it, a blank line, the body.
function! s:draft_lines() abort
  call s:check()
  let rows = s:rows(s:positions(bufnr('%')))
  let lines = getline(1, '$')
  let out = []
  let ends = map(copy(s:fields[1 :]), {_, f -> rows[f]}) + [rows.body]
  for i in range(len(s:fields))
    let field = s:fields[i]
    call add(out, s:labels[field] . ': ' . lines[rows[field] - 1])
    for line in lines[rows[field] : ends[i] - 2]
      " A blank one would read as the end of the headers.
      if line =~# '\S'
        call add(out, ' ' . trim(line))
      endif
    endfor
  endfor
  return out + [''] + lines[rows.body - 1 :]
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
  let b:himalaya_draft_ready = v:false
  let b:himalaya_draft_layouts = {}
  let b:himalaya_header_tag = s:tag(a:account, a:mode, a:mailbox, '')
  augroup goda_himalaya_draft
    autocmd! * <buffer>
    autocmd TextChanged,TextChangedI <buffer> call s:check()
  augroup END
  setlocal omnifunc=goda_himalaya#draft#omnifunc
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
  " draft.go's own layout: "Name: value" header lines, then the body from
  " layout.bodyLine on.
  let values = {}
  for line in layout.lines[: layout.bodyLine - 2]
    let m = matchlist(line, '^\(\a\+\): \?\(.*\)$')
    if !empty(m)
      let values[tolower(m[1])] = m[2]
    endif
  endfor
  let body = layout.lines[layout.bodyLine - 1 :]
  let h = goda_himalaya#header#lines()
  let rows = #{body: h + len(s:fields) + 1}
  for i in range(len(s:fields))
    let rows[s:fields[i]] = h + i + 1
  endfor
  call setbufvar(a:bufnr, 'himalaya_header_tag', s:tag(getbufvar(a:bufnr, 'himalaya_account'),
        \ getbufvar(a:bufnr, 'himalaya_draft_mode'), getbufvar(a:bufnr, 'himalaya_draft_source_mailbox'),
        \ get(values, 'from', '')))
  " Laid in with undo off, so that undoing edits stops at the draft as it
  " was prepared rather than going back to an empty buffer.
  let undolevels = getbufvar(a:bufnr, '&undolevels')
  call setbufvar(a:bufnr, '&undolevels', -1)
  call goda_himalaya#header#replace(a:bufnr,
        \ map(copy(s:fields), {_, f -> get(values, f, '')}) + (empty(body) ? [''] : body))
  call setbufvar(a:bufnr, '&undolevels', undolevels)
  call s:place(a:bufnr, rows)
  call setbufvar(a:bufnr, '&modifiable', 1)
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, printf('call cursor(%d, 1)', rows.body))
  endfor
  let wins = win_findbuf(a:bufnr)
  if !empty(wins)
    call win_execute(wins[0], 'call s:start_checking()')
  endif
  " A plain `User` autocmd (a listener reads b:himalaya_account/
  " _draft_mode itself, no payload), the compose/reply/forward
  " equivalent of goda-himalaya-envelope's own GodaHimalaya:EnvelopesListed. Not
  " fired when preparing the draft failed: nothing was actually opened
  " in that case.
  for winid in win_findbuf(a:bufnr)[: 0]
    call win_execute(winid, 'call s:fire_compose_opened()')
  endfor
endfunction

" Run in a window showing the compose buffer, once its draft is laid in.
function! s:start_checking() abort
  let b:himalaya_draft_ready = v:true
  call s:remember(bufnr('%'), s:rows(s:positions(bufnr('%'))))
endfunction

" The header tag of a {mode} draft for {account} ({mailbox} the source's,
" for a reply or forward), from {from} once that is known.
function! s:tag(account, mode, mailbox, from) abort
  let kind = a:mode ==# 'compose' ? 'New message' : a:mode ==# 'reply' ? 'Reply' : 'Forward'
  return kind . '  ' . (empty(a:account) ? '(default account)' : goda_himalaya#account_label(a:account))
        \ . (empty(a:mailbox) ? '' : '/' . a:mailbox)
        \ . (empty(a:from) ? '' : '  from: ' . a:from)
endfunction

function! s:fire_compose_opened() abort
  if exists('#User#GodaHimalaya:ComposeOpened')
    doautocmd <nomodeline> User GodaHimalaya:ComposeOpened
  endif
endfunction
