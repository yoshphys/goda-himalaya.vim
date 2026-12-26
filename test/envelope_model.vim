" Model-based test of the envelope list (autoload/goda_himalaya/envelope.vim)
" against a mailbox that changes underneath it.
"
"   vim -u NONE -i NONE -N -es -S test/envelope_model.vim
"
" Environment:
"   GH_HEADER        header mode, 'buffer' (default) or 'none'
"   GH_MODEL_SEEDS   random runs per configuration (default 25)
"   GH_MODEL_FIRST   first seed (default 1)
"   GH_MODEL_REPLAY  a REPLAY=... record printed by a failure; runs only that
"   GH_MODEL_OUT     where the report goes (default /dev/stdout)
" Exits 0 when every run held every invariant, 1 otherwise.
"
" The plugin is driven through its real entry points and the only thing
" replaced is goda.vim itself (test/rtp), so goda_himalaya#list() and
" friends, their argument order and s:request()'s failure handling are all
" under test too.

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

" --------------------------------------------------------------------------
" The mailbox: rows newest first, the way a plain IMAP listing answers
" (by arrival). {seq} only ever grows, so a larger one is a later arrival.

let s:m = {}

function! s:reset(total, page_size) abort
  let s:m = #{srv: [], seq: 0, ps: a:page_size, hold: 0, pending: [],
        \ fail_list_at: 0, list_calls: 0, fail_more: 0, snapshot: 'request',
        \ requests: 0, max_held: 0}
  call s:arrive(a:total)
endfunction

function! s:arrive(n) abort
  for i in range(a:n)
    let s:m.seq += 1
    call insert(s:m.srv, #{id: string(s:m.seq), subject: 'S' . s:m.seq . 'E',
          \ from: [], to: [], sender: 'x', date: '2026-01-01T00:00:00Z', flags: []})
  endfor
endfunction

" One himalaya window: rows [size*(page-1), size*page), short at the tail,
" empty past it. A single call is one consistent snapshot.
function! s:window(page, size) abort
  let size = a:size > 0 ? a:size : s:m.ps
  let lo = (a:page - 1) * size
  if lo >= len(s:m.srv)
    return []
  endif
  return deepcopy(s:m.srv[lo : min([lo + size, len(s:m.srv)]) - 1])
endfunction

function! s:serve(method, args) abort
  if a:method ==# 'list'
    let s:m.list_calls += 1
    if s:m.fail_list_at == s:m.list_calls
      throw 'model: list failed'
    endif
    return s:window(a:args[2], a:args[4])
  elseif a:method ==# 'listMore'
    let s:m.requests += 1
    let req = #{cb: a:args[0], token: a:args[1], page: a:args[4], size: a:args[5], held: s:m.hold}
    if s:m.fail_more
      let req.result = #{envelopes: [], error: 'model: listMore failed'}
    elseif s:m.snapshot ==# 'request'
      let req.result = #{envelopes: s:window(req.page, req.size), error: ''}
    endif
    call add(s:m.pending, req)
    return v:true
  elseif a:method ==# 'async'
    " goda_himalaya#async(): the method runs when it is delivered, the way
    " the real one runs in the background after the request returns.
    call add(s:m.pending, #{cb: a:args[0], token: a:args[1], method: a:args[2],
          \ args: a:args[3], held: s:m.hold})
    return v:true
  elseif a:method ==# 'mailboxesAsync'
    " Mailbox roles for the sender column: accepted, never answered, so
    " every row shows its sender, as before the roles are known.
    return v:true
  elseif a:method ==# 'delete' || a:method ==# 'move'
    let ids = a:args[-1]
    call filter(s:m.srv, 'index(ids, v:val.id) < 0')
    return v:true
  elseif a:method ==# 'flag'
    let [_, _, add, flags, ids] = a:args
    for row in s:m.srv
      if index(ids, row.id) >= 0
        for f in flags
          if add && index(row.flags, f) < 0
            call add(row.flags, f)
          elseif !add && index(row.flags, f) >= 0
            call remove(row.flags, index(row.flags, f))
          endif
        endfor
      endif
    endfor
    return v:true
  endif
  return {}
endfunction
let g:GodaFakeRequest = function('s:serve')

" Delivers every pending answer -- or, with {all} false, every one not
" held back by an operation that wants it to land later. Answers can start
" further requests, which wait for the next round.
function! s:deliver(all = v:true) abort
  let pending = s:m.pending
  let s:m.pending = []
  for req in pending
    if req.held && !a:all
      call add(s:m.pending, req)
      continue
    endif
    if has_key(req, 'method')
      try
        let req.result = #{result: s:serve(req.method, req.args), error: ''}
      catch
        let req.result = #{result: v:null, error: v:exception}
      endtry
    elseif !has_key(req, 'result')
      let req.result = #{envelopes: s:window(req.page, req.size), error: ''}
    endif
    call call(req.cb, [req.token, req.result])
  endfor
endfunction

" Delivers until nothing is left in flight but what is held back.
function! s:drain() abort
  for round in range(1000)
    if empty(filter(copy(s:m.pending), '!v:val.held'))
      return
    endif
    call s:deliver(v:false)
  endfor
  throw 'model: requests never stop'
endfunction

" --------------------------------------------------------------------------
" Invariants. Checked after every operation, with nothing in flight.
"
" Vocabulary: HELD = an id in b:himalaya_envelopes. LIVE = held and still
" in the mailbox. STALE = held but gone from the mailbox.
"
" Deliberately NOT asserted, because the design does not promise them:
"   - a STALE row disappearing (it stays until refresh_all());
"   - an arrival showing up before fetch_new_mail() is asked;
"   - anything while a request is in flight;
"   - where a late-DATED arrival lands on a date-ordered backend: this
"     mailbox is arrival-ordered. A date-ordered model must exempt the
"     inserted row from I4/I5 or it will "find" the documented limitation.

function! s:audit() abort
  let ids = map(copy(b:himalaya_envelopes), 'v:val.id')
  let pos = {}
  for k in range(len(s:m.srv))
    let pos[s:m.srv[k].id] = k
  endfor
  let held = {}
  for id in ids
    " I1 no duplicates. Protects line<->row actions: with a repeat, the
    " same message is drawn twice and every overlap-based computation
    " (the shift, the dedup) reads the wrong position.
    if has_key(held, id)
      return 'I1 duplicate id ' . id
    endif
    let held[id] = 1
    let s:m.max_held = max([s:m.max_held, str2nr(id)])
  endfor
  " I2 the header (line 1 in 'buffer' mode, h lines), then line N+h+1 <->
  " envelopes[N]. Protects every cursor action: delete, move and open all
  " act on the row the cursor's LINE NUMBER indexes.
  let h = goda_himalaya#header#lines()
  if goda_himalaya#header#tag(bufnr('%')) !~# '^model\d\+/INBOX$'
    return 'I2 the header is tagged ' . string(goda_himalaya#header#tag(bufnr('%')))
  endif
  if h && getline(1) !~# '^ model\d\+/INBOX $'
    return 'I2 line 1 is not the header: ' . string(getline(1))
  endif
  if empty(ids)
    if line('$') > h + 1
      return printf('I2 empty list drawn as %d lines', line('$'))
    endif
  else
    if line('$') != len(ids) + h
      return printf('I2 %d rows, %d lines', len(ids), line('$'))
    endif
    for k in range(len(ids))
      if stridx(getline(k + h + 1), b:himalaya_envelopes[k].subject) < 0
        return printf('I2 line %d does not show row %s', k + h + 1, ids[k])
      endif
    endfor
  endif
  " I3 LIVE rows are in the mailbox's own order.
  let live = filter(copy(ids), 'has_key(pos, v:val)')
  for k in range(1, max([len(live) - 1, 0]))
    if pos[live[k]] < pos[live[k - 1]]
      return printf('I3 %s is drawn below %s but sits above it', live[k], live[k - 1])
    endif
  endfor
  " I4 no gap: every mailbox row between the first and last LIVE row is
  " held. The silent-loss invariant -- a row skipped here is never fetched
  " again by any load-more. (Rows ABOVE the first live row are unfetched
  " arrivals and are not the list's business yet.)
  if !empty(live)
    for k in range(pos[live[0]], pos[live[-1]])
      if !has_key(held, s:m.srv[k].id)
        return printf('I4 gap: %s (mailbox index %d) is inside the held range but not held', s:m.srv[k].id, k)
      endif
    endfor
  endif
  " I5 "no more" is true: once b:himalaya_has_more is off, no row older
  " than something this list has held is missing. Off wrongly is permanent
  " (nothing turns it back on short of a refresh), which is how an empty
  " page read as the end of the mailbox lost the tail. Rows newer than
  " everything ever held are arrivals and exempt.
  if !b:himalaya_has_more
    for row in s:m.srv
      if str2nr(row.id) <= s:m.max_held && !has_key(held, row.id)
        return printf('I5 has_more is off but %s was never loaded', row.id)
      endif
    endfor
  endif
  " I7 every LIVE row shows the flags it has: a flag change made from here
  " shows once it has landed, on the row it was made on, wherever that row
  " has moved to since (nothing else in this model changes a flag).
  for envelope in b:himalaya_envelopes
    if has_key(pos, envelope.id)
      let want = sort(copy(s:m.srv[pos[envelope.id]].flags))
      if sort(copy(envelope.flags)) !=# want
        return printf('I7 %s shows flags %s, has %s', envelope.id, string(envelope.flags), string(want))
      endif
    endif
  endfor
  " I6 nothing left behind: no fetch marked in flight, nothing still
  " saying it is busy in the header.
  if get(b:, 'himalaya_loading_more', v:false)
    return 'I6 b:himalaya_loading_more still set with nothing in flight'
  endif
  if goda_himalaya#header#busy(bufnr('%'))
    return 'I6 the header still says ' . string(goda_himalaya#header#status(bufnr('%')))
  endif
  return ''
endfunction

" --------------------------------------------------------------------------
" Operations. Each is a plain List so that a failing run prints as data
" and replays exactly, independent of the random generator.

" The id of the envelope under the cursor, or ''.
function! s:cursor_id() abort
  let idx = line('.') - goda_himalaya#header#lines() - 1
  return idx < 0 ? '' : get(get(b:himalaya_envelopes, idx, {}), 'id', '')
endfunction

" Time as the list is told it (goda_himalaya#backoff#_set_clock()). The
" model is about what the list holds, not about when: every approach to
" the end comes long enough after the last for a load-more held off after
" failing (autoload/goda_himalaya/backoff.vim) to be let go again, so a
" 'more' still means a load-more wherever one is due. What holding off
" does on its own is test/bundle_cases.vim's business.
let s:now = 100000
call goda_himalaya#backoff#_set_clock({-> s:now})

function! s:more() abort
  let s:now += 1000
  call cursor(line('$'), 1)
  call goda_himalaya#envelope#maybe_load_more()
endfunction

function! s:apply(op) abort
  let kind = a:op[0]
  if kind ==# 'arrive'
    call s:arrive(a:op[1])
  elseif kind ==# 'extdel'
    " Another client deletes: the rows at these mailbox indexes, in turn.
    for k in a:op[1]
      if !empty(s:m.srv)
        call remove(s:m.srv, k % len(s:m.srv))
      endif
    endfor
  elseif kind ==# 'ldel'
    if !empty(b:himalaya_envelopes)
      let h = goda_himalaya#header#lines()
      call cursor(h + 1 + a:op[1] % (line('$') - h), 1)
      call goda_himalaya#envelope#delete_current()
    endif
  elseif kind ==# 'lseen'
    " Toggle seen on a row, the answer landing in the next drain.
    if !empty(b:himalaya_envelopes)
      let h = goda_himalaya#header#lines()
      call cursor(h + 1 + a:op[1] % (line('$') - h), 1)
      call goda_himalaya#envelope#toggle_flag_current('seen')
    endif
  elseif kind ==# 'more'
    call s:more()
  elseif kind ==# 'more-fail'
    let s:m.fail_more = 1
    call s:more()
    let s:m.fail_more = 0
  elseif kind ==# 'more-then'
    " A load-more in flight while {op[1]} happens. {op[2]} says which
    " mailbox the answer describes: the one at request time or the one at
    " delivery time -- the real fetch runs somewhere in between.
    let s:m.hold = 1
    let s:m.snapshot = a:op[2]
    call s:more()
    let s:m.hold = 0
    call s:apply(a:op[1])
    call s:deliver()
    call s:drain()
    let s:m.snapshot = 'request'
  elseif kind ==# 'more-hidden'
    " The answer lands while no window shows the list.
    let s:m.hold = 1
    call s:more()
    let s:m.hold = 0
    let list = bufnr('%')
    enew
    let scratch = bufnr('%')
    call s:deliver()
    call s:drain()
    execute 'buffer' list
    execute 'bwipeout!' scratch
  elseif kind ==# 'new' || kind ==# 'auto'
    " gR, or the automatic fetch ({op[1]} placing the cursor first). I7:
    " the cursor stays on the envelope it was on, if that is still held.
    if len(a:op) > 1 && !empty(b:himalaya_envelopes)
      let h = goda_himalaya#header#lines()
      call cursor(h + 1 + a:op[1] % (line('$') - h), 1)
    endif
    let before = s:cursor_id()
    if kind ==# 'new'
      call goda_himalaya#envelope#fetch_new_mail()
    else
      call goda_himalaya#envelope#fetch_new_mail_for(bufnr('%'), #{auto: v:true})
    endif
    call s:drain()
    let after = s:cursor_id()
    if before !=# '' && after !=# before
          \ && index(map(copy(b:himalaya_envelopes), 'v:val.id'), before) >= 0
      throw printf('model: I7 fetching new mail moved the cursor from %s to %s', before, after)
    endif
  elseif kind ==# 'refresh'
    call goda_himalaya#envelope#refresh_all()
  elseif kind ==# 'new-fail' || kind ==# 'refresh-fail'
    " The {op[1]}-th page of the walk does not come back.
    let s:m.list_calls = 0
    let s:m.fail_list_at = a:op[1]
    if kind ==# 'new-fail'
      call goda_himalaya#envelope#fetch_new_mail()
    else
      call goda_himalaya#envelope#refresh_all()
    endif
    call s:drain()
    let s:m.fail_list_at = 0
  else
    throw 'model: unknown operation ' . string(a:op)
  endif
  call s:drain()
endfunction

let s:seed = 1
function! s:rnd(n) abort
  let s:seed = (s:seed * 1103515245 + 12345) % 2147483648
  return (s:seed / 65536) % a:n
endfunction

function! s:gen(cfg, nested) abort
  let r = s:rnd(100)
  if r < 26
    return ['more']
  elseif r < 40
    return ['arrive', 1 + s:rnd(a:cfg.burst)]
  elseif r < 55
    " Half the time aimed at what the list holds: deletions ABOVE the
    " list's end are the ones that move its boundary.
    let span = s:rnd(2) ? len(b:himalaya_envelopes) + 5 : len(s:m.srv) + 1
    return ['extdel', map(range(1 + s:rnd(a:cfg.burst)), 's:rnd(span)')]
  elseif r < 60
    return ['ldel', s:rnd(1000)]
  elseif r < 64
    return ['lseen', s:rnd(1000)]
  elseif r < 69
    return ['new']
  elseif r < 73
    return ['auto', s:rnd(1000)]
  elseif r < 77
    return ['refresh']
  elseif r < 80
    return ['more-fail']
  elseif r < 83
    return [s:rnd(2) ? 'new-fail' : 'refresh-fail', 1 + s:rnd(3)]
  elseif a:nested
    return ['more']
  elseif r < 94
    return ['more-then', s:gen(a:cfg, 1), s:rnd(2) ? 'request' : 'delivery']
  endif
  return ['more-hidden']
endfunction

" --------------------------------------------------------------------------
" One run: {total} messages at himalaya page size {ps}, then {ops}.

let s:runs = 0
function! s:run(total, ps, ops, cfg) abort
  let s:runs += 1
  call s:reset(a:total, a:ps)
  let record = #{total: a:total, ps: a:ps, ops: []}
  let step = 'open'
  try
    silent call goda_himalaya#envelope#open('model' . s:runs, 'INBOX')
    call s:drain()
    let list = bufnr('%')
    let why = s:audit()
    let n = 0
    while why ==# '' && n < (a:ops is v:null ? a:cfg.steps : len(a:ops))
      let op = a:ops is v:null ? s:gen(a:cfg, 0) : a:ops[n]
      call add(record.ops, op)
      let step = printf('op %d %s', n, string(op))
      silent call s:apply(op)
      let why = s:audit()
      let n += 1
    endwhile
    " The end-to-end oracles, with the mailbox now left alone.
    if why ==# ''
      let step = 'settle'
      let why = s:settle()
    endif
    if why ==# ''
      " O2 after fetch_new_mail() and loading to the end, every message in
      " the mailbox is on screen (STALE rows may still be there too).
      let step = 'fetch_new_mail + settle'
      silent call goda_himalaya#envelope#fetch_new_mail()
      call s:drain()
      let why = s:settle()
      if why ==# ''
        let ids = map(copy(b:himalaya_envelopes), 'v:val.id')
        let missing = filter(map(copy(s:m.srv), 'v:val.id'), 'index(ids, v:val) < 0')
        let why = empty(missing) ? '' : 'O2 still missing ' . string(missing[: 5])
      endif
    endif
    if why ==# ''
      " O3 after refresh_all() and loading to the end, the list IS the mailbox.
      let step = 'refresh_all + settle'
      silent call goda_himalaya#envelope#refresh_all()
      call s:drain()
      let why = s:settle()
      if why ==# '' && map(copy(b:himalaya_envelopes), 'v:val.id') !=# map(copy(s:m.srv), 'v:val.id')
        let why = 'O3 the list is not the mailbox after refresh_all()'
      endif
    endif
  catch
    let why = 'EXCEPTION ' . v:exception . ' at ' . v:throwpoint
  endtry
  silent! execute 'bwipeout!' list
  return why ==# '' ? '' : printf("%s\n  at: %s\n  REPLAY=%s", why, step, string(record))
endfunction

" O1 load-more terminates: with the mailbox quiet, repeating it turns
" b:himalaya_has_more off within a budget proportional to what is left --
" and (I5) it is then right. The budget is what catches a list that asks
" for the same window forever, or needs several fetches per page.
function! s:settle() abort
  let budget = len(s:m.srv) / s:m.ps + 8
  let before = s:m.requests
  for i in range(budget)
    if !b:himalaya_has_more
      break
    endif
    silent call s:more()
    call s:drain()
    let why = s:audit()
    if why !=# ''
      return why
    endif
  endfor
  if b:himalaya_has_more
    return printf('O1 has_more still on after %d load-mores (%d requests) over %d messages at page size %d',
          \ budget, s:m.requests - before, len(s:m.srv), s:m.ps)
  endif
  return ''
endfunction

" --------------------------------------------------------------------------

" Cases that once failed, kept as data. Add the REPLAY= record of anything
" this test ever finds.
let s:pinned = [
      \ #{name: 'another client removes more than a page of held rows',
      \   total: 25, ps: 10, ops: [['more'], ['extdel', repeat([0], 15)], ['more'], ['more']]},
      \ #{name: 'one held row removed, then mail arrives while a load-more is in flight',
      \   total: 40, ps: 10, ops: [['extdel', [3]], ['more-then', ['arrive', 1], 'delivery'], ['more']]},
      \ #{name: 'the answer that does not line up lands with the list in no window',
      \   total: 30, ps: 10, ops: [['more'], ['extdel', repeat([0], 15)], ['more-hidden'], ['more'], ['more']]},
      \ #{name: 'a mailbox smaller than one page', total: 7, ps: 10, ops: [['more'], ['more']]},
      \ #{name: 'an empty mailbox that then receives mail', total: 0, ps: 10, ops: [['more'], ['arrive', 3], ['new'], ['more']]},
      \ ]

let s:configs = [
      \ #{name: 'page 10',        ps: 10, max_total: 180, burst: 12, steps: 40},
      \ #{name: 'page 25, bulk',  ps: 25, max_total: 300, burst: 40, steps: 30},
      \ #{name: 'page 3',         ps: 3,  max_total: 40,  burst: 4,  steps: 40},
      \ #{name: 'page 1',         ps: 1,  max_total: 12,  burst: 2,  steps: 30},
      \ ]

function! s:main() abort
  let out = []
  let failures = 0
  let total = 0
  if $GH_MODEL_REPLAY !=# ''
    let rec = eval($GH_MODEL_REPLAY)
    let why = s:run(rec.total, rec.ps, rec.ops, {})
    let out = [why ==# '' ? 'replay: ok' : 'FAIL replay: ' . why]
    let failures = why !=# ''
  else
    for case in s:pinned
      let total += 1
      let why = s:run(case.total, case.ps, case.ops, {})
      if why !=# ''
        let failures += 1
        call add(out, printf('FAIL pinned "%s": %s', case.name, why))
      endif
    endfor
    let first = $GH_MODEL_FIRST ==# '' ? 1 : str2nr($GH_MODEL_FIRST)
    let seeds = $GH_MODEL_SEEDS ==# '' ? 25 : str2nr($GH_MODEL_SEEDS)
    for c in range(len(s:configs))
      let cfg = s:configs[c]
      for seed in range(first, first + seeds - 1)
        let total += 1
        let s:seed = seed * 7919 + c
        let why = s:run(s:rnd(cfg.max_total + 1), cfg.ps, v:null, cfg)
        if why !=# ''
          let failures += 1
          if failures <= 5
            call add(out, printf('FAIL config "%s" seed %d: %s', cfg.name, seed, why))
          endif
        endif
      endfor
    endfor
    call add(out, printf('%d runs, %d failed', total, failures))
  endif
  call writefile(out, $GH_MODEL_OUT ==# '' ? '/dev/stdout' : $GH_MODEL_OUT)
  return failures
endfunction

if v:version < 901
  call writefile(['SKIP: needs Vim 9.1 or later'], $GH_MODEL_OUT ==# '' ? '/dev/stdout' : $GH_MODEL_OUT)
  qall!
endif
try
  let s:failed = s:main()
catch
  call writefile(['FAIL harness: ' . v:exception . ' at ' . v:throwpoint], '/dev/stdout')
  let s:failed = 1
endtry
if s:failed
  cquit 1
endif
qall!
