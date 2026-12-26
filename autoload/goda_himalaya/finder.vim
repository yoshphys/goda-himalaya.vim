" The fuzzy/full-text finder: a dedicated full-screen tab -- a filtered
" envelope list on top, a read-buffer-style preview below it -- for
" fuzzy/full-text search, replacing lese for this plugin's own search.
" Not a lese picker: this wants email-shaped rendering (the same
" list-line/read-buffer look the rest of this plugin uses) and a live
" query that reaches into the full-text index
" (goda_himalaya#match_envelopes()), neither of which a generic picker UI
" gives for free.
"
" There is no separate input window: the query is typed at Vim's own
" command-line, via input(), with an undeletable "fuzzy match
" pattern: " prompt ahead of it (the same place/style lese's own prompt
" uses, and input()'s own, built-in behaviour -- the prompt is never
" part of the editable text). Layout, top to bottom: the list, the
" preview, then the command line. Enter confirms (opens the selected
" envelope) and Esc/<C-c> cancels without opening anything. On
" Neovim, both are input()'s own built-in behaviour (via its
" cancelreturn, see s:cancelled below), not something this plugin
" binds -- plain Vim's input() has no cancelreturn of its own, so
" there Esc/<C-c> are briefly remapped for the duration of the prompt
" instead (see s:mark_cancelled()).
"
" Everything else -- moving the list's selection, scrolling the
" preview, toggling local/global search -- is, like every other buffer
" this plugin renders, left entirely to the user's own keymaps: this
" file defines none, only the functions below
" (goda_himalaya#finder#move_next() etc). A plain cnoremap is not, on its
" own, enough to bind them (a cmdline-completion plugin can define a
" permanent, always-on "CmdlineChanged *" autocmd that re-claims the
" same keys on every keystroke), so a cnoremap meant for this prompt
" should be scoped to it via the |User| autocmd events fired around
" it, |GodaHimalaya:FinderEnter| and |GodaHimalaya:FinderLeave|.
"
" Entry point: goda_himalaya#finder#open({envelopes}), {envelopes} already
" carrying their own {account}/{mailbox} each (as goda_himalaya#bundle_more()'s
" own result.envelopes carries them; a plain goda_himalaya#list() envelope does
" not, on its own, so goda_himalaya#envelope#open_finder() annotates each with
" this buffer's own one account/mailbox first -- see
" goda_himalaya#bundle#open_finder() for the mailbox-buffer equivalent,
" which needs no such annotating).
"
" Two search modes, toggled with goda_himalaya#finder#toggle_global():
"   local (default)  -- narrows {envelopes} itself: a subject/sender
"                        fuzzy match, extended to also count a body
"                        match (via whatever the full-text index already
"                        covers) as a hit. Never shows a row {envelopes}
"                        did not already have.
"   global            -- additionally searches every mailbox the
"                        full-text index holds, of every account,
"                        surfacing rows that were not in {envelopes} at
"                        all, newest first. Such a row's flags are
"                        unknowable from the index alone and render as
"                        "?" rather than a guessed seen/unseen.
" Results are ordered: subject/sender fuzzy matches first (most relevant
" first, with the matched characters themselves highlighted
" (GodaHimalayaFinderMatch) in the list), then local body-only matches (in
" {envelopes}'s own order), then (global only) newly discovered hits
" (newest first). Whichever query word(s) landed a body match are
" also highlighted in the preview -- a plain word search over the
" already-rendered text, not the exact character positions subject/
" sender highlighting uses: there is no equivalent "which characters
" matched" for a body hit the way sahilm/fuzzy gives for one.
"
" The preview always sits below the list, as a plain, ordinary split
" window (not a floating one, and nothing drawn into its own buffer
" content to fake a border): both the list and the preview frame
" themselves the same way: a header on line 1 (autoload/goda_himalaya/
" header.vim; the list's says the search mode and match count) and a
" window-local 'fillchars' dashed 'statusline' under each, see
" s:setup_list_buffer()/s:setup_preview_buffer().
" A hand-drawn-in-buffer-content border was tried and dropped: besides
" not resizing itself to a short message, a statusline plugin
" (lualine.nvim here) can override what a window's own 'statusline'
" would otherwise show, in a way this plugin has no portable way to
" detect or avoid, and the fix is the same either way -- let the window
" be an ordinary one.
"
" Buffer names/filetypes: goda-himalaya-finder://list (goda-himalaya-finder-list)
" and goda-himalaya-finder://preview (goda-himalaya-finder-preview), same naming
" convention as this plugin's other buffers; a fresh pair each time the
" finder opens (bufhidden=wipe, not reused across sessions like
" goda-himalaya-envelope/goda-himalaya-bundle are).
"
" Tab-local state (one finder session per tab):
"   t:himalaya_finder_source           {envelopes}, unfiltered
"   t:himalaya_finder_matches          the current filtered/ranked list
"   t:himalaya_finder_selected         0-based index into matches
"   t:himalaya_finder_global           which search mode is active
"   t:himalaya_finder_query            the current query text
"   t:himalaya_finder_list_winid
"   t:himalaya_finder_preview_winid    always a plain split, below the list
"   t:himalaya_finder_preview_cache    {"account\x01mailbox\x01id": msg}
"   t:himalaya_finder_preview_timer    debounce timer id for the preview
" Script-local: s:anchor_winid, the window to return to when done (the
" finder is modal; only one session is ever really "the" one a person
" is in, so this is not tab-scoped).

highlight default link GodaHimalayaFinderMatch Search

" Opens the finder over {envelopes} in a new, full-screen tab; blocks
" (it is built around input(), itself blocking) until the prompt ends.
function! goda_himalaya#finder#open(envelopes) abort
  if empty(a:envelopes)
    echomsg 'himalaya: nothing to search'
    return
  endif
  let s:anchor_winid = win_getid()

  tabnew
  call s:setup_list_buffer()
  let t:himalaya_finder_list_winid = win_getid()

  let t:himalaya_finder_source = a:envelopes
  let t:himalaya_finder_matches = a:envelopes
  let t:himalaya_finder_selected = 0
  let t:himalaya_finder_global = v:false
  let t:himalaya_finder_query = ''
  let t:himalaya_finder_preview_cache = {}
  " See goda_himalaya#match_envelopes_index_error()'s own doc comment;
  " set alongside t:himalaya_finder_matches at every one of its own
  " call sites (s:run_prompt()/s:on_query_changed()/
  " s:toggle_global_in_context()), echoed once below, after this tab
  " (and so this value) is already gone -- never during the prompt
  " itself, which echomsg would visibly corrupt.
  let t:himalaya_finder_index_error = ''
  " How far the full-text index reaches, for the list's header: read once
  " per finder, not per keystroke.
  let t:himalaya_finder_coverage =
        \ goda_himalaya#fulltext_coverage_summary(goda_himalaya#fulltext_coverage())

  call s:relayout()
  call win_gotoid(t:himalaya_finder_list_winid)
  call s:render_list()
  call s:update_list_label()
  call s:schedule_preview()

  let envelope = {}
  let index_error = ''
  try
    let envelope = s:run_prompt()
  catch /^Vim:Interrupt$/
    " <C-c> does not go through input()'s cancelreturn the way <Esc>
    " does -- it raises this instead, unwinding straight out of
    " s:run_prompt(). Treat it the same as an Esc cancel (no envelope),
    " and still fall through to the cleanup below.
  finally
    let index_error = t:himalaya_finder_index_error
    let anchor = s:anchor_winid
    tabclose
    call win_gotoid(anchor)
  endtry
  if !empty(index_error)
    echomsg 'himalaya: full-text index: ' . index_error
  endif
  if !empty(envelope)
    call goda_himalaya#open(envelope.account, envelope.mailbox, envelope.id)
  endif
endfunction

" cancelreturn: a control character nobody would type into a search box,
" so it is distinguishable from every real (including empty) query --
" the only way to tell a genuine empty-query Enter from Esc/<C-c>, since
" input() itself returns "" for both otherwise.
const s:cancelled = "\<C-k>"

" input()'s Dict-argument form (needed for cancelreturn above) is a
" Neovim-only extension -- plain Vim raises E731 trying to use it at
" all. Plain Vim's own positional input({prompt}) has no cancelreturn
" of its own, and Esc/<C-c> there just return '' same as a genuine
" empty query, indistinguishable by return value alone -- s:was_cancelled
" (set by s:mark_cancelled() below, a <expr> cnoremap on both keys
" scoped to this prompt the same way session_enter()/leave() scope the
" CmdlineChanged autocmd) catches it instead. Confirmed empirically:
" remapping Esc/<C-c> this way makes input() return the text typed so
" far (not '') once one of them fires, so the override below (not
" {query} itself) is what actually distinguishes it from a real
" empty-query Enter.
function! s:mark_cancelled() abort
  let s:was_cancelled = v:true
  return "\<Esc>"
endfunction

" Runs the live prompt to completion and returns the envelope selected
" when it was confirmed, {} if it was cancelled.
function! s:run_prompt() abort
  call s:session_enter()
  try
    if has('nvim')
      let query = input(#{prompt: 'fuzzy match pattern: ', cancelreturn: s:cancelled})
    else
      let s:was_cancelled = v:false
      let query = input('fuzzy match pattern: ')
      if s:was_cancelled
        let query = s:cancelled
      endif
    endif
  finally
    call s:session_leave()
  endtry
  if query ==# s:cancelled
    return {}
  endif
  " The last CmdlineChanged already matches the final text in the
  " overwhelmingly common case; re-running covers the rare one where
  " Enter was pressed before that event's own processing caught up.
  if query !=# t:himalaya_finder_query
    let t:himalaya_finder_query = query
    let t:himalaya_finder_matches = goda_himalaya#match_envelopes(
          \ t:himalaya_finder_source, query, t:himalaya_finder_global)
    let t:himalaya_finder_index_error = goda_himalaya#match_envelopes_index_error()
    let t:himalaya_finder_selected = 0
  endif
  return get(t:himalaya_finder_matches, t:himalaya_finder_selected, {})
endfunction

" Fired around the prompt (see s:run_prompt()) purely as integration
" points -- see the file header -- plus the live-query autocmd itself,
" which (unlike a keymap) is intrinsic to how this finder works and so
" is not left to the user.
function! s:session_enter() abort
  if exists('#User#GodaHimalaya:FinderEnter')
    doautocmd <nomodeline> User GodaHimalaya:FinderEnter
  endif
  augroup himalaya_finder_cmdline
    autocmd! *
    autocmd CmdlineChanged @ call s:on_query_changed()
  augroup END
  if !has('nvim')
    " See s:mark_cancelled()'s own doc comment. Saved/restored (not a
    " plain cnoremap/cunmap pair) so a user's own pre-existing Esc/<C-c>
    " cmdline-mode mapping, if any, is not permanently clobbered.
    let s:saved_esc_cmap = maparg('<Esc>', 'c', 0, 1)
    let s:saved_c_c_cmap = maparg('<C-c>', 'c', 0, 1)
    cnoremap <expr> <Esc> <SID>mark_cancelled()
    cnoremap <expr> <C-c> <SID>mark_cancelled()
  endif
endfunction

function! s:session_leave() abort
  if !has('nvim')
    if !empty(s:saved_esc_cmap)
      call mapset('c', 0, s:saved_esc_cmap)
    else
      silent! cunmap <Esc>
    endif
    if !empty(s:saved_c_c_cmap)
      call mapset('c', 0, s:saved_c_c_cmap)
    else
      silent! cunmap <C-c>
    endif
  endif
  augroup himalaya_finder_cmdline
    autocmd!
  augroup END
  if exists('#User#GodaHimalaya:FinderLeave')
    doautocmd <nomodeline> User GodaHimalaya:FinderLeave
  endif
endfunction

" Moves the list's selection to the next/previous match (wrapping).
" Meant to be bound by the user's own config, e.g. via
"   cnoremap <C-n> <Cmd>call goda_himalaya#finder#move_next()<CR>
" scoped to |GodaHimalaya:FinderEnter|/|GodaHimalaya:FinderLeave| (see the file
" header); has no effect called outside an open prompt. A plain
" <Cmd> mapping (unlike a <expr> one, evaluated for a string to insert)
" is not subject to 'textlock', so this, like every other function
" below, simply does its work directly -- confirmed empirically against
" each restriction an earlier, <expr>-based version of these bindings
" had to work around (E565 changing the list buffer's text, E523 from a
" plain `normal!` scroll): a <Cmd> mapping hit neither.
function! goda_himalaya#finder#move_next() abort
  call s:move(1)
endfunction

function! goda_himalaya#finder#move_prev() abort
  call s:move(-1)
endfunction

" Scrolls the preview's own view by half a page, for a message too long
" to fit. See goda_himalaya#finder#move_next() for how this is meant to be
" bound.
function! goda_himalaya#finder#scroll_preview_down() abort
  call s:scroll_preview(1)
endfunction

function! goda_himalaya#finder#scroll_preview_up() abort
  call s:scroll_preview(-1)
endfunction

" Toggles local/global search (see the file header) and re-runs the
" current query under the new mode. See goda_himalaya#finder#move_next() for
" how this is meant to be bound.
function! goda_himalaya#finder#toggle_global() abort
  call win_execute(t:himalaya_finder_list_winid, 'call s:toggle_global_in_context()')
endfunction

" Re-runs the match for the command line's current text and re-renders
" the list/preview/label. Bound to CmdlineChanged while the prompt is
" open; not meant to be called directly.
function! s:on_query_changed() abort
  let t:himalaya_finder_query = getcmdline()
  let t:himalaya_finder_matches = goda_himalaya#match_envelopes(
        \ t:himalaya_finder_source, t:himalaya_finder_query, t:himalaya_finder_global)
  let t:himalaya_finder_index_error = goda_himalaya#match_envelopes_index_error()
  let t:himalaya_finder_selected = 0
  call s:render_list()
  call s:update_list_label()
  call s:schedule_preview()
  " Vim suppresses redraws of windows other than the command line itself
  " while a prompt is active; without this, none of the above is ever
  " seen on screen until something else forces a redraw.
  redraw
endfunction

" Moves the selection by {delta} (wrapping), moves the list window's
" cursor to match (so its 'cursorline' shows the selection), and
" refreshes the preview.
function! s:move(delta) abort
  let n = len(t:himalaya_finder_matches)
  if n ==# 0
    return
  endif
  let t:himalaya_finder_selected = (t:himalaya_finder_selected + a:delta + n) % n
  call win_execute(t:himalaya_finder_list_winid,
        \ 'call cursor(' . s:lnum(t:himalaya_finder_selected) . ', 1)')
  call s:schedule_preview()
  redraw
endfunction

" Scrolls the preview window's view by half a page, up ({delta} < 0) or
" down ({delta} > 0) -- plain <C-u>/<C-d>-style half-page scrolling, run
" against the preview window without leaving the prompt. Does not touch
" selection or re-fetch anything; a later selection change (s:move())
" simply re-renders the preview back to its top, as usual.
"
" Implemented via winsaveview()/winrestview() directly (not a plain
" `normal! \<C-d>`/`\<C-u>` via win_execute()): an earlier, <expr>-based
" version of this binding hit E523 ("Not allowed here") running that
" through win_execute() while a <expr> mapping was being evaluated --
" winsaveview()/winrestview() worked there without issue, so there was
" no reason to revisit it once the binding moved to a <Cmd> mapping.
function! s:scroll_preview(delta) abort
  call win_execute(t:himalaya_finder_preview_winid,
        \ 'call s:scroll_view(' . a:delta . ')')
  redraw
endfunction

" Run via win_execute() against the preview window; not meant to be
" called directly.
function! s:scroll_view(delta) abort
  let view = winsaveview()
  let half = max([1, winheight('.') / 2])
  let last = line('$')
  let view.topline = max([1, min([last, view.topline + a:delta * half])])
  let view.lnum = max([view.topline, min([last, view.lnum])])
  call winrestview(view)
endfunction

" Run via win_execute() against the list window (see
" goda_himalaya#finder#toggle_global()); not meant to be called directly.
function! s:toggle_global_in_context() abort
  let t:himalaya_finder_global = t:himalaya_finder_global ? v:false : v:true
  let t:himalaya_finder_matches = goda_himalaya#match_envelopes(
        \ t:himalaya_finder_source, t:himalaya_finder_query, t:himalaya_finder_global)
  let t:himalaya_finder_index_error = goda_himalaya#match_envelopes_index_error()
  let t:himalaya_finder_selected = 0
  call s:render_list()
  call s:update_list_label()
  call s:schedule_preview()
  redraw
endfunction

function! s:setup_list_buffer() abort
  silent! file goda-himalaya-finder://list
  setlocal buftype=nofile bufhidden=wipe noswapfile
  setlocal nomodifiable nowrap cursorline
  setlocal nonumber norelativenumber
  setlocal filetype=goda-himalaya-finder-list
  let &l:fillchars = 'stl:╌,stlnc:╌'
  " The mode and match count are in the header (s:update_list_label());
  " the status line is only the dashed rule under the list.
  let &l:statusline = '%='
endfunction

function! s:setup_preview_buffer() abort
  silent! file goda-himalaya-finder://preview
  setlocal buftype=nofile bufhidden=wipe noswapfile
  setlocal nomodifiable wrap linebreak
  setlocal nonumber norelativenumber
  setlocal filetype=goda-himalaya-finder-preview
  let &l:fillchars = 'stl:╌,stlnc:╌'
  let &l:statusline = '%='
endfunction

" Builds the plain split window that holds the preview, below the list.
" Called once, at open() time; there is no in-session repositioning and
" no floating-window alternative (see the file header).
function! s:relayout() abort
  call win_gotoid(t:himalaya_finder_list_winid)
  " The list window is still alone (full-tab) at this point: resizing it
  " here would be a silent no-op (there is no sibling yet to give it
  " space). botright new first, so the list has a real sibling to
  " cooperate with, then resize.
  botright new
  call win_execute(t:himalaya_finder_list_winid, 'resize ' . max([3, (&lines * 2) / 5]))
  let t:himalaya_finder_preview_winid = win_getid()
  call s:setup_preview_buffer()
  call win_gotoid(t:himalaya_finder_list_winid)
endfunction

" The list line match {idx} (0-based) is drawn on: line 1 is the header
" (autoload/goda_himalaya/header.vim).
function! s:lnum(idx) abort
  return a:idx + 1 + goda_himalaya#header#lines()
endfunction

function! s:render_list() abort
  let lines = empty(t:himalaya_finder_matches) ? ['(no matches)']
        \ : map(copy(t:himalaya_finder_matches), {_, e -> s:render_line(e)})
  call win_execute(t:himalaya_finder_list_winid,
        \ 'call s:render_lines(' . string(lines) . ')')
  call win_execute(t:himalaya_finder_list_winid,
        \ 'call s:apply_highlights(' . string(t:himalaya_finder_matches) . ')')
  call win_execute(t:himalaya_finder_list_winid,
        \ 'call cursor(' . s:lnum(t:himalaya_finder_selected) . ', 1)')
endfunction

" Replaces the current buffer's content with its header (tagged with
" whatever b:himalaya_header_tag already says) and then {lines}, cursor on
" the first of those. Run via win_execute() against the list/preview
" window, never called directly against a window that isn't one of this
" finder's own.
function! s:render_lines(lines) abort
  call goda_himalaya#message#clear(bufnr('%'))
  call goda_himalaya#header#replace(bufnr('%'), a:lines)
  call cursor(1 + goda_himalaya#header#lines(), 1)
endfunction

" Layout: always a place column, {account} or {account}/{mailbox} (see
" s:place(); every entry is normalized to carry an account, whether this
" session started from a single mailbox or goda_himalaya#bundle_more()). A global-mode entry with no known flags
" (synthesized from the full-text index, which does not carry them)
" shows "?" rather than guessing seen or unseen.
function! s:render_line(envelope) abort
  let flags = get(a:envelope, 'flags', v:null)
  let marks = flags is v:null ? '?  '
        \ : (index(flags, 'seen') < 0 ? 'N' : ' ')
        \ . (index(flags, 'flagged') < 0 ? ' ' : '!')
        \ . (index(flags, 'answered') < 0 ? ' ' : 'R')
  return printf('%-3S %-20.20S  %-16S  %-24.24S  %s',
        \ marks, s:place(a:envelope), a:envelope.date[:15],
        \ a:envelope.sender, a:envelope.subject)
endfunction

" Where {envelope} is: its account, by its label
" (goda_himalaya#account_label(), as a bundle's account column shows it),
" and its mailbox too unless that is the inbox -- a global search reaches
" every indexed mailbox.
function! s:place(envelope) abort
  let account = goda_himalaya#account_label(a:envelope.account)
  let mailbox = get(a:envelope, 'mailbox', '')
  return empty(mailbox) || mailbox ==? 'INBOX' ? account : account . '/' . mailbox
endfunction

" Highlights (GodaHimalayaFinderMatch) each envelope's subjectMatch/
" senderMatch positions (see goda_himalaya#match_envelopes()) on its own
" line, clearing whatever was there before. Run via win_execute()
" against the list window.
function! s:apply_highlights(envelopes) abort
  call clearmatches()
  for i in range(len(a:envelopes))
    call s:highlight_entry(s:lnum(i), a:envelopes[i])
  endfor
endfunction

" sahilm/fuzzy's own MatchedIndexes are byte offsets into Subject/Sender
" (see MatchedEnvelope on the Go side), which matchaddpos() wants
" directly: no rune/display-width conversion needed, except to check
" whether a sender match fell past where %-24.24S would have truncated
" it (display cells, unlike the byte-based match position itself).
function! s:highlight_entry(lnum, e) abort
  " The marks column's own content never affects its byte width (always
  " exactly 3 ASCII characters), so a placeholder is fine here.
  let prefix_bytes = strlen(printf('%-3S %-20.20S  %-16S  ', '   ', s:place(a:e), a:e.date[:15]))
  let sender_field_bytes = strlen(printf('%-24.24S', a:e.sender))
  let positions = []

  let sender_matches = get(a:e, 'senderMatch', v:null)
  if sender_matches isnot v:null
    for idx in sender_matches
      if strdisplaywidth(strpart(a:e.sender, 0, idx)) >= 24
        continue
      endif
      let char = matchstr(strpart(a:e.sender, idx), '.')
      call add(positions, [a:lnum, prefix_bytes + idx + 1, strlen(char)])
    endfor
  endif

  let subject_matches = get(a:e, 'subjectMatch', v:null)
  if subject_matches isnot v:null
    for idx in subject_matches
      let char = matchstr(strpart(a:e.subject, idx), '.')
      call add(positions, [a:lnum, prefix_bytes + sender_field_bytes + 2 + idx + 1, strlen(char)])
    endfor
  endif

  call s:add_match_positions(positions)
endfunction

" matchaddpos() takes at most 8 positions per call; batches {positions}
" accordingly.
function! s:add_match_positions(positions) abort
  for i in range(0, len(a:positions) - 1, 8)
    call matchaddpos('GodaHimalayaFinderMatch', a:positions[i : i + 7])
  endfor
endfunction

function! s:update_list_label() abort
  let mode = t:himalaya_finder_global ? 'global' : 'local'
  let n = len(t:himalaya_finder_matches)
  let text = printf('%s: %d match%s', mode, n, n ==# 1 ? '' : 'es')
  " A fixed string, not the raw error itself (see
  " goda_himalaya#finder#open()'s own echomsg of that, once, after this
  " tab is gone): it might simply run long enough to crowd the match
  " count out.
  if !empty(get(t:, 'himalaya_finder_index_error', ''))
    let text .= ' (body search unavailable)'
  endif
  if !empty(get(t:, 'himalaya_finder_coverage', ''))
    let text .= '  [' . t:himalaya_finder_coverage . ']'
  endif
  let bufnr = winbufnr(t:himalaya_finder_list_winid)
  call setbufvar(bufnr, 'himalaya_header_tag', 'Finder  ' . text)
  call goda_himalaya#header#set(bufnr, 'Finder  ' . text)
endfunction

" Debounces the preview fetch (reading a message shells out to
" himalaya): restarts a short timer on every call, so rapid typing or
" <C-n>/<C-p> presses only ever fetch for the selection they settle on.
function! s:schedule_preview() abort
  let preview_winid = t:himalaya_finder_preview_winid
  if exists('t:himalaya_finder_preview_timer')
    call timer_stop(t:himalaya_finder_preview_timer)
  endif
  let t:himalaya_finder_preview_timer = timer_start(120, {-> s:render_preview(preview_winid)})
endfunction

" Timer callback: {preview_winid} (a stable window id, unlike a tab
" number, which can be renumbered by the time this fires) is checked for
" still existing before doing anything, so moving on from (or closing)
" the finder before the debounce elapses is safe. The actual work runs
" via win_execute(), which also makes t: resolve to the finder's own
" tab regardless of whichever tab happens to be current when the timer
" fires.
function! s:render_preview(preview_winid) abort
  if win_id2win(a:preview_winid) ==# 0
    return
  endif
  call win_execute(a:preview_winid, 'call s:render_preview_in_context()')
endfunction

" Runs with the preview window (and so its tab's t: vars) current; see
" s:render_preview(). Renders the selected envelope's readable body
" exactly as the read buffer would -- fetched in the background without
" marking it seen, the header saying "loading..." meanwhile, and cached by
" account/mailbox/id so moving the selection back and forth does not
" re-fetch -- then highlights whichever query word(s) appear in it (see
" the file header; a body match's exact matched characters, unlike a
" subject/sender one's, are not known). An answer for an envelope the
" selection has since left is dropped (t:himalaya_finder_preview_request).
function! s:render_preview_in_context() abort
  let t:himalaya_finder_preview_request = get(t:, 'himalaya_finder_preview_request', 0) + 1
  call s:end_preview_job()
  let envelope = get(t:himalaya_finder_matches, t:himalaya_finder_selected, {})
  if empty(envelope)
    let b:himalaya_header_tag = 'Preview'
    call s:render_lines(['(nothing selected)'])
    call clearmatches()
    redraw
    return
  endif
  let b:himalaya_header_tag = 'Preview  ' . goda_himalaya#account_label(envelope.account) . '/' . envelope.mailbox
  let key = envelope.account . "\x01" . envelope.mailbox . "\x01" . envelope.id
  if has_key(t:himalaya_finder_preview_cache, key)
    call s:show_preview(t:himalaya_finder_preview_cache[key])
    return
  endif
  call s:render_lines([])
  call clearmatches()
  let bufnr = bufnr('%')
  let b:himalaya_finder_preview_job = goda_himalaya#header#begin(bufnr, 'loading...')
  let winid = win_getid()
  let request = t:himalaya_finder_preview_request
  if !goda_himalaya#async('readable', [envelope.account, envelope.mailbox, envelope.id, v:false],
        \ {msg, error -> s:preview_loaded(winid, request, key, empty(error) && msg isnot v:null ? msg : {})})
    call s:end_preview_job()
  endif
  redraw
endfunction

" Ends the preview's "loading..." header status, if it is showing. Run
" with the preview window current.
function! s:end_preview_job() abort
  let job = get(b:, 'himalaya_finder_preview_job', 0)
  if job
    call goda_himalaya#header#end(bufnr('%'), job)
    let b:himalaya_finder_preview_job = 0
  endif
endfunction

" s:render_preview_in_context()'s own answer, for request {request} of the
" preview window {winid}.
function! s:preview_loaded(winid, request, key, msg) abort
  if win_id2win(a:winid) ==# 0
    return
  endif
  let s:incoming_preview = a:msg
  call win_execute(a:winid, printf('call s:apply_preview(%d, %s)', a:request, string(a:key)))
  unlet s:incoming_preview
endfunction

" Run via win_execute() against the preview window; not meant to be
" called directly.
function! s:apply_preview(request, key) abort
  if get(t:, 'himalaya_finder_preview_request', -1) !=# a:request
    return
  endif
  call s:end_preview_job()
  " Only a successful fetch is cached: a failure cached would keep showing
  " for this message, even past a transient error.
  if !empty(s:incoming_preview)
    let t:himalaya_finder_preview_cache[a:key] = s:incoming_preview
  endif
  call s:show_preview(s:incoming_preview)
endfunction

" Draws {msg} into the current (preview) window, with the query words
" highlighted.
function! s:show_preview(msg) abort
  " Labels and a rule around the values, see autoload/goda_himalaya/message.vim.
  call goda_himalaya#message#draw(bufnr('%'), a:msg)
  call cursor(1 + goda_himalaya#header#lines(), 1)
  call clearmatches()
  for word in split(t:himalaya_finder_query)
    " Below the header only: the tag is no part of the message.
    call matchadd('GodaHimalayaFinderMatch', '\%>' . goda_himalaya#header#lines() . 'l\V\c' . escape(word, '\'))
  endfor
  redraw
endfunction
