" Example tests for the merged mailbox view's own Vim side
" (autoload/goda_himalaya/mailbox.vim), which nothing else exercises.
"
"   vim -u NONE -i NONE -N -es -S test/mailbox_cases.vim
"
" Environment:
"   GH_CASES_OUT  where the report goes (default /dev/stdout)
" Exits 0 when every case passed, 1 otherwise.
"
" Cases, not a fuzz run: a merged view's answers come from mergeSources and
" fetchNewSince on the Go side, and re-implementing what those MEAN in a Vim
" fake would only test the fake. So the Go side owns that (merge_test.go,
" fetchnew_test.go) and this owns the seam -- what mailbox.vim does with an
" answer once it has one. Fixed answers, real entry points, real rendering.

set nocompatible noswapfile hidden nomore shortmess+=I
let s:root = fnamemodify(resolve(expand('<sfile>:p')), ':h:h')
execute 'set runtimepath^=' . fnameescape(s:root)
execute 'set runtimepath^=' . fnameescape(s:root . '/test/rtp')
filetype plugin on

let s:out = []
let s:failed = 0

function! s:fail(case, why) abort
  let s:failed += 1
  call add(s:out, printf('FAIL %s: %s', a:case, a:why))
endfunction

" --------------------------------------------------------------------------
" The seam: every request the view makes lands here. s:answer holds what the
" next mailboxViewMore/mailboxViewNew will be told, and s:calls records what
" was asked, so a case can assert on both.

let s:answer = {}
let s:calls = []
let s:held = {}

function! s:serve(method, args) abort
  call add(s:calls, a:method)
  if a:method ==# 'mailboxViewMore' || a:method ==# 'mailboxViewNew'
    let reply = get(s:answer, a:method, #{envelopes: [], error: ''})
    if get(reply, '_hold', 0)
      let s:held = #{cb: a:args[0], token: a:args[1], reply: reply}
      return v:true
    endif
    call call(a:args[0], [a:args[1], reply])
    return v:true
  endif
  return {}
endfunction
let g:GodaFakeRequest = function('s:serve')

function! s:envelope(id, account, mailbox, date, at) abort
  return #{id: a:id, account: a:account, mailbox: a:mailbox, date: a:date,
        \ at: a:at, subject: 'S' . a:id . 'E', from: [], to: [],
        \ sender: 'x', flags: [], source: 0}
endfunction

" Opens the view with {envelopes} already in it, nothing in flight.
"
" A fresh registry name per case, never a reused one: goda_himalaya#mailbox#
" open() keeps an existing buffer's state when one of that name is already
" around, so a case that reused the name would inherit the previous case's
" b:himalaya_* and silently test the wrong thing.
let s:cases = 0
function! s:open_with(envelopes, exhausted) abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{custom_mailbox: [
        \ #{name: name, sources: [#{account: 'a', mailbox: 'INBOX'}]}]})
  let s:answer = #{mailboxViewMore: #{envelopes: a:envelopes, error: '', exhausted: a:exhausted}}
  let s:calls = []
  silent call goda_himalaya#mailbox#open(name)
  return bufnr('%')
endfunction

function! s:ids() abort
  return map(copy(b:himalaya_envelopes), 'v:val.id')
endfunction

function! s:cleanup(bufnr) abort
  silent! execute 'bwipeout!' a:bufnr
endfunction

" --------------------------------------------------------------------------
" The cross-language order contract. test/merge_order.json is shared with
" TestMergeOrderGolden, which checks the SAME input against byDateDesc on the
" Go side: a row merged here has to land where a re-merge there would put it,
" and only these two tests together say so.

function! s:case_order() abort
  let golden = json_decode(join(readfile(s:root . '/test/merge_order.json'), "\n"))
  let rows = map(copy(golden.envelopes),
        \ {_, e -> s:envelope(e.id, e.account, e.mailbox, e.date, e.at)})
  let by_id = {}
  for row in rows
    let by_id[row.id] = row
  endfor
  " Split the golden order in two, each half still in order, so that merging
  " them has to rebuild the whole: the odd ones are what the view holds, the
  " even ones what a fetch answers with.
  let old = []
  let new = []
  for i in range(len(golden.order))
    call add(i % 2 ? old : new, by_id[golden.order[i]])
  endfor
  let bufnr = s:open_with(old, v:true)
  let s:answer = #{mailboxViewNew: #{envelopes: new, error: '', unbounded: [], failed: []}}
  silent call goda_himalaya#mailbox#fetch_new_mail()
  if s:ids() !=# golden.order
    call s:fail('order', printf("merged %s, golden says %s", string(s:ids()), string(golden.order)))
  elseif line('$') != len(golden.order)
    call s:fail('order', printf('%d rows, %d lines', len(golden.order), line('$')))
  endif
  call s:cleanup(bufnr)
endfunction

" The cursor follows its own envelope, not its line number, when rows go in
" above it.
"
" Deliberately NOT the last row, and more than one row arriving: s:render()
" empties the buffer and appends, which happens to leave the cursor on the
" LAST line, so a case whose answer is the last row passes even with the
" cursor restore taken out.
function! s:case_cursor() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000),
        \ s:envelope('o2', 'a', 'INBOX', '2026-01-01T00:00:00Z', 1767225600),
        \ s:envelope('o3', 'a', 'INBOX', '2025-12-31T00:00:00Z', 1767139200)]
  let bufnr = s:open_with(old, v:true)
  call cursor(2, 1)
  if get(goda_himalaya#mailbox#current(), 'id', '') !=# 'o2'
    call s:fail('cursor', 'the case did not start on o2')
    call s:cleanup(bufnr)
    return
  endif
  let s:answer = #{mailboxViewNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-04T00:00:00Z', 1767484800),
        \ s:envelope('n2', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: []}}
  silent call goda_himalaya#mailbox#fetch_new_mail()
  let here = goda_himalaya#mailbox#current()
  if get(here, 'id', '') !=# 'o2'
    call s:fail('cursor', printf('cursor landed on %s, want o2', string(get(here, 'id', ''))))
  elseif line('.') != 4
    call s:fail('cursor', printf('o2 is on line %d, want 4', line('.')))
  endif
  call s:cleanup(bufnr)
endfunction

" A source that could not be reached is reported, and the rows stay.
function! s:case_failed() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:true)
  let s:answer = #{mailboxViewNew: #{envelopes: [], error: '',
        \ unbounded: [], failed: ['a/INBOX']}}
  let s:calls = []
  silent call goda_himalaya#mailbox#fetch_new_mail()
  if s:ids() !=# ['o1']
    call s:fail('failed', printf('rows became %s, want them kept', string(s:ids())))
  elseif index(s:calls, 'mailboxViewMore') >= 0
    call s:fail('failed', 'a failed source should not force a re-merge')
  endif
  call s:cleanup(bufnr)
endfunction

" A source whose arrivals cannot be bounded falls back to a full re-merge,
" exactly once however many windows show the buffer.
function! s:case_unbounded() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:false)
  split
  let s:answer = #{mailboxViewNew: #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []},
        \ mailboxViewMore: #{envelopes: old, error: '', exhausted: v:true}}
  let s:calls = []
  silent call goda_himalaya#mailbox#fetch_new_mail()
  let remerges = len(filter(copy(s:calls), 'v:val ==# "mailboxViewMore"'))
  if remerges != 1
    call s:fail('unbounded', printf('%d re-merges for 2 windows, want 1', remerges))
  endif
  if get(b:, 'himalaya_mailbox_spinner_active', v:false)
    call s:fail('unbounded', 'the spinner was left running')
  endif
  only
  call s:cleanup(bufnr)
endfunction

" An answer that lands while no window shows the buffer leaves it renderable
" rather than stuck behind a spinner.
function! s:case_hidden() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:true)
  let s:held = {}
  let s:answer = #{mailboxViewNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: [], _hold: 1}}
  silent call goda_himalaya#mailbox#fetch_new_mail()
  enew
  let scratch = bufnr('%')
  call call(s:held.cb, [s:held.token, s:held.reply])
  if !getbufvar(bufnr, 'himalaya_mailbox_needs_render', v:false)
    call s:fail('hidden', 'nothing marked the buffer as needing a render')
  endif
  " copy() first: getbufvar() hands back the buffer's own list, and map()
  " rewrites in place, so mapping it here would REPLACE the envelopes with
  " their ids and the next render would draw from strings.
  let held = copy(getbufvar(bufnr, 'himalaya_envelopes', []))
  if index(map(held, 'v:val.id'), 'n1') < 0
    call s:fail('hidden', 'the arrival was not kept for the next render')
  endif
  execute 'buffer' bufnr
  silent! execute 'bwipeout!' scratch
  call s:cleanup(bufnr)
endfunction

" --------------------------------------------------------------------------

function! s:main() abort
  for name in ['order', 'cursor', 'failed', 'unbounded', 'hidden']
    try
      call call('s:case_' . name, [])
    catch
      call s:fail(name, 'EXCEPTION ' . v:exception . ' at ' . v:throwpoint)
    endtry
  endfor
  call add(s:out, printf('5 cases, %d failed', s:failed))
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
  call writefile(['FAIL harness: ' . v:exception . ' at ' . v:throwpoint], '/dev/stdout')
  let s:rc = 1
endtry
if s:rc
  cquit 1
endif
qall!
