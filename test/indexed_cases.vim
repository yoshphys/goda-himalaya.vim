" Example tests for what the Vim side does with the full-text index's
" answers: the preview showing the index's copy of a message while it is
" fetched (autoload/goda_himalaya/preview.vim), and a compose buffer
" completing recipients (autoload/goda_himalaya/draft.vim) -- and, with
" the compose buffer, the account picker it is opened from
" (autoload/goda_himalaya/sender.vim). Also opening a message's HTML in
" the browser $BROWSER names (autoload/goda_himalaya.vim), which shares
" this file's seam.
"
"   vim -u NONE -i NONE -N -es -S test/indexed_cases.vim
"
" Environment:
"   GH_CASES_OUT  where the report goes (default /dev/stdout)
"   GH_HEADER     header mode, 'buffer' (default) or 'none'
" Exits 0 when every case passed, 1 otherwise.
"
" What the index holds and how contacts rank is the Go side's own business
" (fulltext/store_test.go, fulltext/contacts_test.go); this owns the seam.

set nocompatible noswapfile hidden nomore shortmess+=I
let s:root = fnamemodify(resolve(expand('<sfile>:p')), ':h:h')
execute 'set runtimepath^=' . fnameescape(s:root)
execute 'set runtimepath^=' . fnameescape(s:root . '/test/rtp')
filetype plugin on
if !empty($GH_HEADER)
  call goda_himalaya#config(#{header: $GH_HEADER})
endif

let s:out = []
let s:failed = 0

function! s:fail(case, why) abort
  let s:failed += 1
  call add(s:out, printf('FAIL %s: %s', a:case, a:why))
endfunction

" --------------------------------------------------------------------------
" The seam. goda_himalaya#async() calls are answered from s:answer at once,
" or, for a method in s:hold, kept in s:held for the case to answer.

let s:answer = {}
let s:hold = []
let s:held = {}
let s:calls = []

function! s:serve(method, args) abort
  if a:method ==# 'async'
    let [Callback, token, method, args] = a:args[0 : 3]
    call add(s:calls, [method, args])
    if index(s:hold, method) >= 0
      let s:held[method] = [Callback, token]
      return v:true
    endif
    call call(Callback, [token, #{result: get(s:answer, method, v:true), error: ''}])
    return v:true
  endif
  call add(s:calls, [a:method, a:args])
  if a:method ==# 'mailboxesAsync'
    return v:true
  endif
  return get(s:answer, a:method, {})
endfunction
let g:GodaFakeRequest = function('s:serve')

" Answers the held call of {method} with {result}, or fails it with {error}.
function! s:release(method, result, error = '') abort
  let [Callback, token] = remove(s:held, a:method)
  call call(Callback, [token, #{result: a:error ==# '' ? a:result : v:null, error: a:error}])
endfunction

" --------------------------------------------------------------------------
" The preview.

let s:indexed = #{from: 'Alice <alice@example.com>', to: 'me@example.com', cc: '',
      \ subject: 'Budget', date: 'Mon, 14 Dec 2026 10:00:00 +0000',
      \ body: 'FROM THE INDEX', attachments: [], bodySkipped: v:false}
let s:fetched = #{from: 'Alice <alice@example.com>', to: 'me@example.com', cc: '',
      \ subject: 'Budget', date: 'Mon, 14 Dec 2026 10:00:00 +0000',
      \ body: 'FETCHED', attachments: []}

" Opens a list of one envelope with its preview, the fetch of the message
" held; returns [list window, preview buffer].
function! s:open_preview(name) abort
  let s:answer = #{list: [#{id: '7', subject: 'Budget', from: [], to: [], sender: 'Alice',
        \ date: '2026-12-14T10:00:00Z', flags: ['seen']}]}
  let s:hold = ['readable', 'fulltextMessage']
  let s:held = {}
  let s:calls = []
  silent call goda_himalaya#envelope#open('a', a:name)
  call cursor(goda_himalaya#header#lines() + 1, 1)
  let list_winid = win_getid()
  call goda_himalaya#preview#toggle()
  " The preview's debounce timer.
  sleep 300m
  let preview_bufnr = winbufnr(getbufvar(winbufnr(list_winid), 'himalaya_preview_winid'))
  return [list_winid, preview_bufnr]
endfunction

function! s:text(bufnr) abort
  return join(getbufline(a:bufnr, 1, '$'), "\n")
endfunction

function! s:tag(bufnr) abort
  return getbufvar(a:bufnr, 'himalaya_header_tag')
endfunction

function! s:close_all() abort
  silent! only!
  silent! %bwipeout!
endfunction

" The index's copy shows while the fetch runs, marked; the fetched message
" replaces it and is what gets cached.
function! s:case_preview_index_first() abort
  let [list_winid, preview] = s:open_preview('FIRST')
  if !has_key(s:held, 'fulltextMessage') || !has_key(s:held, 'readable')
    return s:fail('preview_index_first', 'not both asked: ' . string(s:calls))
  endif
  call s:release('fulltextMessage', s:indexed)
  if stridx(s:text(preview), 'FROM THE INDEX') < 0 || s:tag(preview) !~# '\[index\]$'
    call s:fail('preview_index_first', 'index copy not shown: ' . s:tag(preview) . ' / ' . s:text(preview))
  endif
  call s:release('readable', s:fetched)
  if stridx(s:text(preview), 'FETCHED') < 0 || s:tag(preview) =~# 'index'
    call s:fail('preview_index_first', 'fetched message not shown: ' . s:tag(preview))
  endif
  let cache = getbufvar(winbufnr(list_winid), 'himalaya_preview_cache')
  if len(cache) != 1 || values(cache)[0].body !=# 'FETCHED'
    call s:fail('preview_index_first', 'cache ' . string(cache))
  endif
  call s:close_all()
endfunction

" An index answer after the fetch's is dropped.
function! s:case_preview_index_late() abort
  let [list_winid, preview] = s:open_preview('LATE')
  call s:release('readable', s:fetched)
  call s:release('fulltextMessage', s:indexed)
  if stridx(s:text(preview), 'FETCHED') < 0 || s:tag(preview) =~# 'index'
    call s:fail('preview_index_late', 'index copy replaced the fetched one: ' . s:tag(preview))
  endif
  call s:close_all()
endfunction

" A fetch that fails leaves the index's copy up, saying so, uncached.
function! s:case_preview_index_fetch_failed() abort
  let [list_winid, preview] = s:open_preview('FAILED')
  call s:release('fulltextMessage', s:indexed)
  silent call s:release('readable', v:null, 'boom')
  if stridx(s:text(preview), 'FROM THE INDEX') < 0 || s:tag(preview) !~# '\[index\] (fetch failed)$'
    call s:fail('preview_index_fetch_failed', s:tag(preview) . ' / ' . s:text(preview))
  endif
  if !empty(getbufvar(winbufnr(list_winid), 'himalaya_preview_cache'))
    call s:fail('preview_index_fetch_failed', 'the index copy was cached')
  endif
  call s:close_all()
endfunction

" An index answer after a fetch that has failed already is shown all the
" same, saying so, uncached; one after a later request is not.
function! s:case_preview_index_after_failed_fetch() abort
  let [list_winid, preview] = s:open_preview('AFTERFAIL')
  silent call s:release('readable', v:null, 'boom')
  if stridx(s:text(preview), 'failed to load') < 0
    call s:fail('preview_index_after_failed_fetch', 'no failure shown: ' . s:text(preview))
  endif
  call s:release('fulltextMessage', s:indexed)
  if stridx(s:text(preview), 'FROM THE INDEX') < 0 || s:tag(preview) !~# '\[index\] (fetch failed)$'
    call s:fail('preview_index_after_failed_fetch', s:tag(preview) . ' / ' . s:text(preview))
  endif
  if !empty(getbufvar(winbufnr(list_winid), 'himalaya_preview_cache'))
    call s:fail('preview_index_after_failed_fetch', 'the index copy was cached')
  endif
  call s:close_all()
endfunction

" The fetched message drawn over the index's copy stays where the copy was
" scrolled to; a message drawn over nothing starts at its top.
function! s:case_preview_index_keeps_view() abort
  let long = join(map(range(1, 80), '"line " . v:val'), "\n")
  let [list_winid, preview] = s:open_preview('VIEW')
  let winid = getbufvar(winbufnr(list_winid), 'himalaya_preview_winid')
  call s:release('fulltextMessage', extend(copy(s:indexed), #{body: long}))
  call win_execute(winid, 'call winrestview(#{topline: 30, lnum: 32})')
  call s:release('readable', extend(copy(s:fetched), #{body: long . "\nFETCHED"}))
  " The top line only where there is a screen: Ex mode (-es) keeps none.
  let screen = mode(1) !~# '^c'
  let at = [getwininfo(winid)[0].topline, getcurpos(winid)[1]]
  if at[1] != 32 || (screen && at[0] != 30) || stridx(s:text(preview), 'FETCHED') < 0
    call s:fail('preview_index_keeps_view', 'over the copy: at ' . string(at))
  endif
  call s:close_all()

  let [list_winid, preview] = s:open_preview('TOP')
  let winid = getbufvar(winbufnr(list_winid), 'himalaya_preview_winid')
  call s:release('fulltextMessage', v:null)
  call s:release('readable', extend(copy(s:fetched), #{body: long}))
  let at = [getwininfo(winid)[0].topline, getcurpos(winid)[1]]
  if at[1] != 1 || (screen && at[0] != 1)
    call s:fail('preview_index_keeps_view', 'over nothing: at ' . string(at))
  endif
  call s:close_all()
endfunction

" Nothing indexed: nothing shown until the fetch answers; a body the index
" never had says so.
function! s:case_preview_index_none() abort
  let [list_winid, preview] = s:open_preview('NONE')
  call s:release('fulltextMessage', v:null)
  if stridx(s:text(preview), 'Budget') >= 0
    call s:fail('preview_index_none', 'something shown: ' . s:text(preview))
  endif
  call s:release('readable', s:fetched)
  call s:close_all()

  let [list_winid, preview] = s:open_preview('SKIPPED')
  call s:release('fulltextMessage', extend(copy(s:indexed), #{body: '', bodySkipped: v:true}))
  if stridx(s:text(preview), 'the index holds no body') < 0
    call s:fail('preview_index_none', 'skipped body: ' . s:text(preview))
  endif
  call s:release('readable', s:fetched)
  call s:close_all()
endfunction

" --------------------------------------------------------------------------
" Completing a recipient.

function! s:open_compose() abort
  let s:hold = []
  let s:answer = #{composeDraft: 'draft',
        \ formatDraft: #{lines: ['From: me@example.com', 'To: bob@example.com, al',
        \   'Cc: ', 'Bcc: ', 'Subject: alice', 'Attach: ', '', 'alice in the body'], bodyLine: 8},
        \ contacts: #{complete: v:true, contacts: [
        \   #{address: 'alice@example.com', name: 'Alice', word: 'Alice <alice@example.com>', sentTo: 2, seen: 1},
        \   #{address: 'bob@example.com', name: 'Bob', word: 'Bob <bob@example.com>', sentTo: 0, seen: 4}]}}
  let s:calls = []
  silent call goda_himalaya#draft#compose('a')
  return goda_himalaya#header#lines()
endfunction

function! s:contacts_queries() abort
  return map(filter(copy(s:calls), 'v:val[0] ==# "contacts"'), 'v:val[1][0]')
endfunction

function! s:case_compose_complete() abort
  let h = s:open_compose()
  if &l:omnifunc !=# 'goda_himalaya#draft#omnifunc'
    call s:fail('compose_complete', 'omnifunc ' . &l:omnifunc)
  endif
  let to = h + 1
  " After a comma: the address typed so far, the blank skipped.
  let r = goda_himalaya#draft#complete_addresses(to, 'bob@example.com, al')
  if r.start != 17 || s:contacts_queries() !=# ['al']
    call s:fail('compose_complete', 'To: start ' . r.start . ', asked ' . string(s:contacts_queries()))
  endif
  " Bob is in To already: only Alice is offered.
  if map(copy(r.items), 'v:val.word') !=# ['Alice <alice@example.com>'] || r.items[0].menu !=# 'sent 2'
    call s:fail('compose_complete', 'items ' . string(r.items))
  endif
  " The first address of a field, and a field's continuation line.
  if goda_himalaya#draft#complete_addresses(h + 2, '  ali').start != 2
    call s:fail('compose_complete', 'Cc start')
  endif
  call append(h + 2, 'carol@example.com, d')
  if goda_himalaya#draft#complete_addresses(h + 3, 'carol@example.com, d').start != 19
    call s:fail('compose_complete', 'continuation line start')
  endif
  " Not in the subject, nor the body.
  let s:calls = []
  for lnum in [h + 5, line('$')]
    if goda_himalaya#draft#complete_addresses(lnum, 'alice').start != -1
      call s:fail('compose_complete', 'completed on line ' . lnum . ': ' . getline(lnum))
    endif
  endfor
  if !empty(s:contacts_queries())
    call s:fail('compose_complete', 'asked for contacts off the address fields')
  endif
  " The omnifunc's first call.
  call cursor(to, len(getline(to)) + 1)
  if goda_himalaya#draft#omnifunc(1, '') != 17
    call s:fail('compose_complete', 'omnifunc start ' . goda_himalaya#draft#omnifunc(1, ''))
  endif
  call cursor(line('$'), 1)
  if goda_himalaya#draft#omnifunc(1, '') != -3
    call s:fail('compose_complete', 'omnifunc in the body')
  endif
  call s:close_all()
endfunction

" An address is left out only when an address field holds that very
" address, however it is written there: not one it is part of, nor one in
" the subject.
function! s:case_compose_present() abort
  let h = s:open_compose()
  let s:answer.contacts = #{complete: v:true, contacts: [
        \ #{address: 'ob@example.com', name: '', word: 'ob@example.com', sentTo: 0, seen: 1},
        \ #{address: 'alice@example.com', name: 'Alice', word: 'Alice <alice@example.com>', sentTo: 2, seen: 1},
        \ #{address: 'bob@example.com', name: 'Bob', word: 'Bob <bob@example.com>', sentTo: 0, seen: 4},
        \ #{address: 'carol@example.com', name: 'Carol', word: 'Carol <carol@example.com>', sentTo: 0, seen: 1}]}
  " Typed, as the labels are text properties that setline() would drop.
  if getline(h + 4) !=# 'alice'
    return s:fail('compose_present', 'the subject is not on line ' . (h + 4) . ': ' . getline(h + 4))
  endif
  execute (h + 2) . 'normal! A"C, Carol" <Carol@Example.com>'
  execute (h + 4) . 'normal! Sabout alice@example.com'
  let r = goda_himalaya#draft#complete_addresses(h + 1, 'bob@example.com, ')
  if map(copy(r.items), 'v:val.word') !=# ['ob@example.com', 'Alice <alice@example.com>']
    call s:fail('compose_present', 'items ' . string(r.items))
  endif
  call s:close_all()
endfunction

" The omnifunc at the very start of a line completes from there, not from
" the end of the line.
function! s:case_compose_omnifunc_at_column_one() abort
  let h = s:open_compose()
  call append(h + 2, 'carol@example.com, d')
  call cursor(h + 3, 1)
  let start = goda_himalaya#draft#omnifunc(1, '')
  if start != 0
    call s:fail('compose_omnifunc_at_column_one', 'start ' . start)
  endif
  call s:close_all()
endfunction

" Attach: its lines go to the draft as written, one path to a line;
" sending makes them absolute against the current directory, and a path
" that is no readable file stops the send. A path completes there.
function! s:case_compose_attach() abort
  let dir = fnamemodify(tempname(), ':p')
  call mkdir(dir . '/sub', 'p')
  call writefile([], dir . '/one.txt')
  call writefile([], dir . '/sub/two, three.txt')
  let cwd = getcwd()
  try
    execute 'cd' fnameescape(dir)
    let h = s:open_compose()
    let attach = h + 5
    execute attach . 'normal! Aone.txt'
    call append(attach, 'sub/two, three.txt')
    " Completing a path: past the leading blanks, commas and all.
    let r = goda_himalaya#draft#complete(attach + 1, 'sub/two, th')
    if r.start != 0 || map(copy(r.items), 'v:val.word') !=# ['sub/two, three.txt']
      call s:fail('compose_attach', 'complete ' . string(r))
    endif
    let r = goda_himalaya#draft#complete(attach + 1, '  su')
    if r.start != 2 || map(copy(r.items), '[v:val.word, v:val.menu]') !=# [['sub/', 'dir']]
      call s:fail('compose_attach', 'complete a directory ' . string(r))
    endif
    if goda_himalaya#draft#complete(h + 4, 'one').start != -1
      call s:fail('compose_attach', 'completed a path in the subject')
    endif
    " A missing file: nothing is sent, the buffer stays.
    let bufnr = bufnr('%')
    let s:answer.parseDraft = #{to: ['bob@example.com'], cc: [], bcc: [], subject: 's',
          \ body: '', attach: ['one.txt', 'missing.txt']}
    let s:calls = []
    silent! call goda_himalaya#draft#send()
    if !empty(filter(copy(s:calls), 'v:val[0] ==# "send"')) || !bufexists(bufnr)
      call s:fail('compose_attach', 'sent with a missing file')
    endif
    let lines = get(get(filter(copy(s:calls), 'v:val[0] ==# "parseDraft"'), 0, []), 1, [[]])[0]
    if index(lines, 'Attach: one.txt') < 0 || index(lines, ' sub/two, three.txt') < 0
      call s:fail('compose_attach', 'draft lines ' . string(lines))
    endif
    " Every file there: sent, the paths absolute.
    let s:answer.parseDraft.attach = ['one.txt', 'sub/two, three.txt']
    let s:calls = []
    call goda_himalaya#draft#send()
    let sent = filter(copy(s:calls), 'v:val[0] ==# "send"')
    let want = [getcwd() . '/one.txt', getcwd() . '/sub/two, three.txt']
    if empty(sent) || sent[0][1][0].attach !=# want
      call s:fail('compose_attach', 'sent ' . string(sent) . ', want attach ' . string(want))
    endif
  finally
    execute 'cd' fnameescape(cwd)
    call delete(dir, 'rf')
    call s:close_all()
  endtry
endfunction

" A draft with nothing to attach is sent: the backend's answer has
" {attach} v:null then (Go's empty list), which is no list to walk.
function! s:case_compose_send_without_attach() abort
  call s:open_compose()
  let s:answer.parseDraft = #{to: ['bob@example.com'], cc: v:null, bcc: v:null, subject: 's',
        \ body: '', attach: v:null}
  let s:calls = []
  call goda_himalaya#draft#send()
  let sent = filter(copy(s:calls), 'v:val[0] ==# "send"')
  if empty(sent) || sent[0][1][0].attach !=# []
    call s:fail('compose_send_without_attach', 'sent ' . string(sent))
  endif
  call s:close_all()
endfunction

" A path is completed as it is written, not as a pattern: "[", "\" and a
" backquote are a name's own characters (and no command is run), a hidden
" file shows only once its dot is typed, and every word offered names its
" file again when the draft reads it back.
function! s:case_compose_attach_literal() abort
  let dir = fnamemodify(tempname(), ':p')
  call mkdir(dir . '/in`touch pwned`', 'p')
  " "trail " cannot be written on a line: its last blank would be trimmed.
  for name in ['a[1].txt', 'a1.txt', 'back\slash.txt', ' lead.txt', '.hidden', 'trail ',
        \ 'in`touch pwned`/x.txt']
    call writefile([], dir . '/' . name)
  endfor
  let cwd = getcwd()
  try
    execute 'cd' fnameescape(dir)
    let h = s:open_compose()
    let attach = h + 5
    for [input, want] in [
          \ ['a[1]', ['a[1].txt']],
          \ ['a', ['a1.txt', 'a[1].txt']],
          \ ['back\', ['back\slash.txt']],
          \ ['.h', ['.hidden']],
          \ ['in`touch pwned`/', ['in`touch pwned`/x.txt']],
          \ ['`touch pwned`', []],
          \ ['', ['./ lead.txt', 'a1.txt', 'a[1].txt', 'back\slash.txt', 'in`touch pwned`/']],
          \ ['./', ['./ lead.txt', './a1.txt', './a[1].txt', './back\slash.txt', './in`touch pwned`/']],
          \ ['nowhere/', []],
          \ ]
      let words = map(goda_himalaya#draft#complete(attach, input).items, 'v:val.word')
      if words !=# want
        call s:fail('compose_attach_literal', string(input) . ' completes to ' . string(words)
              \ . ', want ' . string(want))
      endif
      " As s:draft_lines() and parseDraft hand a line on: trimmed.
      for word in filter(words, 'v:val !~# "/$"')
        if !filereadable(fnamemodify(trim(word), ':p'))
          call s:fail('compose_attach_literal', string(word) . ' does not read back as its file')
        endif
      endfor
    endfor
    if !empty(glob('pwned*', 1, 1)) || !empty(glob('*/pwned*', 1, 1))
      call s:fail('compose_attach_literal', 'completing ran a command')
    endif
  finally
    execute 'cd' fnameescape(cwd)
    call delete(dir, 'rf')
    call s:close_all()
  endtry
endfunction

" The Attach line is part of the structure: deleting it is undone, a line
" opened under it is one more of its lines, and undo and redo keep both.
function! s:case_compose_attach_structure() abort
  let h = s:open_compose()
  let attach = h + 5
  let before = getline(1, '$')
  execute attach . 'delete _'
  redir => message
  doautocmd <nomodeline> TextChanged
  redir END
  if getline(1, '$') !=# before || goda_himalaya#draft#complete(attach, '').start != 0
    call s:fail('compose_attach_structure', 'deleting the Attach line: ' . string(getline(1, '$')))
  endif
  if message !~# 'the To, Cc, Bcc, Subject and Attach lines can be edited'
    call s:fail('compose_attach_structure', 'said ' . string(message))
  endif
  execute attach . 'normal! ione.txt'
  doautocmd <nomodeline> TextChanged
  execute "normal! otwo.txt\<Esc>"
  doautocmd <nomodeline> TextChanged
  let with = getline(1, '$')
  if goda_himalaya#draft#complete(attach + 1, 'tw').start != 0
        \ || goda_himalaya#draft#complete(attach + 2, 'tw').start != -1
    call s:fail('compose_attach_structure', 'a line opened under Attach is not its own')
  endif
  silent undo
  doautocmd <nomodeline> TextChanged
  if goda_himalaya#draft#complete(attach, '').start != 0
        \ || goda_himalaya#draft#complete(attach + 1, '').start != -1
    call s:fail('compose_attach_structure', 'after undo: ' . string(getline(1, '$')))
  endif
  silent redo
  doautocmd <nomodeline> TextChanged
  if getline(1, '$') !=# with || goda_himalaya#draft#complete(attach + 1, 'tw').start != 0
        \ || goda_himalaya#draft#complete(attach + 2, 'tw').start != -1
    call s:fail('compose_attach_structure', 'after redo: ' . string(getline(1, '$')))
  endif
  call s:close_all()
endfunction

" A script-local function of autoload/goda_himalaya/draft.vim.
function! s:draft_function(name) abort
  runtime autoload/goda_himalaya/draft.vim
  let sid = getscriptinfo(#{name: 'autoload/goda_himalaya/draft.vim'})[0].sid
  return function('<SNR>' . sid . '_' . a:name)
endfunction

" Runs {edit} (Ex commands) in the compose buffer without s:check()
" seeing it, and returns what s:validate() makes of the buffer with the
" labels and the rule at {marks} ({name: [lnum, col]}, the others where
" Vim has them): where Neovim's extmarks would be after {edit}, which
" Vim's text properties, going with their line, do not show. The buffer
" is as it was afterwards.
function! s:validate_as_neovim(edit, marks) abort
  let saved = &eventignore
  let lines = getline(1, '$')
  set eventignore=all
  try
    for command in a:edit
      execute command
    endfor
    let pos = extend(s:draft_function('positions')(bufnr('%')), a:marks)
    return s:draft_function('validate')(bufnr('%'), pos)
  finally
    if getline(1, '$') !=# lines
      silent undo
    endif
    let &eventignore = saved
  endtry
endfunction

" Neovim keeps a deleted line's extmark, on the line that followed it or,
" with none, past the buffer's end. So deleting the Attach line leaves
" its label on the body's first line, beside the rule, and deleting it
" with the whole body leaves both past the end: a broken structure
" (undone) either way. Deleting only the body is none, whether its lines
" went (the rule past the end) or the text from the end of the Attach
" line on (the rule on that line).
function! s:case_compose_last_field_deleted_on_neovim() abort
  let h = s:open_compose()
  let attach = h + 5
  call append(line('$'), 'second body line')
  doautocmd <nomodeline> TextChanged
  try
    for [what, edit, marks, want] in [
          \ ['dd on Attach', [attach . 'delete _'],
          \   #{attach: [attach, 1], body: [attach, 1]}, 'bad'],
          \ ['dG on Attach', [attach . ',$delete _'],
          \   #{attach: [attach, 1], body: [attach, 1]}, 'bad'],
          \ ['dd on Subject', [(attach - 1) . 'delete _'],
          \   #{subject: [attach - 1, 1], attach: [attach - 1, 1], body: [attach, 1]}, 'bad'],
          \ ['J on Attach', [attach . 'join'],
          \   #{body: [attach, 2]}, 'bad'],
          \ ['dG on the body', [(attach + 1) . ',$delete _'],
          \   #{body: [attach + 1, 1]}, 'body'],
          \ ['vGd on the empty Attach line', [attach . 'normal! vG$d'],
          \   #{body: [attach, 1]}, 'body'],
          \ ]
      let got = s:validate_as_neovim(edit, marks)
      if got !=# want
        call s:fail('compose_last_field_deleted_on_neovim', what . ': ' . got . ', want ' . want)
      endif
    endfor
  finally
    call s:close_all()
  endtry
endfunction

" Joining the body's first line to the last field's is undone as joining
" two fields is, not taken for a deleted body: the rule comes up to the
" field's line with the text.
function! s:case_compose_body_joined() abort
  let h = s:open_compose()
  let attach = h + 5
  set backspace=indent,eol,start
  try
    execute attach . 'normal! Aone.txt'
    doautocmd <nomodeline> TextChanged
    let before = getline(1, '$')
    for [what, keys] in [['J', attach . 'normal! J'], ['<BS>', (attach + 1) . "normal! i\<BS>"]]
      execute keys
      redir => message
      doautocmd <nomodeline> TextChanged
      redir END
      if getline(1, '$') !=# before || message !~# 'can be edited but not removed or joined'
            \ || s:draft_function('field_at')(bufnr('%'), attach + 1) !=# 'body'
        call s:fail('compose_body_joined', what . ': ' . string(getline(1, '$')) . ', said ' . string(message))
      endif
    endfor
    " An undone change leaves the cursor known: a line opened above the
    " body is the body's still.
    call s:go(attach + 1)
    execute "normal! Onew\<Esc>"
    doautocmd <nomodeline> TextChanged
    if s:fields_from(attach) !=# ['attach', 'body', 'body']
      call s:fail('compose_body_joined', 'O on the body afterwards: ' . string(s:fields_from(attach)))
    endif
    execute (attach + 1) . 'delete _'
    doautocmd <nomodeline> TextChanged
    " The body itself deleted: an empty one.
    execute (attach + 1) . ',$delete _'
    doautocmd <nomodeline> TextChanged
    if getline(1, '$') !=# before[: attach - 1] + ['']
          \ || s:draft_function('field_at')(bufnr('%'), attach + 1) !=# 'body'
      call s:fail('compose_body_joined', 'deleting the body: ' . string(getline(1, '$')))
    endif
  finally
    set backspace&
    call s:close_all()
  endtry
endfunction

" The fields of the compose buffer's lines from {first} on.
function! s:fields_from(first) abort
  let Field = s:draft_function('field_at')
  return map(range(a:first, line('$')), {_, lnum -> Field(bufnr('%'), lnum)})
endfunction

" Moves to line {lnum} of the compose buffer as a user would: the plugin
" hears of it.
function! s:go(lnum) abort
  call cursor(a:lnum, 1)
  doautocmd <nomodeline> CursorMoved
endfunction

" A line opened from the line above it (o, p) is one more of that
" line's field, and one opened from the body's first line (O, P, <CR> at
" its start) is the body's: wherever the editor leaves the mark the new
" line took the place of. Vim moves it down with its line, so there the
" body's case is the one to mend; Neovim leaves it on the new line, which
" is set up here by placing the marks as it would have them.
function! s:case_compose_opened_lines() abort
  let h = s:open_compose()
  let [subject, attach, body] = [h + 4, h + 5, h + 6]
  let Place = s:draft_function('place')
  let Positions = s:draft_function('positions')
  try
    for [what, from, keys, want] in [
          \ ['O on the body', body, "Onew\<Esc>", ['subject', 'attach', 'body', 'body']],
          \ ['P on the body', body, 'yyP', ['subject', 'attach', 'body', 'body']],
          \ ['<CR> at the start of the body', body, "0i\<CR>\<Esc>", ['subject', 'attach', 'body', 'body']],
          \ ['o on Attach', attach, "onew\<Esc>", ['subject', 'attach', 'attach', 'body']],
          \ ['p on Attach', attach, 'yyp', ['subject', 'attach', 'attach', 'body']],
          \ ['o on Subject', subject, "onew\<Esc>", ['subject', 'subject', 'attach', 'body']],
          \ ]
      for neovim in [v:false, v:true]
        call s:go(from)
        let rows = map(Positions(bufnr('%')), {_, p -> p[0]})
        let saved = &eventignore
        set eventignore=all
        try
          execute 'normal! ' . keys
          if neovim
            " The marks after the new line a line down, the one on it
            " left there.
            let new = keys =~# '^o\|^yyp' ? from + 1 : from
            call map(rows, {_, row -> row > new ? row + 1 : row})
            call Place(bufnr('%'), rows)
          endif
        finally
          let &eventignore = saved
        endtry
        doautocmd <nomodeline> TextChanged
        let got = s:fields_from(subject)[: 3]
        let with = getline(1, '$')
        silent undo
        doautocmd <nomodeline> TextChanged
        let undone = s:fields_from(subject)[: 2]
        " Redone from elsewhere: the lines are whose they were.
        call s:go(from == body ? attach : body)
        silent redo
        if neovim
          call Place(bufnr('%'), rows)
        endif
        doautocmd <nomodeline> TextChanged
        if got !=# want || undone !=# ['subject', 'attach', 'body']
              \ || getline(1, '$') !=# with || s:fields_from(subject)[: 3] !=# want
          call s:fail('compose_opened_lines', printf('%s%s: %s, undone %s, redone %s, want %s', what,
                \ neovim ? ' (Neovim''s marks)' : '', string(got), string(undone),
                \ string(s:fields_from(subject)[: 3]), string(want)))
        endif
        silent undo
        doautocmd <nomodeline> TextChanged
      endfor
    endfor
    " An empty line put in above the empty Attach line reads the same as
    " one put in under it, above the body, but for where the labels are:
    " the body's first line is not taken for the place it went in.
    call s:go(body)
    call append(subject, '')
    doautocmd <nomodeline> TextChanged
    if s:fields_from(subject)[: 3] !=# ['subject', 'subject', 'attach', 'body']
      call s:fail('compose_opened_lines', 'a line under Subject: ' . string(s:fields_from(subject)))
    endif
  finally
    call s:close_all()
  endtry
endfunction

" --------------------------------------------------------------------------
" Choosing the account to send from.

" Opens the picker for {account} in a new window, the way a popup would,
" its callback recording [the chosen name, the window it ran in] in
" {chosen}; returns the lines below the header.
function! s:open_sender_picker(account, anchor, chosen) abort
  new
  call goda_himalaya#sender#render(a:account, {a -> add(a:chosen, [a, win_getid()])}, a:anchor)
  return getline(goda_himalaya#header#lines() + 1, '$')
endfunction

" Runs {Body} with {accounts} as the accounts registry, which is emptied
" again afterwards even if {Body} throws, so that no later case sees it.
function! s:with_accounts(accounts, Body) abort
  call goda_himalaya#config(#{accounts: a:accounts})
  try
    call a:Body()
  finally
    call goda_himalaya#config(#{accounts: []})
    call s:close_all()
  endtry
endfunction

" The picker starts on the given account, lists the registry's accounts by
" their labels, and hands the chosen name back in the window it came from.
function! s:case_sender_picker() abort
  call s:with_accounts([#{name: 'work', display_name: 'Work'}, #{name: 'home'}, #{name: 'club'}],
        \ function('s:sender_picker'))
endfunction

function! s:sender_picker() abort
  let anchor = win_getid()
  let chosen = []
  let lines = s:open_sender_picker('home', anchor, chosen)
  if lines !=# ['Work', 'home', 'club']
    call s:fail('sender_picker', 'lines ' . string(lines))
  endif
  if &filetype !=# 'goda-himalaya-sender-picker' || goda_himalaya#sender#current() !=# 'home'
    call s:fail('sender_picker', 'starts on ' . string(goda_himalaya#sender#current()))
  endif
  normal! j
  call goda_himalaya#sender#select()
  if chosen !=# [['club', anchor]] || win_getid() != anchor || winnr('$') != 1
    call s:fail('sender_picker', printf('chose %s, %d windows', string(chosen), winnr('$')))
  endif
  " No account to start on (the bundle's cursor was on no message): the
  " first one, and nothing is added to the list.
  let lines = s:open_sender_picker('', anchor, chosen)
  if lines !=# ['Work', 'home', 'club'] || goda_himalaya#sender#current() !=# 'work'
    call s:fail('sender_picker', printf('no account: %s, starts on %s', string(lines),
          \ string(goda_himalaya#sender#current())))
  endif
endfunction

" An account the registry leaves out, as a bundle's source may be, is
" still offered, the cursor on it: <CR> alone composes from the account of
" the message, as it did before there was a picker.
function! s:case_sender_picker_unregistered() abort
  call s:with_accounts([#{name: 'work', display_name: 'Work'}, #{name: 'home'}],
        \ function('s:sender_picker_unregistered'))
endfunction

function! s:sender_picker_unregistered() abort
  let anchor = win_getid()
  let chosen = []
  let lines = s:open_sender_picker('other', anchor, chosen)
  if lines !=# ['Work', 'home', 'other']
    call s:fail('sender_picker_unregistered', 'lines ' . string(lines))
  endif
  call goda_himalaya#sender#select()
  if chosen !=# [['other', anchor]]
    call s:fail('sender_picker_unregistered', 'chose ' . string(chosen))
  endif
endfunction

" With no registry the accounts are himalaya's own; with none there
" either, the list is a placeholder that <CR> does nothing on.
function! s:case_sender_picker_no_registry() abort
  let s:answer = #{accounts: [#{name: 'a', default: v:true, backends: []},
        \ #{name: 'b', default: v:false, backends: []}]}
  let anchor = win_getid()
  let chosen = []
  let lines = s:open_sender_picker('b', anchor, chosen)
  if lines !=# ['a', 'b'] || goda_himalaya#sender#current() !=# 'b'
    call s:fail('sender_picker_no_registry', printf('%s, starts on %s', string(lines),
          \ string(goda_himalaya#sender#current())))
  endif
  call s:close_all()
  let s:answer = #{accounts: []}
  let anchor = win_getid()
  let lines = s:open_sender_picker('', anchor, chosen)
  let picker = win_getid()
  call goda_himalaya#sender#select()
  if lines !=# ['(no accounts)'] || !empty(chosen) || win_getid() != picker
    call s:fail('sender_picker_no_registry', printf('empty: %s, chose %s', string(lines), string(chosen)))
  endif
  call s:close_all()
endfunction

" --------------------------------------------------------------------------

" --------------------------------------------------------------------------
" Opening in the browser.

" $BROWSER's first entry is a shell command line: %s takes the path, which
" is otherwise appended, shell-quoted either way.
function! s:case_browser_command() abort
  let path = "/tmp/it's & here.html"
  let q = shellescape(path)
  for [browser, want] in [
        \ ['', ''], [' : ', ''],
        \ ['tb', 'tb ' . q],
        \ ['tb open --split right', 'tb open --split right ' . q],
        \ ['tb open %s --split right', 'tb open ' . q . ' --split right'],
        \ [':first %s:second', 'first ' . q]]
    let got = goda_himalaya#_browser_command(path, browser)
    if got !=# want
      call s:fail('browser_command', printf('%s: got %s, want %s', string(browser), string(got), string(want)))
    endif
  endfor
endfunction

" Open in browser hands the HTML part's temp file to $BROWSER, with its own
" arguments, rather than to the system's default application.
function! s:case_browser_open() abort
  let dir = tempname()
  call mkdir(dir, 'p')
  let script = dir . '/browser'
  let record = dir . '/args'
  call writefile(['#!/bin/sh', 'printf "%s\n" "$@" > ' . shellescape(record)], script)
  call setfperm(script, 'rwx------')
  let saved = $BROWSER
  let $BROWSER = script . ' --flag'
  try
    let s:answer = #{html: '<p>hello</p>'}
    if !goda_himalaya#open_in_browser('a', 'INBOX', '7')
      call s:fail('browser_open', 'open_in_browser returned false')
      return
    endif
    " $BROWSER runs in the background.
    for _ in range(40)
      if filereadable(record)
        break
      endif
      sleep 50m
    endfor
    let args = filereadable(record) ? readfile(record) : []
    if len(args) != 2 || args[0] !=# '--flag' || args[1] !~# '\.html$'
      call s:fail('browser_open', 'browser got ' . string(args))
      return
    endif
    if readfile(args[1]) !=# ['<p>hello</p>']
      call s:fail('browser_open', 'the file holds ' . string(readfile(args[1])))
    endif
  finally
    let $BROWSER = saved
    call delete(dir, 'rf')
  endtry
endfunction

" --------------------------------------------------------------------------
" The finder's rows.

" A row names its account by its display_name, and its mailbox unless that
" is the inbox; an unregistered account by its name.
function! s:case_finder_row_label() abort
  call goda_himalaya#config(#{accounts: [#{name: 'work', display_name: 'Work Mail'}]})
  try
    runtime autoload/goda_himalaya/finder.vim
    let sid = getscriptinfo(#{name: 'autoload/goda_himalaya/finder.vim'})[0].sid
    let Render = function('<SNR>' . sid . '_render_line')
    let row = #{date: '2026-12-14T10:00', sender: 'Alice', subject: 'Budget', flags: ['seen']}
    for [account, mailbox, want] in [['work', 'INBOX', 'Work Mail '],
          \ ['work', 'Archive', 'Work Mail/Archive '], ['home', 'INBOX', 'home ']]
      let line = Render(extend(#{account: account, mailbox: mailbox}, row))
      if stridx(line, '    ' . want) !=# 0
        call s:fail('finder_row_label', string([account, mailbox]) . ': ' . string(line))
      endif
    endfor
  finally
    call goda_himalaya#config(#{accounts: []})
  endtry
endfunction

function! s:main() abort
  let cases = ['preview_index_first', 'preview_index_late', 'preview_index_fetch_failed',
        \ 'preview_index_after_failed_fetch', 'preview_index_keeps_view',
        \ 'preview_index_none', 'compose_complete', 'compose_present',
        \ 'compose_omnifunc_at_column_one', 'compose_attach',
        \ 'compose_send_without_attach', 'compose_attach_literal',
        \ 'compose_attach_structure', 'compose_last_field_deleted_on_neovim',
        \ 'compose_body_joined', 'compose_opened_lines', 'sender_picker',
        \ 'sender_picker_unregistered', 'sender_picker_no_registry',
        \ 'browser_command', 'browser_open', 'finder_row_label']
  for name in cases
    try
      call call('s:case_' . name, [])
    catch
      call s:fail(name, 'EXCEPTION ' . v:exception . ' at ' . v:throwpoint)
      call s:close_all()
    endtry
  endfor
  call add(s:out, printf('%d cases, %d failed', len(cases), s:failed))
  call writefile(s:out, $GH_CASES_OUT ==# '' ? '/dev/stdout' : $GH_CASES_OUT)
  return s:failed
endfunction

if v:version < 901
  call writefile(['SKIP: needs Vim 9.1 or later'], $GH_CASES_OUT ==# '' ? '/dev/stdout' : $GH_CASES_OUT)
  qall!
endif
try
  let s:rc = s:main()
catch
  call writefile(['FAIL harness: ' . v:exception . ' at ' . v:throwpoint],
        \ $GH_CASES_OUT ==# '' ? '/dev/stdout' : $GH_CASES_OUT)
  let s:rc = 1
endtry
if s:rc
  cquit 1
endif
qall!
