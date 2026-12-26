" Example tests for the merged mailbox view's own Vim side
" (autoload/goda_himalaya/bundle.vim), which nothing else exercises.
"
"   vim -u NONE -i NONE -N -es -S test/bundle_cases.vim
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
" GH_HEADER: the header mode to run under, 'buffer' (default) or 'none'
" (no header line; 'winbar' draws the same as 'none' in the buffer).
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
" The seam: every request the view makes lands here. s:answer holds what the
" next bundleMore/bundleNew will be told, and s:calls records what
" was asked, so a case can assert on both.

let s:answer = {}
let s:calls = []
let s:held = {}
" The arguments of the last bundleMore asked for.
let s:more_args = []

function! s:serve(method, args) abort
  call add(s:calls, a:method)
  if a:method ==# 'bundleMore'
    let s:more_args = a:args
  endif
  if a:method ==# 'bundleMore' || a:method ==# 'bundleNew'
    let reply = get(s:answer, a:method, #{envelopes: [], error: ''})
    if get(reply, '_hold', 0)
      let s:held = #{cb: a:args[0], token: a:args[1], reply: reply}
      return v:true
    endif
    call call(a:args[0], [a:args[1], reply])
    return v:true
  elseif a:method ==# 'listMore' && has_key(s:answer, 'listMore')
    " An envelope list's load-more: {callback, token, account, mailbox,
    " page, size}, answered with s:answer.listMore. Without one it is
    " never answered, as before.
    call call(a:args[0], [a:args[1], s:answer.listMore])
    return v:true
  elseif a:method ==# 'mailboxesAsync'
    " Mailbox roles for the sender column: accepted, never answered, so
    " every row shows its sender, as before the roles are known.
    return v:true
  elseif a:method ==# 'async'
    " goda_himalaya#async(): {callback, token, method, args}. Every action
    " succeeds at once; what it did is recorded like any other call.
    call add(s:calls, a:args[2])
    " An envelope list's own page: s:answer.list, whatever page is asked
    " -- or, with s:answer.lists, its first entry, taken off for each page
    " asked, and an empty page (the mailbox's end) once none is left. With
    " s:answer.listError the page fails with that instead.
    if a:args[2] ==# 'list' && has_key(s:answer, 'lists')
      let result = empty(s:answer.lists) ? [] : remove(s:answer.lists, 0)
    else
      let result = a:args[2] ==# 'list' ? get(s:answer, 'list', []) : v:true
    endif
    let error = a:args[2] ==# 'list' ? get(s:answer, 'listError', '') : ''
    call call(a:args[0], [a:args[1], #{result: empty(error) ? result : v:null, error: error}])
    return v:true
  endif
  return {}
endfunction
let g:GodaFakeRequest = function('s:serve')

" Every GodaHimalaya:NewMail, as [bufnr, ids, auto].
let s:new_mail = []
augroup cases_new_mail
  autocmd!
  autocmd User GodaHimalaya:NewMail call add(s:new_mail,
        \ [bufnr('%'), map(copy(b:himalaya_new_mail), 'v:val.id'), b:himalaya_new_mail_auto])
augroup END

function! s:envelope(id, account, mailbox, date, at) abort
  return #{id: a:id, account: a:account, mailbox: a:mailbox, date: a:date,
        \ at: a:at, subject: 'S' . a:id . 'E', from: [], to: [],
        \ sender: 'x', flags: [], source: 0}
endfunction

" Opens the view with {envelopes} already in it, nothing in flight.
"
" A fresh registry name per case, never a reused one: goda_himalaya#bundle#
" open() keeps an existing buffer's state when one of that name is already
" around, so a case that reused the name would inherit the previous case's
" b:himalaya_* and silently test the wrong thing.
let s:cases = 0
function! s:open_with(envelopes, exhausted) abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{bundles: [
        \ #{name: name, sources: [#{account: 'a', mailbox: 'INBOX'}]}]})
  let s:answer = #{bundleMore: #{envelopes: a:envelopes, error: '', exhausted: a:exhausted}}
  let s:calls = []
  silent call goda_himalaya#bundle#open(name)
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
  let s:answer = #{bundleNew: #{envelopes: new, error: '', unbounded: [], failed: []}}
  silent call goda_himalaya#bundle#fetch_new_mail()
  if s:ids() !=# golden.order
    call s:fail('order', printf("merged %s, golden says %s", string(s:ids()), string(golden.order)))
  elseif line('$') != len(golden.order) + goda_himalaya#header#lines()
    call s:fail('order', printf('%d rows and a header, %d lines', len(golden.order), line('$')))
  endif
  call s:cleanup(bufnr)
endfunction

" The cursor follows its own envelope, not its line number, when rows go in
" above it.
"
" Deliberately NOT the last row, and more than one row arriving: redrawing
" the buffer can leave the cursor on the LAST line, so a case whose answer is
" the last row would pass even with the cursor restore taken out.
function! s:case_cursor() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000),
        \ s:envelope('o2', 'a', 'INBOX', '2026-01-01T00:00:00Z', 1767225600),
        \ s:envelope('o3', 'a', 'INBOX', '2025-12-31T00:00:00Z', 1767139200)]
  let bufnr = s:open_with(old, v:true)
  call cursor(2 + goda_himalaya#header#lines(), 1)
  if get(goda_himalaya#bundle#current(), 'id', '') !=# 'o2'
    call s:fail('cursor', 'the case did not start on o2')
    call s:cleanup(bufnr)
    return
  endif
  let s:answer = #{bundleNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-04T00:00:00Z', 1767484800),
        \ s:envelope('n2', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: []}}
  silent call goda_himalaya#bundle#fetch_new_mail()
  let here = goda_himalaya#bundle#current()
  if get(here, 'id', '') !=# 'o2'
    call s:fail('cursor', printf('cursor landed on %s, want o2', string(get(here, 'id', ''))))
  elseif line('.') != 4 + goda_himalaya#header#lines()
    call s:fail('cursor', printf('o2 is on line %d, want %d ([header,] n1, n2, o1, o2)',
          \ line('.'), 4 + goda_himalaya#header#lines()))
  endif
  call s:cleanup(bufnr)
endfunction

" A source that could not be reached is reported, and the rows stay.
function! s:case_failed() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:true)
  let s:answer = #{bundleNew: #{envelopes: [], error: '',
        \ unbounded: [], failed: ['a/INBOX']}}
  let s:calls = []
  silent call goda_himalaya#bundle#fetch_new_mail()
  if s:ids() !=# ['o1']
    call s:fail('failed', printf('rows became %s, want them kept', string(s:ids())))
  elseif index(s:calls, 'bundleMore') >= 0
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
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []},
        \ bundleMore: #{envelopes: old, error: '', exhausted: v:true}}
  let s:calls = []
  silent call goda_himalaya#bundle#fetch_new_mail()
  let remerges = len(filter(copy(s:calls), 'v:val ==# "bundleMore"'))
  if remerges != 1
    call s:fail('unbounded', printf('%d re-merges for 2 windows, want 1', remerges))
  endif
  if goda_himalaya#header#busy(bufnr)
    call s:fail('unbounded', 'the header still says something is running')
  endif
  only
  call s:cleanup(bufnr)
endfunction

" An answer that lands while no window shows the buffer is drawn into it all
" the same, and its header stops saying it is running.
function! s:case_hidden() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:true)
  let s:held = {}
  let s:answer = #{bundleNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: [], _hold: 1}}
  silent call goda_himalaya#bundle#fetch_new_mail()
  enew
  let scratch = bufnr('%')
  call call(s:held.cb, [s:held.token, s:held.reply])
  " copy() first: getbufvar() hands back the buffer's own list, and map()
  " rewrites in place, so mapping it here would REPLACE the envelopes with
  " their ids and the next render would draw from strings.
  let held = copy(getbufvar(bufnr, 'himalaya_envelopes', []))
  if index(map(held, 'v:val.id'), 'n1') < 0
    call s:fail('hidden', 'the arrival was not kept')
  elseif len(getbufline(bufnr, 1, '$')) != 2 + goda_himalaya#header#lines()
        \ || getbufline(bufnr, 1 + goda_himalaya#header#lines())[0] !~# 'Sn1E'
    call s:fail('hidden', 'the hidden buffer was not redrawn: ' . string(getbufline(bufnr, 1, '$')))
  elseif goda_himalaya#header#busy(bufnr)
    call s:fail('hidden', 'the header still says something is running')
  endif
  execute 'buffer' bufnr
  silent! execute 'bwipeout!' scratch
  call s:cleanup(bufnr)
endfunction

" A row deleted while a refresh is in flight stays gone when that refresh
" lands with it still in (it may have read the mailbox before the delete),
" and a flag toggle shows on its row once the request has answered.
function! s:case_gone() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000),
        \ s:envelope('o2', 'a', 'INBOX', '2026-01-01T00:00:00Z', 1767225600)]
  let bufnr = s:open_with(old, v:true)
  let s:held = {}
  let s:answer = #{bundleMore: #{envelopes: deepcopy(old), error: '', exhausted: v:true, _hold: 1}}
  silent call goda_himalaya#bundle#refresh_all()
  call cursor(2 + goda_himalaya#header#lines(), 1)
  let s:calls = []
  silent call goda_himalaya#bundle#delete_current()
  if index(s:calls, 'delete') < 0
    call s:fail('gone', 'no delete was requested: ' . string(s:calls))
  elseif s:ids() !=# ['o1']
    call s:fail('gone', printf('rows after the delete are %s, want [o1]', string(s:ids())))
  endif
  call call(s:held.cb, [s:held.token, s:held.reply])
  if s:ids() !=# ['o1']
    call s:fail('gone', printf('the refresh brought back %s, want [o1]', string(s:ids())))
  elseif line('$') != 1 + goda_himalaya#header#lines()
    call s:fail('gone', printf('%d lines for one row', line('$')))
  endif
  call cursor(1 + goda_himalaya#header#lines(), 1)
  silent call goda_himalaya#bundle#mark(v:true, 'seen')
  if index(b:himalaya_envelopes[0].flags, 'seen') < 0
    call s:fail('gone', 'mark seen did not mark the row seen')
  elseif getline(1 + goda_himalaya#header#lines())[1] !=# ' '
    call s:fail('gone', 'the row still shows N: ' . string(getline(1 + goda_himalaya#header#lines())))
  endif
  if goda_himalaya#header#busy(bufnr)
    call s:fail('gone', 'the header still says something is running')
  endif
  call s:cleanup(bufnr)
endfunction

" An automatic fetch (goda_himalaya#bundle#fetch_new_mail_for() with
" {auto}) merges what arrived like gR does but says nothing about it, and
" reports an error only when it differs from the last one it reported --
" so the same unreachable source is reported once, and again only after a
" fetch has succeeded in between.
function! s:case_auto() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  let bufnr = s:open_with(old, v:true)
  let arrived = #{bundleNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: []}}
  let unreachable = #{bundleNew: #{envelopes: [], error: '',
        \ unbounded: [], failed: ['a/INBOX']}}
  messages clear
  let s:new_mail = []
  let s:answer = arrived
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:ids() !=# ['n1', 'o1']
    call s:fail('auto', printf('rows became %s, want [n1, o1]', string(s:ids())))
  endif
  if s:new_mail !=# [[bufnr, ['n1'], v:true]]
    call s:fail('auto', 'NewMail fired as ' . string(s:new_mail))
  endif
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "^himalaya:"')
  if !empty(said)
    call s:fail('auto', 'an arrival was reported: ' . string(said))
  endif
  if goda_himalaya#header#busy(bufnr)
    call s:fail('auto', 'the header still says something is running')
  endif
  let s:answer = unreachable
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "could not reach"')
  if len(said) != 1
    call s:fail('auto', printf('the same error was reported %d times, want once', len(said)))
  endif
  if len(s:new_mail) != 1
    call s:fail('auto', 'NewMail fired with nothing new: ' . string(s:new_mail))
  endif
  let s:answer = arrived
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  let s:answer = unreachable
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "could not reach"')
  if len(said) != 2
    call s:fail('auto', printf('reported %d times, want it again after a success', len(said)))
  endif
  call s:cleanup(bufnr)
endfunction

" The heartbeat (goda_himalaya#auto#_tick()): fetches for a shown list
" once its interval has passed since its last fetch, one list at a time,
" never for a hidden one, and nothing while one is still running.
function! s:case_heartbeat() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  call goda_himalaya#config(#{auto_fetch_interval: 60})
  let first = s:open_with(old, v:true)
  let now = localtime()
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: []}}
  let s:calls = []
  if goda_himalaya#auto#_tick(now + 30) != -1 || index(s:calls, 'bundleNew') >= 0
    call s:fail('heartbeat', 'fetched before the interval passed since opening')
  endif
  if goda_himalaya#auto#_tick(now + 61) != first || index(s:calls, 'bundleNew') < 0
    call s:fail('heartbeat', 'did not fetch once the interval passed')
  endif
  " Two lists shown: the one fetched longest ago goes first, and only one
  " starts while the other is still running.
  let second = s:open_with(old, v:true)
  execute 'sbuffer' first
  call setbufvar(first, 'himalaya_fetched_at', now - 100)
  call setbufvar(second, 'himalaya_fetched_at', now - 200)
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: [], _hold: 1}}
  let s:held = {}
  if goda_himalaya#auto#_tick(now) != second
    call s:fail('heartbeat', 'the list fetched longest ago did not go first')
  endif
  let s:calls = []
  if goda_himalaya#auto#_tick(now) != -1 || index(s:calls, 'bundleNew') >= 0
    call s:fail('heartbeat', 'started a second fetch while one was running')
  endif
  call call(s:held.cb, [s:held.token, s:held.reply])
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: []}}
  if goda_himalaya#auto#_tick(now) != first
    call s:fail('heartbeat', 'the other list was not fetched once the first was done')
  endif
  " Hidden: not fetched for, however long ago.
  only
  execute 'buffer' first
  call setbufvar(second, 'himalaya_fetched_at', 0)
  call setbufvar(first, 'himalaya_fetched_at', now)
  let s:calls = []
  if goda_himalaya#auto#_tick(now) != -1 || index(s:calls, 'bundleNew') >= 0
    call s:fail('heartbeat', 'fetched for a hidden list')
  endif
  " A value that is not a number of seconds is ignored; 0 turns it off.
  silent! call goda_himalaya#config(#{auto_fetch_interval: '5m'})
  if goda_himalaya#auto_fetch_interval() != 60
    call s:fail('heartbeat', 'a string interval was not ignored')
  endif
  call goda_himalaya#config(#{auto_fetch_interval: 10})
  if goda_himalaya#auto_fetch_interval() != 60
    call s:fail('heartbeat', 'an interval under 60 was not raised to 60')
  endif
  if !goda_himalaya#auto#running()
    call s:fail('heartbeat', 'the heartbeat is not running with an interval set')
  endif
  call goda_himalaya#config(#{auto_fetch_interval: 0})
  if goda_himalaya#auto#running()
    call s:fail('heartbeat', 'the heartbeat is still running with the interval at 0')
  endif
  call s:cleanup(second)
  call s:cleanup(first)
endfunction

" The watchdog: an automatic fetch with no answer past its deadline is
" given up on (its late answer dropped, the give-up reported), unless gR
" or a refresh has superseded it, which is then left alone.
function! s:case_watchdog() abort
  let old = [s:envelope('o1', 'a', 'INBOX', '2026-01-02T00:00:00Z', 1767312000)]
  call goda_himalaya#config(#{auto_fetch_interval: 60})
  let bufnr = s:open_with(old, v:true)
  let now = localtime()
  call setbufvar(bufnr, 'himalaya_fetched_at', 0)
  let s:held = {}
  let s:answer = #{bundleNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 1767398400)],
        \ error: '', unbounded: [], failed: [], _hold: 1}}
  messages clear
  if goda_himalaya#auto#_tick(now) != bufnr
    call s:fail('watchdog', 'the fetch did not start')
  endif
  let late = s:held
  call goda_himalaya#auto#_tick(now + 100)
  if !goda_himalaya#header#busy(bufnr)
    call s:fail('watchdog', 'gave up before the deadline')
  endif
  call goda_himalaya#auto#_tick(now + 200)
  if goda_himalaya#header#busy(bufnr)
    call s:fail('watchdog', 'did not give up past the deadline')
  endif
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "gave up"')
  if len(said) != 1
    call s:fail('watchdog', printf('the give-up was reported %d times, want once', len(said)))
  endif
  call call(late.cb, [late.token, late.reply])
  if s:ids() !=# ['o1']
    call s:fail('watchdog', 'the late answer was applied: ' . string(s:ids()))
  endif
  " Superseded by gR: the watchdog leaves gR's own fetch running.
  call setbufvar(bufnr, 'himalaya_fetched_at', 0)
  call goda_himalaya#auto#_tick(now + 300)
  silent call goda_himalaya#bundle#fetch_new_mail()
  call goda_himalaya#auto#_tick(now + 500)
  if !goda_himalaya#header#busy(bufnr)
    call s:fail('watchdog', "gave up on gR's own fetch")
  endif
  call call(s:held.cb, [s:held.token, s:held.reply])
  call goda_himalaya#config(#{auto_fetch_interval: 0})
  call s:cleanup(bufnr)
endfunction

" The top line goda_himalaya#show_newest() gives the current window.
function! s:newest_top() abort
  let height = winheight(0)
  let so = min([&scrolloff, (height - 1) / 2])
  return max([1, line('.') - max([0, height - 1 - so])])
endfunction

" An envelope list puts what arrived above its rows without redrawing
" them: the cursor stays on its envelope, a Visual selection's marks move
" with their rows, and the window scrolls up as far as the cursor allows:
" to the top of the list when the cursor's row fits in the first
" screenful, otherwise with the cursor on its last line.
function! s:case_prepend() abort
  " Short enough that the cursor's row is past the first screenful in
  " either header mode.
  set lines=12
  let rows = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00', n)})
  let s:answer = #{list: rows}
  silent call goda_himalaya#envelope#open('a', 'PREPEND')
  let bufnr = bufnr('%')
  let h = goda_himalaya#header#lines()
  call cursor(h + 20, 1)
  normal! zt
  execute "normal! Vj\<Esc>"
  let view = winsaveview()
  let marks = [line("'<"), line("'>")]
  let arrived = [s:envelope('n2', 'a', 'INBOX', '2026-01-03T00:00', 32),
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00', 31)]
  let s:answer = #{list: arrived + rows}
  let s:new_mail = []
  call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['n2', 'n1'], v:true]]
    call s:fail('prepend', 'NewMail fired as ' . string(s:new_mail))
  endif
  let ids = map(copy(b:himalaya_envelopes), 'v:val.id')
  if ids[: 2] !=# ['n2', 'n1', 'o30'] || len(ids) != 32
    call s:fail('prepend', 'rows became ' . string(ids[: 4]))
  elseif getline(h + 1) !~# 'Sn2E' || getline(h + 3) !~# 'So30E'
    call s:fail('prepend', 'lines not drawn: ' . string(getline(1, h + 3)))
  endif
  " The top line only where there is a screen: under -es (as go test runs
  " this) Vim keeps none, and its top line just follows the cursor.
  let screen = mode(1) !~# '^c'
  let now = winsaveview()
  if now.lnum != view.lnum + 2 || (screen && now.topline != s:newest_top())
    call s:fail('prepend', printf('view went from %s to %s, want the cursor moved by 2, top %d',
          \ string([view.lnum, view.topline]), string([now.lnum, now.topline]), s:newest_top()))
  elseif screen && now.topline <= 1
    call s:fail('prepend', 'the deep cursor should have ended at the bottom, not the top')
  endif
  if [line("'<"), line("'>")] != [marks[0] + 2, marks[1] + 2]
    call s:fail('prepend', printf('the selection went from %s to %s', string(marks),
          \ string([line("'<"), line("'>")])))
  endif
  " At the top: stays there, the arrival in view, the cursor on its row.
  call cursor(h + 1, 1)
  normal! zt
  let s:answer = #{list: [s:envelope('n3', 'a', 'INBOX', '2026-01-04T00:00', 33)] + arrived + rows}
  call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
  if (screen && line('w0') != 1) || line('.') != h + 2 || getline('.') !~# 'Sn2E'
    call s:fail('prepend', printf('at the top: w0 %d (want 1), cursor on %s',
          \ line('w0'), string(getline('.'))))
  endif
  call s:cleanup(bufnr)
  set lines&
endfunction

" A bundle redraws every row, so an automatic answer that lands while the
" user is busy in the list (Ex mode never being Normal mode stands in for
" a Visual selection here) is put off to the next heartbeat. Applied, it
" keeps the cursor on its envelope and scrolls up as far as that allows.
function! s:case_put_off() abort
  set lines=24
  let old = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
  let bufnr = s:open_with(old, v:true)
  let arrived = #{bundleNew: #{envelopes: [
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 100)],
        \ error: '', unbounded: [], failed: []}}
  let s:answer = arrived
  if mode(1) =~# '^c'
    " Only under Ex mode, which is what stands in for a busy user.
    call setbufvar(bufnr, 'himalaya_fetched_at', localtime())
    call goda_himalaya#auto#_set_check_user(v:true)
    try
      call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
    finally
      call goda_himalaya#auto#_set_check_user(v:false)
    endtry
    if s:ids() !=# map(copy(old), 'v:val.id')
      call s:fail('put_off', 'applied under a busy user: ' . string(s:ids()[: 2]))
    elseif getbufvar(bufnr, 'himalaya_fetched_at') != 0
      call s:fail('put_off', 'not left due for the next heartbeat')
    elseif goda_himalaya#header#busy(bufnr)
      call s:fail('put_off', 'the header still says something is running')
    endif
  endif
  let h = goda_himalaya#header#lines()
  call cursor(h + 20, 1)
  normal! zt
  call cursor(h + 25, 1)
  let row = line('.') - line('w0')
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:ids()[: 1] !=# ['n1', 'o30']
    call s:fail('put_off', 'not applied once the user was free: ' . string(s:ids()[: 2]))
  elseif getline('.') !~# 'So6E'
    call s:fail('put_off', 'the cursor left its envelope: ' . string(getline('.')))
  elseif mode(1) !~# '^c' && line('w0') != s:newest_top()
    call s:fail('put_off', printf('w0 %d, want %d (scrolled up to the arrivals)', line('w0'), s:newest_top()))
  endif
  call s:cleanup(bufnr)
  set lines&
endfunction

" A fetch of new mail that cannot bound what arrived re-merges the view
" instead, and what that brings in above the rows held is new mail all
" the same: announced, and scrolled up to like any other. A refresh the
" user asked for announces nothing.
function! s:case_refetch() abort
  set lines=24
  let old = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
  let bufnr = s:open_with(old, v:false)
  let h = goda_himalaya#header#lines()
  call cursor(h + 20, 1)
  normal! zt
  call cursor(h + 25, 1)
  let arrived = [s:envelope('n2', 'a', 'INBOX', '2026-01-03T00:00:00Z', 102),
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00:00Z', 101)]
  " The view keeps its size, so its two oldest rows drop off the bottom:
  " those are not arrivals, nor is anything else below the last row held.
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []},
        \ bundleMore: #{envelopes: arrived + old[: -3], error: '', exhausted: v:false}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:ids()[: 2] !=# ['n2', 'n1', 'o30']
    call s:fail('refetch', 'rows became ' . string(s:ids()[: 3]))
  elseif s:new_mail !=# [[bufnr, ['n2', 'n1'], v:true]]
    call s:fail('refetch', 'NewMail fired as ' . string(s:new_mail))
  elseif getline('.') !~# 'So6E'
    call s:fail('refetch', 'the cursor left its envelope: ' . string(getline('.')))
  elseif mode(1) !~# '^c' && line('w0') != s:newest_top()
    call s:fail('refetch', printf('w0 %d, want %d (scrolled up to the arrivals)', line('w0'), s:newest_top()))
  endif
  let s:answer = #{bundleMore: #{envelopes: [s:envelope('n3', 'a', 'INBOX', '2026-01-04T00:00:00Z', 103)]
        \ + arrived + old[: -4], error: '', exhausted: v:false}}
  let s:new_mail = []
  silent call goda_himalaya#bundle#refresh_all()
  if s:ids()[0] !=# 'n3'
    call s:fail('refetch', 'the refresh was not applied: ' . string(s:ids()[: 2]))
  elseif !empty(s:new_mail)
    call s:fail('refetch', 'a plain refresh fired NewMail: ' . string(s:new_mail))
  endif
  call s:cleanup(bufnr)
  set lines&
endfunction

" What a re-merge standing in for a fetch of new mail must NOT take for new:
" the rows of a source that failed in the merge before it, coming back;
" rows refilling the view's bottom under a row with no usable date; and,
" with no row held before left at all, anything (it cannot be told).
function! s:case_refetch_edges() abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{bundles: [#{name: name, sources: [
        \ #{account: 'a', mailbox: 'INBOX'}, #{account: 'b', mailbox: 'INBOX'}]}]})
  let a_rows = map(range(10, 1, -1), {_, n -> s:envelope('a' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', 2 * n)})
  let b_rows = map(range(10, 1, -1), {_, n -> extend(s:envelope('b' . n, 'b', 'INBOX',
        \ '2026-01-02T00:00:00Z', 2 * n - 1), #{source: 1})})
  " b failed when the view was opened: only a's rows are in it.
  let s:answer = #{bundleMore: #{envelopes: a_rows, error: '', exhausted: v:false, failed: [1]}}
  silent call goda_himalaya#bundle#open(name)
  let bufnr = bufnr('%')
  if getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': 0}
    call s:fail('refetch_edges', 'missing not kept: ' . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  endif
  " A load-more's answer records what failed in it just the same: b still
  " failing keeps what it had, b answering clears it.
  for failed in [[1], []]
    let s:answer = #{bundleMore: #{envelopes: a_rows, error: '', exhausted: v:false, failed: failed}}
    call cursor(line('$'), 1)
    doautocmd <nomodeline> CursorMoved
    if getbufvar(bufnr, 'himalaya_bundle_missing') !=# (empty(failed) ? {} : {'1': 0})
      call s:fail('refetch_edges', printf('after a load-more failing %s, missing is %s',
            \ string(failed), string(getbufvar(bufnr, 'himalaya_bundle_missing'))))
    endif
  endfor
  " Back to b having failed at the open, for what follows.
  call setbufvar(bufnr, 'himalaya_bundle_missing', {'1': 0})
  " b is back: its old rows land between a's, one new row of a on top.
  let merged = [s:envelope('a11', 'a', 'INBOX', '2026-01-03T00:00:00Z', 100)]
  for i in range(10)
    call extend(merged, [a_rows[i], b_rows[i]])
  endfor
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: merged, error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['a11'], v:true]]
    call s:fail('refetch_edges', 'a failed source coming back: NewMail fired as ' . string(s:new_mail))
  elseif getbufvar(bufnr, 'himalaya_bundle_missing') !=# {}
    call s:fail('refetch_edges', 'missing not cleared once b answered')
  endif
  " b fails again partway: its older rows are cut. Back, they are not new,
  " but a row of b newer than any of b's held is.
  let cut = filter(copy(merged), 'v:val.id !~# "^b[1-5]$"')
  let s:answer = #{bundleMore: #{envelopes: cut, error: '', exhausted: v:false, failed: [1]}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [extend(s:envelope('b11', 'b', 'INBOX', '2026-01-03T00:00:00Z', 101), #{source: 1})]
        \   + merged, error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['b11'], v:true]]
    call s:fail('refetch_edges', 'a cut-short source coming back: NewMail fired as ' . string(s:new_mail))
  endif
  " b fails outright, every row of it gone, and the automatic fetch that
  " re-merges is not a success: its error stays to be compared with the
  " next one. Back, b's rows are not new, but one newer than any it had is.
  let b11 = s:ids()[0] ==# 'b11' ? b:himalaya_envelopes[0] : {}
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []},
        \ bundleMore: #{envelopes: filter(copy(b:himalaya_envelopes), 'v:val.source == 0'),
        \   error: '', exhausted: v:false, failed: [1], failedNames: ['b/INBOX']}}
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if getbufvar(bufnr, 'himalaya_auto_error') !~# 'could not reach b/INBOX'
    call s:fail('refetch_edges', 'a source down counted a success: '
          \ . string(getbufvar(bufnr, 'himalaya_auto_error')))
  elseif getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': 101}
    call s:fail('refetch_edges', 'missing became ' . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  endif
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [extend(s:envelope('b12', 'b', 'INBOX', '2026-01-03T00:00:00Z', 102), #{source: 1}),
        \   b11] + merged, error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['b12'], v:true]]
    call s:fail('refetch_edges', 'a source that lost every row coming back: NewMail fired as ' . string(s:new_mail))
  endif
  " The last row held has no usable date; a dated row refills above it.
  let undated = s:envelope('u', 'a', 'INBOX', '', 0)
  let s:answer = #{bundleMore: #{envelopes: merged + [undated], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  let refill = s:envelope('a0', 'a', 'INBOX', '2026-01-01T00:00:00Z', 1)
  let unbounded = #{envelopes: [], error: '', unbounded: ['a/INBOX'], failed: []}
  let s:answer = #{bundleNew: unbounded,
        \ bundleMore: #{envelopes: merged + [refill, undated], error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:ids()[-2:] !=# ['a0', 'u']
    call s:fail('refetch_edges', 'refill not applied: ' . string(s:ids()[-3:]))
  elseif !empty(s:new_mail)
    call s:fail('refetch_edges', 'a refill under an undated row taken for new: ' . string(s:new_mail))
  endif
  " Nothing held is left: nothing can be told, so nothing is announced.
  let s:answer = #{bundleNew: unbounded,
        \ bundleMore: #{envelopes: [s:envelope('z1', 'a', 'INBOX', '2026-01-05T00:00:00Z', 200)],
        \ error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  let said = execute('call goda_himalaya#bundle#fetch_new_mail_for(' . bufnr . ')')
  if s:ids() !=# ['z1']
    call s:fail('refetch_edges', 'rows became ' . string(s:ids()))
  elseif !empty(s:new_mail)
    call s:fail('refetch_edges', 'nothing could be told, yet NewMail fired: ' . string(s:new_mail))
  elseif said !~# 'cannot tell what is new' || said =~# 'no new mail'
    call s:fail('refetch_edges', 'nothing could be told, yet it said ' . string(said))
  endif
  " A source down for both the fetch and the re-merge it falls back on is
  " reported once, not once by each.
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: ['b/INBOX']},
        \ bundleMore: #{envelopes: s:answer.bundleMore.envelopes, error: '', exhausted: v:false,
        \   failed: [1], failedNames: ['b/INBOX']}}
  let said = execute('call goda_himalaya#bundle#fetch_new_mail_for(' . bufnr . ')')
  if len(split(said, 'could not reach b/INBOX', 1)) != 2
    call s:fail('refetch_edges', 'a source down reported as ' . string(said))
  endif
  " Nothing left at all: plainly no new mail -- unless a source failed,
  " which could have held some.
  for failed in [[], [0]]
    let s:answer = #{bundleNew: unbounded, bundleMore: #{envelopes: [], error: '', exhausted: v:false,
          \ failed: failed, failedNames: empty(failed) ? [] : ['a/INBOX']}}
    let said = execute('call goda_himalaya#bundle#fetch_new_mail_for(' . bufnr . ')')
    let want = empty(failed) ? 'no new mail' : 'cannot tell what is new'
    if !empty(s:ids()) || said !~# want
      call s:fail('refetch_edges', printf('emptied, failing %s: rows %s, said %s',
            \ string(failed), string(s:ids()), string(said)))
    endif
    " Something to fall back from next time round.
    let s:answer = #{bundleMore: #{envelopes: a_rows, error: '', exhausted: v:false, failed: []}}
    silent call goda_himalaya#bundle#refresh_all()
  endfor
  call s:cleanup(bufnr)
endfunction

" A quiet source -- one with no row in the view -- that fails once still
" has its new mail taken for new when it is back: it had answered with
" nothing above the view's bottom. An empty view that had loaded takes
" all that arrives for new. A source failing in any refresh, automatic
" or not, is reported, and an automatic one is then no success.
function! s:case_refetch_quiet() abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{bundles: [#{name: name, sources: [
        \ #{account: 'a', mailbox: 'INBOX'}, #{account: 'b', mailbox: 'INBOX'}]}]})
  let a_rows = map(range(10, 1, -1), {_, n -> s:envelope('a' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', 10 + n)})
  let s:answer = #{bundleMore: #{envelopes: a_rows, error: '', exhausted: v:false, failed: []}}
  silent call goda_himalaya#bundle#open(name)
  let bufnr = bufnr('%')
  " An old value, from before this was a Dictionary, is let go of.
  call setbufvar(bufnr, 'himalaya_bundle_missing', [1])
  let s:answer = #{bundleMore: #{envelopes: a_rows, error: '', exhausted: v:false,
        \ failed: [1], failedNames: ['b/INBOX']}}
  let said = execute('call goda_himalaya#bundle#refresh_all()')
  if getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': 11}
    call s:fail('refetch_quiet', 'missing became ' . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  elseif said !~# 'could not reach b/INBOX'
    call s:fail('refetch_quiet', 'a refresh failing b said ' . string(said))
  endif
  let new_b = extend(s:envelope('b1', 'b', 'INBOX', '2026-01-03T00:00:00Z', 50), #{source: 1})
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [new_b] + a_rows, error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['b1'], v:true]]
    call s:fail('refetch_quiet', 'a quiet source back with new mail: NewMail fired as ' . string(s:new_mail))
  endif
  " Emptied, then refreshed automatically with b down: not a success.
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  call setbufvar(bufnr, 'himalaya_auto_error', '')
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:false,
        \ failed: [1], failedNames: ['b/INBOX']}}
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if getbufvar(bufnr, 'himalaya_auto_error') !~# 'could not reach b/INBOX'
    call s:fail('refetch_quiet', 'an empty view refreshed with b down: auto error '
          \ . string(getbufvar(bufnr, 'himalaya_auto_error')))
  endif
  " Mail lands in the empty view, which b failing kept from being known to
  " hold everything: nothing can be told.
  let s:answer = #{bundleMore: #{envelopes: [s:envelope('a19', 'a', 'INBOX', '2026-01-04T00:00:00Z', 58)],
        \ error: '', exhausted: v:true, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if !empty(s:new_mail)
    call s:fail('refetch_quiet', 'mail landing in a view not known whole: NewMail fired as ' . string(s:new_mail))
  endif
  " Emptied while holding everything: all that lands is new, and a source
  " failing then had nothing at all, so all of its rows are new once back.
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:answer = #{bundleMore: #{envelopes: [s:envelope('a20', 'a', 'INBOX', '2026-01-04T00:00:00Z', 59)],
        \ error: '', exhausted: v:false, failed: [1], failedNames: ['b/INBOX']}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['a20'], v:true]]
    call s:fail('refetch_quiet', 'mail landing in a whole empty view: NewMail fired as ' . string(s:new_mail))
  elseif getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': -1}
    call s:fail('refetch_quiet', 'b failing in a whole view: missing ' . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  endif
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [extend(s:envelope('b2', 'b', 'INBOX', '2026-01-04T00:00:00Z', 60), #{source: 1}),
        \   s:envelope('a20', 'a', 'INBOX', '2026-01-04T00:00:00Z', 59)], error: '', exhausted: v:true, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:new_mail !=# [[bufnr, ['b2'], v:true]]
    call s:fail('refetch_quiet', 'b back after failing in a whole view: NewMail fired as ' . string(s:new_mail))
  elseif getbufvar(bufnr, 'himalaya_auto_error') !=# ''
    call s:fail('refetch_quiet', 'b back, yet the auto error stayed')
  endif
  call s:cleanup(bufnr)
endfunction

" Whether a view held everything its sources have decides what can be
" told: an emptied view that did not is told nothing new, and what it held
" survives a refresh that never landed. Undated rows mark no bottom. By
" hand, a source down and the count are said on one line.
function! s:case_refetch_whole() abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{bundles: [#{name: name, sources: [
        \ #{account: 'a', mailbox: 'INBOX'}, #{account: 'b', mailbox: 'INBOX'}]}]})
  let old = [s:envelope('a2', 'a', 'INBOX', '2026-01-02T00:00:00Z', 20)]
  let s:answer = #{bundleMore: #{envelopes: old, error: '', exhausted: v:false, failed: []}}
  silent call goda_himalaya#bundle#open(name)
  let bufnr = bufnr('%')
  " Deleted down to nothing, more of the mailbox below: what a refresh
  " brings in may be that, not new mail.
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:false, _hold: 1}}
  call cursor(1 + goda_himalaya#header#lines(), 1)
  silent call goda_himalaya#bundle#delete_current()
  let s:answer = #{bundleMore: #{envelopes: [s:envelope('a1', 'a', 'INBOX', '2026-01-01T00:00:00Z', 10)],
        \ error: '', exhausted: v:true, failed: []}}
  let s:new_mail = []
  let said = execute('call goda_himalaya#bundle#fetch_new_mail_for(' . bufnr . ')')
  if s:ids() !=# ['a1']
    call s:fail('refetch_whole', 'rows became ' . string(s:ids()))
  elseif !empty(s:new_mail) || said !~# 'cannot tell what is new'
    call s:fail('refetch_whole', printf('an emptied partial view: NewMail %s, said %s',
          \ string(s:new_mail), string(said)))
  endif
  " Now whole. A refresh that errors, and one put off, leave it so.
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:answer = #{bundleMore: #{envelopes: [], error: 'timed out', exhausted: v:false}}
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if !getbufvar(bufnr, 'himalaya_bundle_complete')
    call s:fail('refetch_whole', 'a refresh that never landed lost what the view held')
  endif
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:false,
        \ failed: [1], failedNames: ['b/INBOX']}}
  silent call goda_himalaya#bundle#refresh_all()
  if getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': -1}
    call s:fail('refetch_whole', 'b failing after a refresh that never landed: missing '
          \ . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  endif
  " b fails, holding only an undated row: it still had nothing else.
  let undated_b = extend(s:envelope('bu', 'b', 'INBOX', '', 0), #{source: 1})
  let s:answer = #{bundleMore: #{envelopes: [undated_b], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:answer = #{bundleMore: #{envelopes: [s:envelope('a3', 'a', 'INBOX', '2026-01-03T00:00:00Z', 30)],
        \ error: '', exhausted: v:false, failed: [1], failedNames: ['b/INBOX']}}
  silent call goda_himalaya#bundle#refresh_all()
  if getbufvar(bufnr, 'himalaya_bundle_missing') !=# {'1': -1}
    call s:fail('refetch_whole', 'b failing with an undated row: missing ' . string(getbufvar(bufnr, 'himalaya_bundle_missing')))
  endif
  " Only an undated row is left of what was held: nothing can be told.
  let undated_a = s:envelope('au', 'a', 'INBOX', '', 0)
  let s:answer = #{bundleMore: #{envelopes: [undated_a], error: '', exhausted: v:true, failed: []}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [s:envelope('a4', 'a', 'INBOX', '2026-01-04T00:00:00Z', 40), undated_a],
        \   error: '', exhausted: v:false, failed: []}}
  let s:new_mail = []
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if !empty(s:new_mail)
    call s:fail('refetch_whole', 'only undated rows held, yet NewMail fired as ' . string(s:new_mail))
  endif
  " By hand, b down and mail in: one line.
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: ['b/INBOX'], failed: []},
        \ bundleMore: #{envelopes: [s:envelope('a5', 'a', 'INBOX', '2026-01-05T00:00:00Z', 50),
        \   s:envelope('a4', 'a', 'INBOX', '2026-01-04T00:00:00Z', 40), undated_a],
        \   error: '', exhausted: v:false, failed: [1], failedNames: ['b/INBOX']}}
  let said = execute('call goda_himalaya#bundle#fetch_new_mail_for(' . bufnr . ')')
  if said !~# 'could not reach b/INBOX; 1 new'
    call s:fail('refetch_whole', 'by hand, b down and mail in: said ' . string(said))
  endif
  call s:cleanup(bufnr)
endfunction

" An envelope list whose fetch of new mail finds none of its rows in the
" pages it may read re-fetches what it covers instead: what that brings in
" above its first row held is new mail, scrolled up to and announced;
" rows below it that the list lacked are a gap filling in, not new; and
" with none of its rows left, nothing can be told.
function! s:case_envelope_refetch() abort
  set lines=12
  call goda_himalaya#config(#{fetch_new_mail_max_pages: 1})
  let rows = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00', n)})
  let s:answer = #{list: rows}
  silent call goda_himalaya#envelope#open('a', 'REFETCH')
  let bufnr = bufnr('%')
  let h = goda_himalaya#header#lines()
  call cursor(h + 20, 1)
  normal! zt
  let arrived = [s:envelope('n2', 'a', 'INBOX', '2026-01-03T00:00', 32),
        \ s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00', 31)]
  let gap = s:envelope('g', 'a', 'INBOX', '2026-01-02T00:00', 0)
  " The fetch's one page holds none of the list's rows; the re-fetch does.
  let s:answer = #{lists: [arrived, arrived + rows[: 9] + [gap] + rows[10 :]]}
  let s:new_mail = []
  call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
  let ids = map(copy(b:himalaya_envelopes), 'v:val.id')
  if ids[: 2] !=# ['n2', 'n1', 'o30'] || index(ids, 'g') < 0
    call s:fail('envelope_refetch', 'rows became ' . string(ids[: 3]))
  elseif s:new_mail !=# [[bufnr, ['n2', 'n1'], v:true]]
    call s:fail('envelope_refetch', 'NewMail fired as ' . string(s:new_mail))
  elseif getline('.') !~# 'So11E'
    call s:fail('envelope_refetch', 'the cursor left its envelope: ' . string(getline('.')))
  elseif mode(1) !~# '^c' && line('w0') != s:newest_top()
    call s:fail('envelope_refetch', printf('w0 %d, want %d (scrolled up to the arrivals)', line('w0'), s:newest_top()))
  endif
  let z1 = [s:envelope('z1', 'a', 'INBOX', '2026-01-05T00:00', 40)]
  let s:answer = #{lists: [z1, z1]}
  let s:new_mail = []
  let said = execute('call goda_himalaya#envelope#fetch_new_mail_for(' . bufnr . ')')
  if map(copy(b:himalaya_envelopes), 'v:val.id') !=# ['z1']
    call s:fail('envelope_refetch', 'not refreshed: ' . string(map(copy(b:himalaya_envelopes), 'v:val.id')[: 2]))
  elseif !empty(s:new_mail)
    call s:fail('envelope_refetch', 'nothing could be told, yet NewMail fired: ' . string(s:new_mail))
  elseif said !~# 'cannot tell what is new' || said =~# 'no new mail'
    call s:fail('envelope_refetch', 'nothing could be told, yet it said ' . string(said))
  endif
  " The mailbox emptied: plainly nothing is new.
  let s:answer = #{lists: [[s:envelope('y1', 'a', 'INBOX', '2026-01-06T00:00', 41)], []]}
  let said = execute('call goda_himalaya#envelope#fetch_new_mail_for(' . bufnr . ')')
  if !empty(b:himalaya_envelopes)
    call s:fail('envelope_refetch', 'not emptied: ' . string(map(copy(b:himalaya_envelopes), 'v:val.id')))
  elseif said !~# 'no new mail'
    call s:fail('envelope_refetch', 'an emptied mailbox, yet it said ' . string(said))
  endif
  " Emptied with more of the mailbox below: what comes in cannot be told.
  let s:answer = #{lists: [[s:envelope('w1', 'a', 'INBOX', '2026-01-06T00:00', 40)]]}
  silent call goda_himalaya#envelope#refresh_all()
  call setbufvar(bufnr, 'himalaya_has_more', v:true)
  call setbufvar(bufnr, 'himalaya_envelopes', [])
  let s:answer = #{lists: [[s:envelope('w1', 'a', 'INBOX', '2026-01-06T00:00', 40)]]}
  let s:new_mail = []
  let said = execute('call goda_himalaya#envelope#fetch_new_mail_for(' . bufnr . ')')
  if !empty(s:new_mail) || said !~# 'cannot tell what is new'
    call s:fail('envelope_refetch', printf('an emptied partial list: NewMail %s, said %s',
          \ string(s:new_mail), string(said)))
  endif
  " Emptied, the mailbox's end reached: all that lands is new.
  let s:answer = #{lists: [[]]}
  silent call goda_himalaya#envelope#refresh_all()
  " Mail lands in the empty list: new mail, all of it.
  let s:answer = #{lists: [[s:envelope('x1', 'a', 'INBOX', '2026-01-07T00:00', 42)]]}
  let s:new_mail = []
  " By hand: an automatic one would go on to load more, which the fake
  " never answers.
  silent call goda_himalaya#envelope#fetch_new_mail_for(bufnr)
  if s:new_mail !=# [[bufnr, ['x1'], v:false]]
    call s:fail('envelope_refetch', 'mail landing in an empty list: NewMail fired as ' . string(s:new_mail))
  endif
  call s:cleanup(bufnr)
  call goda_himalaya#config(#{fetch_new_mail_max_pages: 10})
  set lines&
endfunction

" New mail has its body read ahead: around the cursor, which no
" CursorMoved warms after rows go in above it, and the newest
" 2 * read_prefetch_radius + 1 arrivals themselves.
function! s:case_prefetch() abort
  let s:notified = []
  let g:GodaFakeNotify = {method, args -> method ==# 'prefetchRead'
        \ ? extend(s:notified, map(copy(args[0]), 'v:val.id')) : 0}
  call goda_himalaya#config(#{read_prefetch_radius: 1})
  let arrived = map(range(5, 1, -1), {_, n -> s:envelope('n' . n, 'a', 'INBOX', '2026-01-03T00:00:00Z', 100 + n)})
  try
    " An envelope list.
    let rows = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00', n)})
    let s:answer = #{list: rows}
    silent call goda_himalaya#envelope#open('a', 'PREFETCH')
    let bufnr = bufnr('%')
    call cursor(goda_himalaya#header#lines() + 10, 1)
    let s:notified = []
    let s:answer = #{list: arrived + rows}
    call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
    if sort(copy(s:notified)) !=# sort(['o20', 'o21', 'o22', 'n5', 'n4', 'n3'])
      call s:fail('prefetch', 'envelope list read ahead ' . string(s:notified))
    endif
    call s:cleanup(bufnr)
    " A bundle.
    let old = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
    let bufnr = s:open_with(old, v:true)
    call cursor(goda_himalaya#header#lines() + 10, 1)
    let s:notified = []
    let s:answer = #{bundleNew: #{envelopes: arrived, error: '', unbounded: [], failed: []}}
    call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
    if sort(copy(s:notified)) !=# sort(['o20', 'o21', 'o22', 'n5', 'n4', 'n3'])
      call s:fail('prefetch', 'bundle read ahead ' . string(s:notified))
    endif
    call s:cleanup(bufnr)
  finally
    unlet! g:GodaFakeNotify
    call goda_himalaya#config(#{read_prefetch_radius: 3})
  endtry
endfunction

" --------------------------------------------------------------------------
" Load-more held off (autoload/goda_himalaya/backoff.vim): the clock is
" s:clock here, so a case moves time on instead of waiting.

let s:clock = 100000
function! s:tell_time() abort
  return s:clock
endfunction

" Opens a view over two sources, a and b, whose first answer is {answer}
" (bundleMore's, less the fields every answer has). Returns its buffer.
function! s:open_two(answer) abort
  let s:cases += 1
  let name = 'cases' . s:cases
  call goda_himalaya#config(#{bundles: [#{name: name, sources: [
        \ #{account: 'a', mailbox: 'INBOX'}, #{account: 'b', mailbox: 'INBOX'}]}]})
  let s:answer = #{bundleMore: extend(#{error: '', exhausted: v:false, failed: [],
        \ failedNames: [], stalled: v:false}, a:answer)}
  let s:calls = []
  silent call goda_himalaya#bundle#open(name)
  let s:calls = []
  return bufnr('%')
endfunction

" What a merge answers when b cannot be reached and a has no more:
" {rows} of a, and nothing more to be had until b answers.
function! s:b_down(rows) abort
  return #{envelopes: a:rows, error: '', exhausted: v:false, failed: [1],
        \ failedNames: ['b/INBOX'], stalled: v:true}
endfunction

" Three rows of a: a view so short that its cursor is always within
" bundle_load_more_lines of its last row.
function! s:short_rows() abort
  return map(range(3, 1, -1), {_, n -> s:envelope('a' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
endfunction

" Takes {bufnr}'s pause on load-more away, as an answer from every source
" would, for a case to set up what it is about.
function! s:clear_pause(bufnr) abort
  call setbufvar(a:bufnr, 'himalaya_bundle_stalled', [])
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_delay', 0)
  call setbufvar(a:bufnr, 'himalaya_bundle_stall_retry_at', 0)
endfunction

" The cursor moving on the last row, which is what asks for a load-more.
function! s:nudge() abort
  call cursor(line('$'), 1)
  doautocmd <nomodeline> CursorMoved
endfunction

" How many load-mores (or refreshes) of a bundle were asked for since
" s:calls was last emptied.
function! s:merges() abort
  return count(s:calls, 'bundleMore')
endfunction

" (a) A view stalled from the moment it opens never starts a load-more,
" however often the cursor moves near its end.
function! s:case_stall_open() abort
  let bufnr = s:open_two(s:b_down(s:short_rows()))
  call s:nudge()
  call s:nudge()
  if s:merges() != 0
    call s:fail('stall_open', printf('%d load-more(s) started on a stalled view', s:merges()))
  elseif b:himalaya_page_count != 1
    call s:fail('stall_open', 'page count became ' . b:himalaya_page_count)
  elseif b:himalaya_bundle_stalled !=# ['b/INBOX']
    call s:fail('stall_open', 'stalled on ' . string(b:himalaya_bundle_stalled))
  endif
  call s:cleanup(bufnr)
endfunction

" (b) Once the pause has run out, one load-more goes out. Stalled again,
" it hands its page back and the next pause is twice as long, up to 300s.
function! s:case_stall_retry() abort
  let bufnr = s:open_two(s:b_down(s:short_rows()))
  let s:clock += 29
  call s:nudge()
  if s:merges() != 0
    call s:fail('stall_retry', 'retried 29s into a 30s pause')
  endif
  let want = 0
  for delay in [30, 60, 120, 240, 300, 300]
    let s:clock = b:himalaya_bundle_stall_retry_at
    call s:nudge()
    call s:nudge()
    let want += 1
    if s:merges() != want
      call s:fail('stall_retry', printf('after the %ds pause: %d load-more(s), want %d',
            \ delay, s:merges(), want))
    elseif b:himalaya_page_count != 1
      call s:fail('stall_retry', 'a stalled load-more kept its page: ' . b:himalaya_page_count)
    elseif b:himalaya_bundle_stall_delay != min([300, 2 * delay])
      call s:fail('stall_retry', printf('after the %ds pause the next is %ds',
            \ delay, b:himalaya_bundle_stall_delay))
    endif
    let s:clock = b:himalaya_bundle_stall_retry_at - 1
    call s:nudge()
    if s:merges() != want
      call s:fail('stall_retry', printf('retried a second before the pause after %ds ran out', delay))
    endif
  endfor
  call s:cleanup(bufnr)
endfunction

" (c) A load-more that errors (every source failing, or no answer in
" time) pauses the same way, hands its page back, and is said once.
function! s:case_stall_error() abort
  let bufnr = s:open_two(#{envelopes: s:short_rows()})
  let s:answer = #{bundleMore: #{envelopes: [], error: 'a/INBOX: down; b/INBOX: down',
        \ exhausted: v:false, failed: [0, 1], failedNames: ['a/INBOX', 'b/INBOX'], stalled: v:true}}
  messages clear
  call s:nudge()
  call s:nudge()
  if s:merges() != 1
    call s:fail('stall_error', printf('%d load-more(s) after an error, want the one', s:merges()))
  elseif b:himalaya_page_count != 1
    call s:fail('stall_error', 'a failed load-more kept its page: ' . b:himalaya_page_count)
  elseif s:ids() !=# ['a3', 'a2', 'a1']
    call s:fail('stall_error', 'rows became ' . string(s:ids()))
  endif
  let s:clock = b:himalaya_bundle_stall_retry_at
  call s:nudge()
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "load more failed"')
  if s:merges() != 2
    call s:fail('stall_error', printf('%d load-more(s) once the pause ran out, want 2', s:merges()))
  elseif b:himalaya_page_count != 1
    call s:fail('stall_error', 'the retry kept its page: ' . b:himalaya_page_count)
  elseif len(said) != 1
    call s:fail('stall_error', printf('the same error was said %d times, want once', len(said)))
  endif
  " An error naming no source (no answer in time) keeps the names.
  let s:answer = #{bundleMore: #{envelopes: [], error: 'no answer within 120s',
        \ exhausted: v:false, failed: [], failedNames: []}}
  let s:clock = b:himalaya_bundle_stall_retry_at
  call s:nudge()
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "load more failed"')
  if len(said) != 2
    call s:fail('stall_error', printf('a different error: said %d times in all, want 2', len(said)))
  elseif b:himalaya_bundle_stalled !=# ['a/INBOX', 'b/INBOX']
    call s:fail('stall_error', 'the names became ' . string(b:himalaya_bundle_stalled))
  endif
  call s:cleanup(bufnr)
endfunction

" (d) A fetch of new mail that every source answers lifts the pause, and
" the load-more it held off starts; one a source still fails leaves it.
function! s:case_stall_cleared() abort
  let bufnr = s:open_two(s:b_down(s:short_rows()))
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: ['b/INBOX']},
        \ bundleMore: s:b_down(s:short_rows())}
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:merges() != 0 || b:himalaya_bundle_stall_retry_at == 0
    call s:fail('stall_cleared', printf('b still failing: %d load-more(s), retry at %d',
          \ s:merges(), b:himalaya_bundle_stall_retry_at))
  elseif goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_cleared', 'b still failing, the header says ' . string(goda_himalaya#header#status(bufnr)))
  endif
  let b_row = extend(s:envelope('b1', 'b', 'INBOX', '2026-01-01T00:00:00Z', 0), #{source: 1})
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: []},
        \ bundleMore: #{envelopes: s:short_rows() + [b_row], error: '', exhausted: v:true,
        \   failed: [], failedNames: [], stalled: v:false}}
  call goda_himalaya#bundle#fetch_new_mail_for(bufnr, #{auto: v:true})
  if s:merges() != 1
    call s:fail('stall_cleared', printf('b back: %d load-more(s), want the one held off', s:merges()))
  elseif b:himalaya_bundle_stall_retry_at != 0 || !empty(b:himalaya_bundle_stalled)
    call s:fail('stall_cleared', 'still paused with every source answering')
  elseif s:ids() !=# ['a3', 'a2', 'a1', 'b1']
    call s:fail('stall_cleared', 'rows became ' . string(s:ids()))
  elseif !empty(goda_himalaya#header#status(bufnr))
    call s:fail('stall_cleared', 'the header still says ' . string(goda_himalaya#header#status(bufnr)))
  endif
  call s:cleanup(bufnr)
endfunction

" (e) A refresh by hand starts the pause over from the shortest, however
" long it had grown.
function! s:case_stall_manual() abort
  let bufnr = s:open_two(s:b_down(s:short_rows()))
  for i in range(2)
    let s:clock = b:himalaya_bundle_stall_retry_at
    call s:nudge()
  endfor
  if b:himalaya_bundle_stall_delay != 120
    call s:fail('stall_manual', 'the pause had grown to ' . b:himalaya_bundle_stall_delay . 's, want 120')
  endif
  silent call goda_himalaya#bundle#refresh_all()
  if b:himalaya_bundle_stall_delay != 30 || b:himalaya_bundle_stall_retry_at != s:clock + 30
    call s:fail('stall_manual', printf('after a refresh by hand: %ds, retry in %ds; want 30 and 30',
          \ b:himalaya_bundle_stall_delay, b:himalaya_bundle_stall_retry_at - s:clock))
  endif
  " A refresh that fails outright pauses load-more as well: the rows stay,
  " and the cursor moving among them asks for nothing.
  call s:clear_pause(bufnr)
  let s:answer = #{bundleMore: #{envelopes: [], error: 'a/INBOX: down; b/INBOX: down',
        \ exhausted: v:false, failed: [0, 1], failedNames: ['a/INBOX', 'b/INBOX'], stalled: v:true}}
  silent call goda_himalaya#bundle#refresh_all()
  let s:calls = []
  call s:nudge()
  if s:merges() != 0 || b:himalaya_bundle_stall_retry_at != s:clock + 30
    call s:fail('stall_manual', printf('after a refresh that failed: %d load-more(s), retry in %ds',
          \ s:merges(), b:himalaya_bundle_stall_retry_at - s:clock))
  elseif s:ids() !=# ['a3', 'a2', 'a1']
    call s:fail('stall_manual', 'rows became ' . string(s:ids()))
  endif
  call s:cleanup(bufnr)
endfunction

" (f) A source failing while another still has older mail pauses nothing:
" every approach to the end loads more, and keeps the page it counted.
function! s:case_stall_growing() abort
  let rows = map(range(60, 1, -1), {_, n -> s:envelope('a' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
  let bufnr = s:open_two(#{envelopes: rows[: 19], failed: [1], failedNames: ['b/INBOX']})
  let s:answer = #{bundleMore: #{envelopes: rows[: 39], error: '', exhausted: v:false,
        \ failed: [1], failedNames: ['b/INBOX'], stalled: v:false}}
  call s:nudge()
  let s:answer.bundleMore.envelopes = rows
  call s:nudge()
  if s:merges() != 2
    call s:fail('stall_growing', printf('%d load-more(s), want 2', s:merges()))
  elseif b:himalaya_page_count != 3
    call s:fail('stall_growing', 'page count ' . b:himalaya_page_count . ', want 3')
  elseif len(s:ids()) != 60
    call s:fail('stall_growing', len(s:ids()) . ' rows, want 60')
  elseif b:himalaya_bundle_stall_retry_at != 0
    call s:fail('stall_growing', 'paused with a source still giving older mail')
  elseif goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_growing', 'the header says ' . string(goda_himalaya#header#status(bufnr)))
  elseif get(s:more_args, 7, 0) != goda_himalaya#auto#timeout()
    " {callback, token, sources, pages, refresh, limit, page_size, timeout}
    call s:fail('stall_growing', 'a load-more bounded to ' . string(get(s:more_args, 7, 0)) . 's')
  endif
  " The last of a's rows arrive in the answer that says only b could give
  " more: paused from here on, but that page was used.
  let last = s:envelope('a0', 'a', 'INBOX', '2026-01-01T00:00:00Z', 0)
  let s:answer = #{bundleMore: s:b_down(rows + [last])}
  call s:nudge()
  call s:nudge()
  if s:merges() != 3
    call s:fail('stall_growing', printf('%d load-more(s) in all, want 3', s:merges()))
  elseif b:himalaya_page_count != 4
    call s:fail('stall_growing', 'the page that brought rows in was handed back: ' . b:himalaya_page_count)
  elseif len(s:ids()) != 61
    call s:fail('stall_growing', len(s:ids()) . ' rows, want 61')
  endif
  call s:cleanup(bufnr)
endfunction

" (g) The header names the sources that could not be reached for as long
" as that holds, without counting as something running.
function! s:case_stall_note() abort
  let bufnr = s:open_two(s:b_down(s:short_rows()))
  if goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note', 'the header says ' . string(goda_himalaya#header#status(bufnr)))
  elseif goda_himalaya#header#busy(bufnr)
    call s:fail('stall_note', 'a note counts as something running')
  elseif goda_himalaya#header#winbar(bufnr) !~# 'GodaHimalayaHeaderStatus# unreachable: b/INBOX '
    call s:fail('stall_note', 'the bar says ' . string(goda_himalaya#header#winbar(bufnr)))
  endif
  " While something runs, that is what the header says.
  let job = goda_himalaya#header#begin(bufnr, 'working...')
  if goda_himalaya#header#status(bufnr) !~# 'working\.\.\.$'
    call s:fail('stall_note', 'with a job running the header says ' . string(goda_himalaya#header#status(bufnr)))
  endif
  call goda_himalaya#header#end(bufnr, job)
  if goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note', 'the note did not come back after the job')
  endif
  let s:answer = #{bundleMore: #{envelopes: s:short_rows(), error: '', exhausted: v:true,
        \ failed: [], failedNames: [], stalled: v:false}}
  silent call goda_himalaya#bundle#refresh_all()
  if !empty(goda_himalaya#header#status(bufnr))
    call s:fail('stall_note', 'with every source answering the header says '
          \ . string(goda_himalaya#header#status(bufnr)))
  elseif b:himalaya_bundle_stall_retry_at != 0 || !empty(b:himalaya_bundle_stalled)
    call s:fail('stall_note', 'with every source answering load-more is still paused')
  endif
  " A fetch of new mail a source fails names it too, pausing nothing: the
  " view's rows are still all its sources had.
  let s:answer = #{bundleNew: #{envelopes: [], error: '', unbounded: [], failed: ['b/INBOX']}}
  silent call goda_himalaya#bundle#fetch_new_mail()
  if goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note', 'after a fetch b failed the header says '
          \ . string(goda_himalaya#header#status(bufnr)))
  elseif b:himalaya_bundle_stall_retry_at != 0
    call s:fail('stall_note', 'a fetch of new mail paused load-more')
  endif
  call s:cleanup(bufnr)
endfunction

" (h) An error naming no source (no answer in time) says nothing about
" which sources can be reached, so it leaves the header's note as it is:
" here the one a load-more that did not pause anything had put there.
function! s:case_stall_note_kept() abort
  let rows = map(range(40, 1, -1), {_, n -> s:envelope('a' . n, 'a', 'INBOX', '2026-01-02T00:00:00Z', n)})
  let bufnr = s:open_two(#{envelopes: rows[: 19], failed: [1], failedNames: ['b/INBOX']})
  if b:himalaya_bundle_stall_retry_at != 0 || goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note_kept', printf('to begin with: retry at %d, the header says %s',
          \ b:himalaya_bundle_stall_retry_at, string(goda_himalaya#header#status(bufnr))))
  endif
  let s:answer = #{bundleMore: #{envelopes: [], error: 'no answer within 120s',
        \ exhausted: v:false, failed: [], failedNames: []}}
  call s:nudge()
  if s:merges() != 1 || b:himalaya_bundle_stall_retry_at != s:clock + 30
    call s:fail('stall_note_kept', printf('%d load-more(s), retry in %ds; want 1 and 30',
          \ s:merges(), b:himalaya_bundle_stall_retry_at - s:clock))
  elseif goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note_kept', 'after a load-more that got no answer the header says '
          \ . string(goda_himalaya#header#status(bufnr)))
  endif
  " A refresh that gets no answer leaves it too.
  silent call goda_himalaya#bundle#refresh_all()
  if goda_himalaya#header#status(bufnr) !=# 'unreachable: b/INBOX'
    call s:fail('stall_note_kept', 'after a refresh that got no answer the header says '
          \ . string(goda_himalaya#header#status(bufnr)))
  endif
  " An error that does name sources replaces it.
  let s:answer = #{bundleMore: #{envelopes: [], error: 'a/INBOX: down; b/INBOX: down',
        \ exhausted: v:false, failed: [0, 1], failedNames: ['a/INBOX', 'b/INBOX'], stalled: v:true}}
  silent call goda_himalaya#bundle#refresh_all()
  if goda_himalaya#header#status(bufnr) !=# 'unreachable: a/INBOX, b/INBOX'
    call s:fail('stall_note_kept', 'after a refresh every source failed the header says '
          \ . string(goda_himalaya#header#status(bufnr)))
  endif
  call s:cleanup(bufnr)
endfunction

" Every source of a bundle is sent with its account's call_timeout: the
" accounts entry's own, else goda_himalaya#config()'s -- which is also
" what an entry whose own is no whole number of 1 or more gets, and an
" account that is not registered. A source's own key of that name is not
" read. Values that cannot be one are warned about, and the option's own
" is then left as it was.
function! s:case_call_timeout() abort
  let s:cases += 1
  let name = 'cases' . s:cases
  let said = execute('call goda_himalaya#config(#{call_timeout: 45, accounts: ['
        \ . "#{name: 'slow', call_timeout: 90}, #{name: 'plain'}, #{name: 'text', call_timeout: '60'},"
        \ . "#{name: 'none', call_timeout: 0}, #{name: 'half', call_timeout: 1.5}]})")
  for account in ['text', 'none', 'half']
    if said !~# "call_timeout of account '" . account . "' must be"
      call s:fail('call_timeout', 'no warning about account ' . account . ' in ' . string(said))
    endif
  endfor
  if said =~# "'slow'" || said =~# "'plain'"
    call s:fail('call_timeout', 'a warning about an account that is fine: ' . string(said))
  endif
  let got = map(['slow', 'plain', 'text', 'none', 'half', 'stranger'], 'goda_himalaya#account_call_timeout(v:val)')
  if got != [90, 45, 45, 45, 45, 45]
    call s:fail('call_timeout', 'per account: ' . string(got) . ', want [90, 45, 45, 45, 45, 45]')
  endif
  call goda_himalaya#config(#{bundles: [#{name: name, sources: [
        \ #{account: 'slow', mailbox: 'INBOX'}, #{account: 'plain', mailbox: 'INBOX'},
        \ #{account: 'slow', mailbox: 'Sent', query: 'flag flagged', call_timeout: 7},
        \ #{account: 'stranger', mailbox: 'INBOX'}]}]})
  let s:answer = #{bundleMore: #{envelopes: [], error: '', exhausted: v:true}}
  silent call goda_himalaya#bundle#open(name)
  let bufnr = bufnr('%')
  let sent = map(copy(s:more_args[2]), 'get(v:val, "call_timeout", "missing")')
  if sent != [90, 45, 90, 45]
    call s:fail('call_timeout', 'sent with the sources: ' . string(sent) . ', want [90, 45, 90, 45]')
  endif
  for Bad in [0, -3, '60', 2.5]
    let said = execute('call goda_himalaya#config(#{call_timeout: Bad})')
    if said !~# 'call_timeout must be' || goda_himalaya#option('call_timeout') != 45
      call s:fail('call_timeout', printf('config(#{call_timeout: %s}): said %s, the option is now %s',
            \ string(Bad), string(said), string(goda_himalaya#option('call_timeout'))))
    endif
    unlet Bad
  endfor
  call goda_himalaya#config(#{call_timeout: 1})
  if goda_himalaya#account_call_timeout('plain') != 1
    call s:fail('call_timeout', 'a call_timeout of 1 was not taken')
  endif
  call s:cleanup(bufnr)
  call goda_himalaya#config(#{call_timeout: 30, accounts: []})
endfunction

" Out of the box each process has thirty seconds.
function! s:case_call_timeout_default() abort
  if goda_himalaya#option('call_timeout') != 30 || goda_himalaya#account_call_timeout('anyone') != 30
    call s:fail('call_timeout_default', printf('the option is %s, an account gets %s; want 30 and 30',
          \ string(goda_himalaya#option('call_timeout')), string(goda_himalaya#account_call_timeout('anyone'))))
  endif
endfunction

" An envelope list's load-more that fails is held off the same way: not
" asked for again on every cursor movement, said once, and let go by an
" answer or by a refresh by hand.
function! s:case_envelope_hold() abort
  let rows = map(range(30, 1, -1), {_, n -> s:envelope('o' . n, 'a', 'INBOX', '2026-01-02T00:00', n)})
  let s:answer = #{list: rows}
  silent call goda_himalaya#envelope#open('a', 'HOLD')
  let bufnr = bufnr('%')
  let s:calls = []
  let s:answer.listMore = #{envelopes: [], error: 'connection refused'}
  messages clear
  call s:nudge()
  call s:nudge()
  if count(s:calls, 'listMore') != 1
    call s:fail('envelope_hold', printf('%d load-more(s) after an error, want the one', count(s:calls, 'listMore')))
  endif
  let s:clock += 29
  call s:nudge()
  if count(s:calls, 'listMore') != 1
    call s:fail('envelope_hold', 'retried 29s into a 30s wait')
  endif
  let s:clock += 1
  call s:nudge()
  call s:nudge()
  let said = filter(split(execute('messages'), "\n"), 'v:val =~# "load more failed"')
  if count(s:calls, 'listMore') != 2
    call s:fail('envelope_hold', printf('%d load-more(s) once the wait ran out, want 2', count(s:calls, 'listMore')))
  elseif len(said) != 1
    call s:fail('envelope_hold', printf('the same error was said %d times, want once', len(said)))
  elseif b:himalaya_load_more_delay != 60
    call s:fail('envelope_hold', 'the second wait is ' . b:himalaya_load_more_delay . 's, want 60')
  endif
  " An answer lets it go again, and the next failure waits 30s anew.
  let s:clock += 60
  let s:answer.listMore = #{envelopes: [rows[-1], s:envelope('m1', 'a', 'INBOX', '2026-01-01T00:00', 0)]
        \ + map(range(40), {_, n -> s:envelope('p' . n, 'a', 'INBOX', '2026-01-01T00:00', 0)}), error: ''}
  call s:nudge()
  if count(s:calls, 'listMore') != 3 || index(map(copy(b:himalaya_envelopes), 'v:val.id'), 'm1') < 0
    call s:fail('envelope_hold', 'the retry that answered added nothing')
  elseif b:himalaya_load_more_retry_at != 0 || b:himalaya_load_more_delay != 0
    call s:fail('envelope_hold', 'still held off after an answer')
  endif
  " So does a fetch of new mail the mailbox answers.
  let s:answer.listMore = #{envelopes: [], error: 'connection refused'}
  call setbufvar(bufnr, 'himalaya_has_more', v:true)
  call s:nudge()
  if b:himalaya_load_more_retry_at != s:clock + 30
    call s:fail('envelope_hold', 'a failure after an answer waits ' . (b:himalaya_load_more_retry_at - s:clock) . 's, want 30')
  endif
  let s:answer.list = [s:envelope('n1', 'a', 'INBOX', '2026-01-03T00:00', 99)] + rows
  silent call goda_himalaya#envelope#fetch_new_mail_for(bufnr)
  if b:himalaya_load_more_retry_at != 0
    call s:fail('envelope_hold', 'still held off after the mailbox answered a fetch of new mail')
  endif
  " A refresh by hand lets it go too, even one that fails: the user
  " asked, and the next load-more is the retry they are after.
  call s:nudge()
  if b:himalaya_load_more_retry_at == 0
    call s:fail('envelope_hold', 'a failure after the fetch did not hold load-more off')
  endif
  let s:answer.listError = 'connection refused'
  silent call goda_himalaya#envelope#refresh_all()
  if b:himalaya_load_more_retry_at != 0
    call s:fail('envelope_hold', 'still held off after a refresh by hand')
  endif
  " A refresh that answers lets it go whoever asked: here the automatic
  " fetch falling back to one.
  call s:nudge()
  if b:himalaya_load_more_retry_at == 0
    call s:fail('envelope_hold', 'a failure after the refresh did not hold load-more off')
  endif
  unlet s:answer.listError
  unlet s:answer.listMore
  let s:answer.lists = [[s:envelope('x1', 'a', 'INBOX', '2026-01-04T00:00', 100)], rows]
  call goda_himalaya#config(#{fetch_new_mail_max_pages: 1})
  call goda_himalaya#envelope#fetch_new_mail_for(bufnr, #{auto: v:true})
  call goda_himalaya#config(#{fetch_new_mail_max_pages: 10})
  if b:himalaya_load_more_retry_at != 0
    call s:fail('envelope_hold', 'still held off after the mailbox answered a refresh')
  endif
  call s:cleanup(bufnr)
endfunction

" --------------------------------------------------------------------------

function! s:main() abort
  " Ex mode is never Normal mode: what the user is doing is not looked at.
  call goda_himalaya#auto#_set_check_user(v:false)
  " Nor is the real time: a load-more held off is waited out by s:clock.
  call goda_himalaya#backoff#_set_clock(function('s:tell_time'))
  for name in ['order', 'cursor', 'failed', 'unbounded', 'hidden', 'gone', 'auto', 'heartbeat', 'watchdog', 'prepend', 'put_off', 'prefetch', 'refetch', 'refetch_edges', 'refetch_quiet', 'refetch_whole', 'envelope_refetch',
        \ 'stall_open', 'stall_retry', 'stall_error', 'stall_cleared', 'stall_manual', 'stall_growing', 'stall_note', 'stall_note_kept', 'envelope_hold',
        \ 'call_timeout_default', 'call_timeout']
    try
      call call('s:case_' . name, [])
    catch
      call s:fail(name, 'EXCEPTION ' . v:exception . ' at ' . v:throwpoint)
    endtry
  endfor
  call add(s:out, printf('28 cases, %d failed', s:failed))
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
