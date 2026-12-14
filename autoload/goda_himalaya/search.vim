" An interactive query builder for himalaya's own envelope search query
" language (`himalaya envelope search --help`): a small, directly-
" editable form -- one labeled line per field, "label: value" -- opened
" as a split below a goda-himalaya-envelope buffer. goda_himalaya#search#submit()
" builds a query from whatever fields are non-empty (see its own doc
" comment for exactly how) and runs it in the background
" (goda_himalaya#search_async(): himalaya's own search has no bound on how
" long it takes against a slow backend, so this never blocks), showing
" an animated placeholder in that buffer meanwhile and, once it lands,
" pushing the result into it in place (goda_himalaya#envelope#show_results()),
" the same list view the form was opened from; the form itself stays
" open afterward, so adjusting a field and submitting again is the
" normal way to refine a search, not a thing to reopen for.
"
" This plugin opens no window of its own for this either (see
" goda-himalaya-account-picker's own file header); wrap goda_himalaya#search#render()
" in whatever split you like, e.g.:
"
"   function! s:open_search_window() abort
"     let target = win_getid()
"     let account = b:himalaya_account
"     let mailbox = b:himalaya_mailbox
"     botright 10 new
"     call goda_himalaya#search#render(account, mailbox, target)
"   endfunction
"
" Deliberately scoped to one (account, mailbox) at a time, the same
" thing goda_himalaya#search_async() itself searches: a goda-himalaya-mailbox
" buffer's own merged view has no single (account, mailbox) a search
" like this could run against, so this is only ever opened from a
" goda-himalaya-envelope buffer. One field per value only (no "from alice or
" from bob"), and no "or"/"not"/grouping of its own through the labeled
" fields -- himalaya's own query language supports all of that
" (parentheses, `and`/`or`/`not`), just not through label fields; the
" "QUERY" field (see goda_himalaya#search#build_query()) is exactly an escape
" hatch for that: whatever is typed there is used completely verbatim as
" the query, ignoring every other field.
"
" One independent search buffer per target (the goda-himalaya-envelope
" buffer this search belongs to) -- never a single one shared across
" every goda-himalaya-envelope buffer: opening a search for a different
" list view must never steal this one's own search window away from
" it (see goda_himalaya#search#render()'s own doc comment).
"
" Buffer-local state, on the SEARCH buffer: b:himalaya_search_account/
" _mailbox (what goda_himalaya#search#submit() searches), b:himalaya_search_target
" (the window id of the goda-himalaya-envelope buffer it pushes results
" into), b:himalaya_search_target_bufnr (that window's own buffer at
" render() time, re-checked at submit() time -- see submit()'s own doc
" comment).
" Buffer-local state, on the TARGET (goda-himalaya-envelope) buffer, the
" reverse pointer: b:himalaya_search_winid (re-validated with
" win_id2win() everywhere rather than trusted on its mere existence,
" same as b:himalaya_preview_winid -- see autoload/goda_himalaya/preview.vim).
" ftplugin/goda-himalaya-envelope.vim's own BufWipeout/BufDelete autocmd
" closes it (goda_himalaya#search#close_for()) once the target buffer
" itself is genuinely gone, not merely hidden.

" The form's own fields, top to bottom, lowercase so each one doubles as
" the exact keyword goda_himalaya#search#build_query() writes into the query
" it builds (no tolower() needed there) -- except "QUERY", deliberately
" uppercase: it is not a filter clause like the rest (a non-empty value
" there is the complete, literal query, read instead of, not combined
" with, every other field -- see build_query()), and its label is never
" itself written into the built query, so nothing is lost by setting it
" apart from the rest this way. "order by" is also not a filter clause,
" but stays lowercase: unlike QUERY, its own value (e.g. "date desc")
" does get written verbatim into the built query, right after the
" literal word "order by".
let s:fields = ['order by', 'subject', 'from', 'to', 'body', 'flag', 'date', 'after', 'QUERY']

" Every field label is right-padded to this width (the longest one,
" "order by") so their colons all line up in one column, e.g.:
"   order by:
"    subject:
"        from:
let s:field_width = max(map(copy(s:fields), {_, f -> len(f)}))

" Ghost-text hints (see s:refresh_ghost_text()) for fields whose own
" value is one of a limited set of words, or a fixed format, rather
" than free text -- subject/from/to/body get none, there being nothing
" narrower than "any text" to hint at.
let s:field_hints = {
      \ 'order by': 'date|from|to|subject [asc|desc]',
      \ 'flag': 'seen|answered|flagged|draft',
      \ 'date': 'yyyy-mm-dd',
      \ 'after': 'yyyy-mm-dd',
      \ 'QUERY': 'raw query, used as-is in place of every field above',
      \ }

" {field}'s own placeholder line: right-padded label, a colon, then a
" single space to type the value after.
function! s:field_line(field) abort
  return repeat(' ', s:field_width - len(a:field)) . a:field . ': '
endfunction

let s:ghost_ns = 0

function! s:ghost_namespace() abort
  if s:ghost_ns ==# 0
    let s:ghost_ns = nvim_create_namespace('himalaya_search_ghost')
  endif
  return s:ghost_ns
endfunction

" Redraws every field's own ghost-text hint: shown right after "label:"
" (with exactly one space in between, whether or not the field's own
" placeholder line already ends in one -- see virt_text_win_col below)
" whenever that field's own value is still empty, cleared the moment
" the user types anything there. Neovim only (extmarks); a silent
" no-op on plain Vim, which simply shows no hint.
function! s:refresh_ghost_text() abort
  if !has('nvim')
    return
  endif
  let ns = s:ghost_namespace()
  call nvim_buf_clear_namespace(0, ns, 0, -1)
  for lnum in range(1, line('$'))
    let line = getline(lnum)
    let m = matchlist(line, '^\s*\([[:alpha:] ]\+\):\s*\(.*\)$')
    if empty(m) || !has_key(s:field_hints, m[1]) || !empty(m[2])
      continue
    endif
    " virt_text_win_col, not virt_text_pos: 'eol' -- 'eol' places its
    " own single space of padding before the text regardless of what
    " the line itself already ends in, which would stack with this
    " line's own trailing space (one space) into two. Placing it by
    " exact column instead gives exactly one, matching a real typed
    " value's own spacing ("label: value").
    let col = strdisplaywidth(line) + (line =~# '\s$' ? 0 : 1)
    call nvim_buf_set_extmark(0, ns, lnum - 1, 0, #{
          \ virt_text: [[s:field_hints[m[1]], 'Comment']],
          \ virt_text_win_col: col,
          \ })
  endfor
endfunction

" (Re-)opens the search form (bufname goda-himalaya://search/<target's own
" bufnr>; bufhidden=wipe, see ftplugin/goda-himalaya-search.vim) for
" {account}/{mailbox}, pushing goda_himalaya#search#submit()'s own results
" into {target} (a window id, the goda-himalaya-envelope buffer this search
" belongs to). Prefills every field blank on a truly fresh buffer, and
" also when {account}/{mailbox} differ from whatever this same
" still-open buffer last targeted (there being little reason to keep a
" query typed for one mailbox around for another); re-rendering for
" the same one keeps whatever the user already typed, that being the
" normal way to refine a search rather than a reason to reopen this.
" The cursor starts at the end of the subject field.
"
" Also sets b:himalaya_search_winid back onto {target}'s own buffer
" (to this window): see the file header for why this exists (one
" search per target, found again later rather than created a second
" time) and for its own BufWipeout/BufDelete-driven cleanup.
function! goda_himalaya#search#render(account, mailbox, target) abort
  let target_bufnr = winbufnr(a:target)
  let bufname = printf('goda-himalaya://search/%d', target_bufnr)
  " Anchored (^...$): bufnr() falls back to a substring match with no
  " exact one (see :help bufname()), and e.g. "goda-himalaya://search/4" is
  " itself a substring of "goda-himalaya://search/42" -- two different
  " target buffers' own search forms, now that each target gets its
  " own by bufnr -- which would otherwise get mistaken for each other.
  let bufnr = bufnr('^' . bufname . '$')
  let fresh = bufnr ==# -1
  " Blanking the fields on a plain re-render (e.g. this same target's
  " own search window reused for a different mailbox -- its own
  " account/mailbox can change independently of its target bufnr, e.g.
  " the account picker swapped a different mailbox into the very same window
  " and buffer object) too, not only a truly fresh buffer: a query
  " typed for one mailbox is unlikely to make sense carried over to
  " another, unlike re-rendering for the *same* one, which is the
  " normal way to refine a search and must keep it.
  let same_context = !fresh && getbufvar(bufnr, 'himalaya_search_account', '') ==# a:account
        \ && getbufvar(bufnr, 'himalaya_search_mailbox', '') ==# a:mailbox
  if fresh
    execute 'edit' fnameescape(bufname)
  else
    execute 'buffer' bufnr
  endif
  setlocal filetype=goda-himalaya-search
  let b:himalaya_search_account = a:account
  let b:himalaya_search_mailbox = a:mailbox
  let b:himalaya_search_target = a:target
  " goda_himalaya#search#submit() re-checks this against winbufnr(target) at
  " submit time, to notice the target window having since been reused
  " for a wholly different buffer (e.g. the account picker opened something
  " else into it) rather than blindly writing a search result (and
  " b:himalaya_load_more_request_id) into whatever buffer happens to be
  " there by then.
  let b:himalaya_search_target_bufnr = target_bufnr
  call setbufvar(target_bufnr, 'himalaya_search_winid', win_getid())
  if !same_context
    " %delete first: setline() only overwrites lines 1..len(fields),
    " leaving any further ones (e.g. the user appended one by hand)
    " sitting below the form untouched otherwise.
    silent %delete _
    call setline(1, map(copy(s:fields), {_, f -> s:field_line(f)}))
    setlocal nomodified
  endif
  augroup himalaya_search_ghost
    autocmd! * <buffer>
    autocmd TextChanged,TextChangedI,InsertLeave <buffer> call s:refresh_ghost_text()
  augroup END
  call s:refresh_ghost_text()
  call cursor(2, len(getline(2)) + 1)
endfunction

" Closes {bufnr}'s own attached search window, if it has one open --
" meant for ftplugin/goda-himalaya-envelope.vim's own BufWipeout/BufDelete
" autocmd, so a search form never outlives the goda-himalaya-envelope list
" view it belongs to (bufhidden=hide means merely switching away from,
" or hiding, {bufnr} leaves it -- and so this -- alone; only it
" actually being wiped or deleted should take the search form down
" with it).
" See autoload/goda_himalaya/preview.vim's own close_for() doc comment for
" why this is a try/catch(/enew) rather than a plain :close: wiping
" {bufnr} out of its own window already closes that window on its
" own, which can leave this search window as the only one left in its
" tab -- Vim refuses to close a tab's very last window (E444).
function! goda_himalaya#search#close_for(bufnr) abort
  let winid = getbufvar(a:bufnr, 'himalaya_search_winid', 0)
  if win_id2win(winid) ==# 0
    return
  endif
  " See goda_himalaya#preview#close_for()'s own comment: BufDelete and
  " BufWipeout both fire for one :bwipeout, so this runs twice per
  " buffer destruction, and clearing the bufvar right away keeps the
  " second call from re-:enew-ing the same window and abandoning the
  " first :enew's own buffer.
  call setbufvar(a:bufnr, 'himalaya_search_winid', 0)
  try
    call win_execute(winid, 'close')
  catch /E444:/
    call win_execute(winid, 'enew')
  endtry
endfunction

" {value}, double-quoted (any literal double quote inside escaped) if
" it needs it to survive as himalaya's own query grammar's idea of one
" word, else exactly as given. himalaya's own query grammar takes an
" unquoted pattern as exactly one word (confirmed against the real
" CLI: `subject hello world` fails to parse, `subject "hello world"`
" does not), so this quotes whenever {value} contains whitespace (a
" multi-word value), a literal double quote (unquoted, a lone `"`
" cannot parse at all), or is itself one of the grammar's own bareword
" keywords ("and"/"or"/"not") or contains a paren -- any of which would
" otherwise either fail to parse or be mistaken for the grammar's own
" syntax rather than the literal pattern typed. A value already wrapped
" in quotes start-to-end (a power user typing one directly) is left
" alone; one that merely starts and ends with a quote while containing
" more outside that first/last pair (e.g. two quoted words typed side
" by side) is not reliably distinguishable from a single already-quoted
" value through a regex alone, and is left to fail at himalaya's own
" parser the same as typing it directly into its CLI would.
function! s:quote_value(value) abort
  if a:value =~# '^".*"$'
    return a:value
  endif
  if a:value =~# '\s' || a:value =~# '"' || a:value =~# '[()]'
        \ || a:value =~? '^\%(and\|or\|not\)$'
    return '"' . substitute(a:value, '"', '\\"', 'g') . '"'
  endif
  return a:value
endfunction

" Builds a himalaya envelope-search query from this buffer's own
" fields. If "QUERY" is non-empty, it IS the query, verbatim, exactly
" as typed -- every other field is ignored outright rather than
" combined with it (see the file header comment for why). Otherwise,
" every non-empty field among subject/from/to/body/flag/date/after
" becomes its own clause (subject/from/to/body's value quoted by
" s:quote_value(), flag/date/after's used verbatim -- each is already a
" single keyword/date, per the ghost text), all joined with "and", each
" one reusing its own field label directly as the clause keyword (the
" fields are already lowercase, matching himalaya's own grammar one for
" one). Order by, if non-empty, is appended at the very end as "order
" by <value>", confirmed against the real CLI to always belong there
" (himalaya rejects it anywhere else, e.g. before a filter clause or
" joined with "and"). Blank fields are skipped outright; a wholly blank
" form builds the empty string, which goda_himalaya#search_async() takes to
" mean "everything in this mailbox", the same as a plain list.
function! goda_himalaya#search#build_query() abort
  let clauses = []
  let order_by = ''
  for lnum in range(1, line('$'))
    let m = matchlist(getline(lnum), '^\s*\([[:alpha:] ]\+\):\s*\(.*\)$')
    if empty(m)
      continue
    endif
    let label = m[1]
    let value = trim(m[2])
    if empty(value)
      continue
    endif
    if label ==# 'QUERY'
      return value
    elseif label ==# 'order by'
      let order_by = value
    elseif index(['subject', 'from', 'to', 'body'], label) >= 0
      call add(clauses, label . ' ' . s:quote_value(value))
    elseif index(['flag', 'date', 'after'], label) >= 0
      call add(clauses, label . ' ' . value)
    endif
  endfor
  let query = join(clauses, ' and ')
  return empty(order_by) ? query : trim(query . ' order by ' . order_by)
endfunction

" Builds this form's own query (goda_himalaya#search#build_query()) and
" starts it in the background (goda_himalaya#search_async(), no bound on
" how long it takes against a slow backend), showing an animated
" placeholder (goda_himalaya#envelope#show_loading()) in
" b:himalaya_search_target's own goda-himalaya-envelope buffer meanwhile.
" Once it lands, pushes the result into that buffer in place
" (goda_himalaya#envelope#show_results()), or, on failure, replaces the
" placeholder with the error instead (goda_himalaya#spinner#fail()). No-op,
" with a message, if that window is no longer there (e.g. closed while
" this form stayed open) -- checked again when the result actually
" comes back, in case it closed only after this was already in flight.
" Reuses that buffer's own b:himalaya_load_more_request_id (bumping it
" here, before starting, the same way goda_himalaya#envelope#reload() bumps
" it before its own fetch) to recognize a stale answer: one for a
" buffer already gone, or superseded by a reload, a load-more, or
" another search started after this one -- discarded the same way
" goda_himalaya#envelope#_more_loaded() already discards its own.  Leaves
" this form open either way.
function! goda_himalaya#search#submit() abort
  let target = b:himalaya_search_target
  " getwininfo(), not win_id2win(): the latter only ever looks at the
  " current tab page, so a target window reused from a different tab
  " (the user's own config may reuse a search window across tabs)
  " would wrongly report "gone" even though win_gotoid() below can in
  " fact still reach it.
  if empty(getwininfo(target))
    echomsg 'himalaya: search target window is gone'
    return
  endif
  if winbufnr(target) !=# get(b:, 'himalaya_search_target_bufnr', -1)
    " The window is still there, but no longer showing the same buffer
    " goda_himalaya#search#render() last pointed this form at (e.g. the
    " account-picker opened a different mailbox into it meanwhile): writing a
    " search result into whatever happens to be there now would apply
    " this account/mailbox's own ids against an unrelated buffer's own.
    echomsg 'himalaya: search target window no longer shows the mailbox this search is for'
    return
  endif
  let query = goda_himalaya#search#build_query()
  let account = b:himalaya_search_account
  let mailbox = b:himalaya_search_mailbox
  let here = win_getid()
  call win_gotoid(target)
  let bufnr = bufnr('%')
  " goda_himalaya#envelope#invalidate_inflight(), not a direct bump of
  " b:himalaya_load_more_request_id: that counter and
  " b:himalaya_loading_more both belong to envelope.vim's own bufnr-keyed
  " bookkeeping (see its own file header), not something this file
  " should reach into and rebuild inline -- this goes through its
  " public API instead, same as goda_himalaya#envelope#show_results_bufnr()
  " below (goda_himalaya#search#_result_loaded()'s own call into it) already
  " does for everything else this writes into the target buffer.
  call goda_himalaya#envelope#invalidate_inflight(bufnr)
  let request_id = b:himalaya_load_more_request_id
  " For goda_himalaya#envelope#refresh_current_page()'s own s:refresh_search()
  " to re-run this exact query later, after a mutating action on one of
  " this search's own result rows -- see that function's own comment.
  let b:himalaya_search_query = query
  call goda_himalaya#envelope#show_loading(printf('searching %s/%s...', account, mailbox))
  call win_gotoid(here)
  let token = #{bufnr: bufnr, requestId: request_id}
  if !goda_himalaya#search_async('goda_himalaya#search#_result_loaded', token, account, mailbox, query)
    echomsg 'himalaya: could not start the search'
    call goda_himalaya#spinner#fail(bufnr, 'himalaya', 'could not start the search')
  endif
endfunction

" goda_himalaya#search_async()'s own callback. {token} is exactly what
" goda_himalaya#search#submit() passed: {bufnr, requestId}. Discarded as
" stale (not applied) if {bufnr} is no longer a real buffer, or its
" b:himalaya_load_more_request_id has moved on by the time this runs
" (see goda_himalaya#search#submit()'s own doc comment for why).
function! goda_himalaya#search#_result_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr) || getbufvar(bufnr, 'himalaya_load_more_request_id', -1) !=# a:token.requestId
    return
  endif
  if !empty(get(a:result, 'error', ''))
    echomsg 'himalaya: search failed: ' . a:result.error
    call goda_himalaya#spinner#fail(bufnr, 'himalaya: search failed', a:result.error)
    return
  endif
  " Applied via goda_himalaya#envelope#show_results_bufnr() unconditionally
  " (not goda_himalaya#envelope#show_results(), the plain current-buffer
  " version, string()'d through win_execute() once per window showing
  " it -- a search's own result count has no bound, and that would
  " re-serialize/re-parse the whole thing for nothing): it needs no
  " window to apply correctly, so this works the same whether {bufnr}
  " currently has one or not (e.g. the account picker opened something else
  " into the window this search was for while it was in flight).
  " Leaving it unapplied in that case would be worse than this, not
  " merely no better: b:himalaya_spinner_active alone going false
  " would make the frozen spinner frame still sitting in the buffer's
  " own text look like real content the moment a window shows it
  " again (no goda_himalaya#envelope#open() call, and so no reload(),
  " necessarily happens on the way back, e.g. via <C-^>), with
  " b:himalaya_envelopes/b:himalaya_pages still the pre-search state
  " underneath it -- exactly the stale text/data mismatch
  " goda_himalaya#mailbox#_more_loaded()'s own analogous case takes care to
  " avoid. The one thing show_results_bufnr() itself cannot do without
  " a window is position the cursor (show_results()'s own closing
  " cursor(1, 1)); each window actually showing {bufnr} gets that
  " separately, right after.
  call goda_himalaya#envelope#show_results_bufnr(bufnr, a:result.envelopes)
  for winid in win_findbuf(bufnr)
    call win_execute(winid, 'call cursor(1, 1)')
  endfor
endfunction
