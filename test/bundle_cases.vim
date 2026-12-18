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

function! s:serve(method, args) abort
  call add(s:calls, a:method)
  if a:method ==# 'bundleMore' || a:method ==# 'bundleNew'
    let reply = get(s:answer, a:method, #{envelopes: [], error: ''})
    if get(reply, '_hold', 0)
      let s:held = #{cb: a:args[0], token: a:args[1], reply: reply}
      return v:true
    endif
    call call(a:args[0], [a:args[1], reply])
    return v:true
  elseif a:method ==# 'mailboxesAsync'
    " Mailbox roles for the sender column: accepted, never answered, so
    " every row shows its sender, as before the roles are known.
    return v:true
  elseif a:method ==# 'async'
    " goda_himalaya#async(): {callback, token, method, args}. Every action
    " succeeds at once; what it did is recorded like any other call.
    call add(s:calls, a:args[2])
    " An envelope list's own page: s:answer.list, whatever page is asked.
    let result = a:args[2] ==# 'list' ? get(s:answer, 'list', []) : v:true
    call call(a:args[0], [a:args[1], #{result: result, error: ''}])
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

function! s:main() abort
  " Ex mode is never Normal mode: what the user is doing is not looked at.
  call goda_himalaya#auto#_set_check_user(v:false)
  for name in ['order', 'cursor', 'failed', 'unbounded', 'hidden', 'gone', 'auto', 'heartbeat', 'watchdog', 'prepend', 'put_off', 'prefetch']
    try
      call call('s:case_' . name, [])
    catch
      call s:fail(name, 'EXCEPTION ' . v:exception . ' at ' . v:throwpoint)
    endtry
  endfor
  call add(s:out, printf('12 cases, %d failed', s:failed))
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
