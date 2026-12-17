" The account picker: pick one of goda_himalaya#accounts_registry()' or
" goda_himalaya#custom_mailbox_registry()' own names, both shown together in
" one flat list, and open it. Unlike every other buffer this plugin
" renders, this one manages no window of its own: creating (and
" closing) the window to put it in is entirely the caller's job (see
" the file header's own example), the same way vim-fern/ddu-ui-filer
" leave presentation to the user and only hand back a buffer to put
" somewhere.
"
" A single screen, not two: every registered account and custom_mailbox
" entry is a line (no header separates them -- see goda_himalaya#config()
" for what tells them apart, "display_name" is how each shows up here).
" Order: every custom_mailbox entry first, then every account entry,
" each group in its own goda_himalaya#config() registration order -- never
" alphabetical, and the two groups never interleaved (see s:rebuild()).
" An account entry can additionally be
" expanded (goda_himalaya#account_picker#toggle_expand(), like a directory) into
" that account's own real mailboxes, shown indented right below it,
" collapsed again hiding them; a custom_mailbox entry cannot (its own
" sources already name explicit (account, mailbox) pairs -- there is no
" single account to list the real mailboxes of).
"
" Selecting (goda_himalaya#account_picker#select()) a real-mailbox child always
" opens that one (account, mailbox) pair directly. Selecting a
" custom_mailbox entry runs its own {default_action} if it has one
" (see goda_himalaya#custom_mailbox_registry(), autoload/goda_himalaya.vim), or
" else goda_himalaya#account_picker#open_entry({name}) (opens its merged view, see
" goda-himalaya-mailbox) if not. Selecting an account entry likewise runs
" its own {default_action} if it has one, or else simply expands it (there
" being no merged view of a single bare account to fall back to the
" way a custom_mailbox entry's own default does). A {default_action}
" that wants the same "open and close the account picker" behavior can call
" goda_himalaya#account_picker#open_entry()/open_mailbox() itself; one that
" instead wants to act like a directory's own default action --
" expand, then move the cursor onto one particular child, without
" opening or closing anything yet -- can be written directly out of
" goda_himalaya#account_picker#expand()/jump_to_child(), e.g.:
"
"   function! s:expand_and_move(mailbox) abort
"     let mailbox = a:mailbox
"     return {-> [goda_himalaya#account_picker#expand(), goda_himalaya#account_picker#jump_to_child(mailbox)]}
"   endfunction
"   ...
"   call goda_himalaya#config(#{accounts: [
"         \ #{name: 'work', display_name: 'work',
"         \   default_action: s:expand_and_move('Inbox')},
"         \ ]})
"
" (the list literal above is just a cheap "call both, keep neither
" result" trick; a two-statement function works just as well. Without
" this, selecting "work" would still just expand it -- see above -- so
" {default_action} here is only for landing the cursor on Inbox right
" away, not for making it expandable at all.)
"
" This plugin opens no window of its own: wrap goda_himalaya#account_picker#render()
" via goda_himalaya#popup#open() in whatever window you like (see the README's
" own configuration example). <CR> (select()) and q are bound for you, and
" overridable from a FileType goda-himalaya-account-picker autocmd (see
" |goda-himalaya-picker|); goda_himalaya#account_picker#toggle_expand() is yours to
" bind.
"
" NOTE: {default_action} above runs from select() and from nothing else -- so
" rebinding <CR> to something other than select() turns it off.
"
" On open, the cursor starts on goda_himalaya#config()'s own default_mailbox
" (see autoload/goda_himalaya.vim): 2 elements [{account}, {mailbox}] expand
" {account} and move onto its own real mailbox {mailbox}; 1 element
" [{name}] just moves onto that custom_mailbox entry. No particular
" line if none is configured, or it names something no longer there.
"
" Buffer-local state: b:himalaya_account_picker_items (0-indexed; see
" autoload/goda_himalaya/popup.vim for how that maps onto actual buffer
" lines, line 1 here being a fixed title rather than an item); an item
" is tagged {kind: 'account', name, depth: 0} (an entry's own name, in
" goda_himalaya#accounts_registry()), {kind: 'custom', name, depth: 0} (an
" entry's own name, in goda_himalaya#custom_mailbox_registry()), or {kind: 'realmailbox',
" account, name, depth: 1} (goda_himalaya#mailboxes()'s own fields plus
" which account it is from, a child of an expanded 'account' item,
" shown right below it).
" b:himalaya_account_picker_expanded: {account name: true}, which account
" entries are currently expanded; persists across re-renders within
" the same account-picker buffer (toggling one, or jumping to
" default_mailbox, only ever changes this and re-renders, never
" starting over).
" b:himalaya_account_picker_pending/b:himalaya_account_picker_queue: this buffer's
" own bookkeeping for its unread-badge fetches (see s:drain_queue()
" below) -- {account: true} currently in flight, and the list of
" accounts still waiting their turn, respectively. goda_himalaya#config()'s
" own max_concurrent_requests (goda_himalaya#max_concurrent_requests())
" caps how many of the former there ever are at once.
" Window-local state: w:himalaya_account_picker_anchor, the window to open the
" selected mailbox's buffer in (see goda_himalaya#account_picker#open_entry()/
" open_mailbox()).

" (Re-)builds b:himalaya_account_picker_items from scratch
" (goda_himalaya#custom_mailbox_registry()'s own names, then
" goda_himalaya#accounts_registry()'s, each group in its own registration
" order -- see s:rebuild() -- each account entry with its own real mailboxes
" right below it if b:himalaya_account_picker_expanded says it is expanded) and
" renders it into the current buffer (bufname goda-himalaya://account-picker;
" bufhidden=wipe, see ftplugin/goda-himalaya-account-picker.vim, so it starts over
" -- nothing expanded -- every time this is called into a fresh window, same
" as this plugin's other short-lived buffers). Always positions the cursor on
" goda_himalaya#config()'s own default_mailbox afterward (see the file
" header).
"
" The names themselves render immediately (goda_himalaya#accounts_registry()/
" goda_himalaya#custom_mailbox_registry() are plain local config, no RPC
" involved); their own unread badges are not -- s:kick_off_badge_fetches()
" below starts fetching those in the background right after, so this
" never blocks on them the way it once did (see s:ensure_mailboxes_async()'s
" own comment for the queueing/spinner side of that).
function! goda_himalaya#account_picker#render(anchor = 0) abort
  let bufname = 'goda-himalaya://account-picker'
  " Anchored (^...$): bufnr() falls back to a substring match with no
  " exact one (see :help bufname()), and this literal bufname is itself
  " a substring of e.g. "goda-himalaya://account-picker/INBOX" -- the envelope-
  " list buffer of an account actually named "account-picker" -- which would
  " otherwise get mistaken for this one.
  let bufnr = bufnr('^' . bufname . '$')
  if bufnr ==# -1
    execute 'edit' fnameescape(bufname)
  else
    execute 'buffer' bufnr
  endif
  let w:himalaya_account_picker_anchor = a:anchor isnot# 0 ? a:anchor : win_getid(winnr('#'))
  " <CR>/q only: this one is not otherwise built on that module (see its own
  " file header for why), but shares the two keymaps every picker has.
  " goda_himalaya#account_picker#toggle_expand() has no counterpart in the flat
  " pickers, so it is left to the user, as everything past <CR>/q is.
  call goda_himalaya#picker#bind_keymaps('goda_himalaya#account_picker#select')
  " After the keymaps, so a FileType autocmd overriding them runs last and
  " wins, and with the anchor already in place (same ordering as
  " goda_himalaya#picker#open()). b:himalaya_account_picker_items is NOT ready yet
  " at that point, which is why current() below guards on it as well.
  setlocal filetype=goda-himalaya-account-picker
  let b:himalaya_account_picker_expanded = get(b:, 'himalaya_account_picker_expanded', {})
  let b:himalaya_account_picker_pending = {}
  let b:himalaya_account_picker_queue = []
  " Reset once per render(), i.e. once per fresh account-picker open -- not
  " inside s:rebuild() (see s:account_mailboxes()'s own comment), which
  " runs again on its own within the SAME open for expand()/collapse()/
  " a 2-element default_mailbox (that one calls s:rebuild() twice by
  " itself); resetting there would throw away and immediately re-fetch
  " the very cache this exists to avoid repeating, on every one of those.
  let s:mailboxes_cache = {}
  call s:rebuild()
  call s:go_to_default()
  call s:kick_off_badge_fetches(bufnr('%'))
endfunction

" s:format_item()'s own per-render cache of each account's own
" mailboxes, reset once per goda_himalaya#account_picker#render() (a fresh
" account-picker open): several entries/sources can share the same account,
" and account mailboxes rarely change moment to moment, so there is
" little reason to repeat that fetch once per entry, or once per
" expand()/collapse()/s:rebuild() call, within the same account-picker
" session.
"
" A pure read: populating a missing entry is s:ensure_mailboxes_async()'s
" own job now (see goda_himalaya#account_picker#_mailboxes_loaded()), not this
" function's -- this plugin no longer blocks account-picker rendering on a
" synchronous goda_himalaya#mailboxes() call per account (see
" goda_himalaya#account_picker#render()'s own comment). An account not yet
" fetched (or that failed, see _mailboxes_loaded()) simply reads back
" as [], the same "nothing to show a badge for yet" s:account_unread()/
" s:custom_unread() already treat an account with no real mailboxes as.
let s:mailboxes_cache = {}

function! s:account_mailboxes(account) abort
  return get(s:mailboxes_cache, a:account, [])
endfunction

" {mailboxes} (goda_himalaya#mailboxes(account)'s own list)'s entry named
" {name} (case-insensitively, as goda_himalaya#resolve_mailbox() itself
" matches), or, {name} empty, its own inbox by role first then the
" literal name "INBOX" (mirroring the Go side's own inboxMailboxName(),
" merge.go) -- the same resolution a MailboxSource with an empty
" {mailbox} gets server-side. {} if nothing matches.
function! s:resolve_source_mailbox(mailboxes, name) abort
  if !empty(a:name)
    for m in a:mailboxes
      if tolower(m.name) ==# tolower(a:name)
        return m
      endif
    endfor
    return {}
  endif
  for m in a:mailboxes
    if tolower(get(m, 'role', '')) ==# 'inbox'
      return m
    endif
  endfor
  for m in a:mailboxes
    if tolower(m.name) ==# 'inbox'
      return m
    endif
  endfor
  return {}
endfunction

" Roles s:account_unread()/s:custom_unread() (an empty {mailbox}
" resolution, s:resolve_source_mailbox()) leave out of their own
" total: "all" (Gmail's own All Mail, which re-reports every other
" mailbox's own unread count a second time -- including it would
" roughly double the total) and "junk"/"trash" (whose own "unread"
" count is not mail actually waiting on anyone).
let s:unread_excluded_roles = ['all', 'junk', 'trash']

" {account}'s own total unread count, summed across every real mailbox
" it has except s:unread_excluded_roles (goda_himalaya#mailboxes()' own
" {unread}, v:null where the backend does not report one, counted as
" 0). v:null if truly none of the counted ones report one at all
" (shown as no badge at all, same as a realmailbox item's own unread
" v:null -- see s:format_item()), rather than "0", which would
" otherwise be indistinguishable from "really zero".
function! s:account_unread(account) abort
  let mailboxes = s:account_mailboxes(a:account)
  if empty(mailboxes)
    return v:null
  endif
  let total = 0
  let any = v:false
  for m in mailboxes
    if index(s:unread_excluded_roles, tolower(get(m, 'role', ''))) >= 0
      continue
    endif
    let u = get(m, 'unread', v:null)
    if u isnot# v:null
      let any = v:true
      let total += u
    endif
  endfor
  return any ? total : v:null
endfunction

" {spec}'s own total unread count (a custom_mailbox entry's own
" {sources}): summed across every source whose own {query} is empty
" (an uncached search's own "how many unread" is not a single cheap
" lookup the way a plain mailbox listing's is, so a Query'd source is
" simply left out of the badge rather than counted as 0). v:null under
" the same "nothing to report" rule as s:account_unread().
function! s:custom_unread(spec) abort
  let total = 0
  let any = v:false
  for src in get(a:spec, 'sources', [])
    if !empty(get(src, 'query', ''))
      continue
    endif
    let m = s:resolve_source_mailbox(s:account_mailboxes(src.account), get(src, 'mailbox', ''))
    let u = get(m, 'unread', v:null)
    if u isnot# v:null
      let any = v:true
      let total += u
    endif
  endfor
  return any ? total : v:null
endfunction

" Rebuilds b:himalaya_account_picker_items and redraws, without touching the
" cursor (callers reposition it themselves afterward). Order: every
" custom_mailbox entry first, then every account entry, each group in
" its own goda_himalaya#config() registration order (goda_himalaya#custom_mailbox_registry()/
" goda_himalaya#accounts_registry() are plain Lists, which (unlike a
" Dictionary's own keys()/values()/items() -- NOT insertion-ordered in
" Vim, confirmed empirically) really do keep the order their elements
" were given in) -- never alphabetical, and never interleaved between
" the two groups.
function! s:rebuild() abort
  let entries = []
  for spec in goda_himalaya#custom_mailbox_registry()
    call add(entries, [spec.name, 'custom'])
  endfor
  for spec in goda_himalaya#accounts_registry()
    call add(entries, [spec.name, 'account'])
  endfor
  let b:himalaya_account_picker_items = []
  for [name, kind] in entries
    call add(b:himalaya_account_picker_items, #{kind: kind, name: name, depth: 0})
    if kind ==# 'account' && get(b:himalaya_account_picker_expanded, name, v:false)
      call extend(b:himalaya_account_picker_items, s:realmailbox_items(name))
    endif
  endfor
  call goda_himalaya#popup#render('Account picker',
        \ map(copy(b:himalaya_account_picker_items), {_, i -> s:format_item(i)}))
endfunction

" {account}'s own real mailboxes, tagged {kind: 'realmailbox', account,
" depth: 1} alongside goda_himalaya#mailboxes()'s own fields. Reads
" s:account_mailboxes()'s own cache rather than fetching on its own: by
" the time an account is actually expanded, its own badge fetch (see
" s:kick_off_badge_fetches()) has very likely already landed, since
" every registered account is queued for one from the moment the
" account-picker opens -- expanding one just shows what is already there
" (or, that account's own fetch still pending, nothing yet: see
" goda_himalaya#account_picker#expand()'s own comment).
function! s:realmailbox_items(account) abort
  return map(copy(s:account_mailboxes(a:account)),
        \ {_, m -> extend(copy(m), #{kind: 'realmailbox', account: a:account, depth: 1})})
endfunction

" Whether {item}'s own badge is still unknown -- its own account (an
" 'account' item) or any one of its own sources' accounts (a 'custom'
" item) not yet in s:mailboxes_cache -- i.e. whether s:format_item()
" below should still show an animated placeholder for it rather than a
" real badge.
function! s:item_pending(item) abort
  if a:item.kind ==# 'account'
    return !has_key(s:mailboxes_cache, a:item.name)
  endif
  if a:item.kind ==# 'custom'
    let spec = goda_himalaya#custom_mailbox_spec(a:item.name)
    for src in get(spec, 'sources', [])
      if !has_key(s:mailboxes_cache, src.account)
        return v:true
      endif
    endfor
  endif
  return v:false
endfunction

" {name} with its own unread count appended in parens, or {name} alone
" if {unread} is v:null (nothing to report, see s:account_unread()'s
" own doc comment) or exactly 0 (not worth a "(0)" every mailbox with
" nothing waiting would otherwise show).
function! s:with_badge(name, unread) abort
  return (a:unread isnot# v:null && a:unread > 0) ? printf('%s (%d)', a:name, a:unread) : a:name
endfunction

function! s:format_item(item) abort
  if a:item.kind ==# 'realmailbox'
    return '   ' . s:with_badge(a:item.name, get(a:item, 'unread', v:null))
  endif
  let spec = a:item.kind ==# 'account' ? goda_himalaya#account_spec(a:item.name)
        \ : goda_himalaya#custom_mailbox_spec(a:item.name)
  let name = get(spec, 'display_name', a:item.name)
  if s:item_pending(a:item)
    " Right next to this one item's own name, besides the header's own
    " "loading mailboxes..." -- see s:start_anim() below, which ticks this
    " same glyph forward and re-renders for as long as ANY item here
    " is still pending.
    return ' ' . name . ' ' . goda_himalaya#spinner#glyph(get(s:anim_frame, bufnr('%'), 0))
  endif
  let unread = a:item.kind ==# 'account' ? s:account_unread(a:item.name) : s:custom_unread(spec)
  return ' ' . s:with_badge(name, unread)
endfunction

" s:start_anim()'s own per-bufnr timer/frame index, for the animated
" glyph s:format_item() appends to a still-pending item's own label
" (see s:item_pending()). Script-local like s:mailboxes_cache, keyed by
" bufnr rather than assuming a single account-picker instance for the same
" reason (see s:stop_anim()).
let s:anim_timer = {} " bufnr -> timer id
let s:anim_frame = {} " bufnr -> current frame index
let s:anim_job = {} " bufnr -> its goda_himalaya#header#begin() id

" Starts (if not already running) {bufnr}'s own animation, ticking
" every goda_himalaya#spinner#interval() ms and re-rendering every window
" still showing it for as long as anything in it is still pending (see
" s:ensure_mailboxes_async()/goda_himalaya#account_picker#_mailboxes_loaded(),
" which start/stop this).
function! s:start_anim(bufnr) abort
  if has_key(s:anim_timer, a:bufnr)
    return
  endif
  let s:anim_frame[a:bufnr] = 0
  " The header says so too, for when the pending items are scrolled out
  " of sight or collapsed.
  let s:anim_job[a:bufnr] = goda_himalaya#header#begin(a:bufnr, 'loading mailboxes...')
  let s:anim_timer[a:bufnr] = timer_start(goda_himalaya#spinner#interval(),
        \ {-> s:tick_anim(a:bufnr)}, #{repeat: -1})
endfunction

function! s:stop_anim(bufnr) abort
  if has_key(s:anim_timer, a:bufnr)
    call timer_stop(s:anim_timer[a:bufnr])
    call remove(s:anim_timer, a:bufnr)
  endif
  if has_key(s:anim_job, a:bufnr)
    call goda_himalaya#header#end(a:bufnr, remove(s:anim_job, a:bufnr))
  endif
  if has_key(s:anim_frame, a:bufnr)
    call remove(s:anim_frame, a:bufnr)
  endif
endfunction

function! s:tick_anim(bufnr) abort
  if !bufexists(a:bufnr) || !has_key(s:anim_timer, a:bufnr)
    " The buffer is gone (e.g. closed/wiped mid-fetch); nothing left to
    " animate, and nothing will ever stop this timer otherwise -- same
    " reasoning as spinner.vim's own s:tick()/s:tick_trailing().
    call s:stop_anim(a:bufnr)
    return
  endif
  let s:anim_frame[a:bufnr] += 1
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:rebuild_preserving_cursor()')
  endfor
endfunction

" Re-fetches the accounts registered as either a 'custom' entry's own
" source account or an 'account' entry's own name (deduplicated),
" skipping anything already in s:mailboxes_cache, and queues the rest
" (b:himalaya_account_picker_queue) for s:drain_queue() to start as this
" buffer's own concurrency limit (goda_himalaya#max_concurrent_requests())
" allows. Called once per goda_himalaya#account_picker#render().
"
" Built as a List, in s:rebuild()'s own display order (custom_mailbox
" entries' own accounts first, then plain account entries), not a
" Dictionary's own keys() -- NOT insertion-ordered in Vim, confirmed
" empirically, see goda_himalaya#accounts_registry()'s own doc comment --
" which would otherwise fetch in a different, unpredictable order
" from the one actually shown on screen (a Dictionary used here only
" for O(1) membership testing while building the List, never iterated
" for order).
function! s:kick_off_badge_fetches(bufnr) abort
  let seen = {}
  let queue = []
  for spec in goda_himalaya#custom_mailbox_registry()
    for src in get(spec, 'sources', [])
      if !has_key(seen, src.account)
        let seen[src.account] = v:true
        call add(queue, src.account)
      endif
    endfor
  endfor
  for spec in goda_himalaya#accounts_registry()
    if !has_key(seen, spec.name)
      let seen[spec.name] = v:true
      call add(queue, spec.name)
    endif
  endfor
  call setbufvar(a:bufnr, 'himalaya_account_picker_queue',
        \ filter(queue, {_, a -> !has_key(s:mailboxes_cache, a)}))
  call s:drain_queue(a:bufnr)
endfunction

" Starts as many of {bufnr}'s own b:himalaya_account_picker_queue (FIFO) as
" goda_himalaya#max_concurrent_requests() still allows -- b:himalaya_account_picker_pending's
" own size counts against that limit -- leaving the rest queued.
" goda_himalaya#account_picker#_mailboxes_loaded() calls this again every time one
" finishes, to pull the next one in; s:prioritize() calls it after
" moving one to the front, in case a slot happens to already be free.
"
" The setbufvar()s below are NOT redundant with the getbufvar()s right
" above them. List/Dict values are reference types in Vim, so with
" b:himalaya_account_picker_queue already set to a real List, mutating
" {queue} in place would in fact already commit back to it with no
" setbufvar() at all (confirmed directly) -- but that is beside the
" point here: getbufvar(bufnr, name, default) returns {default}
" ITSELF, a plain literal with no link back to the buffer at all,
" whenever {name} does not already exist on {bufnr} (confirmed
" empirically too -- mutate what a defaulting getbufvar() returned,
" then getbufvar() again: the mutation is gone), and THAT is what the
" explicit setbufvar() guards against. b:himalaya_account_picker_queue
" happens to always already exist by the time this runs (render()'s
" own `let b:himalaya_account_picker_queue = []`, unconditionally, before
" anything ever queues into it), so today the default branch here is
" actually unreachable -- but that is an invariant of the surrounding
" code, not of getbufvar() itself, and not something this function can
" see or enforce from here. Keep the explicit setbufvar(): it is the
" only thing that would still work correctly if that invariant ever
" stopped holding.
function! s:drain_queue(bufnr) abort
  let pending = getbufvar(a:bufnr, 'himalaya_account_picker_pending', {})
  let queue = getbufvar(a:bufnr, 'himalaya_account_picker_queue', [])
  let limit = goda_himalaya#max_concurrent_requests()
  while len(pending) < limit && !empty(queue)
    let account = remove(queue, 0)
    call setbufvar(a:bufnr, 'himalaya_account_picker_queue', queue)
    call s:ensure_mailboxes_async(a:bufnr, account)
    let pending = getbufvar(a:bufnr, 'himalaya_account_picker_pending', {})
    let queue = getbufvar(a:bufnr, 'himalaya_account_picker_queue', [])
  endwhile
  call setbufvar(a:bufnr, 'himalaya_account_picker_queue', queue)
endfunction

" Starts {account}'s own background mailbox fetch for {bufnr}, unless
" it is already cached or already running (both no-ops here -- a
" caller wanting to jump {account} ahead of the rest of the queue
" instead wants s:prioritize() below, not this). Marks it pending,
" starts the per-item spinner animation if this is the first thing
" pending, and starts the fetch itself; if it could not even be
" started, undoes both right away and tries the next queued account
" instead (rather than leaving a slot "pending" forever for an answer
" that will never come).
function! s:ensure_mailboxes_async(bufnr, account) abort
  if has_key(s:mailboxes_cache, a:account)
    return
  endif
  let pending = getbufvar(a:bufnr, 'himalaya_account_picker_pending', {})
  if has_key(pending, a:account)
    return
  endif
  let pending[a:account] = v:true
  call setbufvar(a:bufnr, 'himalaya_account_picker_pending', pending)
  call s:start_anim(a:bufnr)
  if !goda_himalaya#mailboxes_async('goda_himalaya#account_picker#_mailboxes_loaded',
        \ #{bufnr: a:bufnr, account: a:account}, a:account)
    echomsg 'himalaya: could not start loading ' . a:account . '''s mailboxes'
    call s:settle(a:bufnr, a:account, [])
  endif
endfunction

" goda_himalaya#mailboxes_async()'s own callback for s:ensure_mailboxes_async()
" above. {token} is exactly what that call passed: {bufnr, account}.
" Dropped outright if {bufnr} no longer exists (the account picker is
" bufhidden=wipe, see the file header -- closing and reopening it gets
" a genuinely new bufnr, which naturally makes any answer still owed to
" the old one moot) or, defensively, if {account} is not (any longer)
" actually marked pending for it.
function! goda_himalaya#account_picker#_mailboxes_loaded(token, result) abort
  let bufnr = a:token.bufnr
  if !bufexists(bufnr)
    return
  endif
  let pending = getbufvar(bufnr, 'himalaya_account_picker_pending', {})
  if !has_key(pending, a:token.account)
    return
  endif
  let error = get(a:result, 'error', '')
  if !empty(error)
    echomsg 'himalaya: could not load ' . a:token.account . '''s mailboxes: ' . error
  endif
  call s:settle(bufnr, a:token.account, empty(error) ? a:result.mailboxes : [])
endfunction

" {account}'s own fetch is done, one way or another (landed, failed to
" land, or -- s:ensure_mailboxes_async()'s own call -- never even
" started): shared tail for that function's own failure path and
" goda_himalaya#account_picker#_mailboxes_loaded() above, which otherwise had to
" keep two copies of "cache it, clear pending, drain the next one in,
" stop the animation once nothing is left pending/queued, re-render
" every window" in sync by hand (exactly the kind of drift that once
" left one of the two without the re-render fix the other one had).
" {mailboxes} is [] for a failure of either kind -- the same "nothing
" to show a badge (or, if {account} is also the target of a deferred
" jump_to_child(), nothing to jump to) for" meaning s:account_mailboxes()
" already gives an account nothing is cached for.
function! s:settle(bufnr, account, mailboxes) abort
  let pending = getbufvar(a:bufnr, 'himalaya_account_picker_pending', {})
  if has_key(pending, a:account)
    call remove(pending, a:account)
  endif
  call setbufvar(a:bufnr, 'himalaya_account_picker_pending', pending)
  let s:mailboxes_cache[a:account] = a:mailboxes
  call s:drain_queue(a:bufnr)
  let pending = getbufvar(a:bufnr, 'himalaya_account_picker_pending', {})
  let queue = getbufvar(a:bufnr, 'himalaya_account_picker_queue', [])
  if empty(pending) && empty(queue)
    call s:stop_anim(a:bufnr)
  endif
  for winid in win_findbuf(a:bufnr)
    call win_execute(winid, 'call s:rebuild_preserving_cursor()')
    call win_execute(winid, 'call s:apply_pending_jump(' . string(a:account) . ')')
  endfor
endfunction

" goda_himalaya#account_picker#jump_to_child()'s own completion half: if a jump
" onto {account}'s own child was deferred because {account}'s own
" fetch had not landed yet, and this is that very account, finishes
" it now (s:rebuild_preserving_cursor() right before this, in
" goda_himalaya#account_picker#_mailboxes_loaded() above, already put the real
" children in place). No-op (leaving b:himalaya_account_picker_pending_jump
" as is, e.g. {account} got collapsed again in the meantime) if the
" child still cannot be found even now.
function! s:apply_pending_jump(account) abort
  let pending = get(b:, 'himalaya_account_picker_pending_jump', {})
  if get(pending, 'account', '') !=# a:account
    return
  endif
  if s:try_jump_to_child(a:account, pending.mailbox)
    unlet b:himalaya_account_picker_pending_jump
  endif
endfunction

" s:rebuild(), but restoring the cursor onto whatever logical item it
" was on before (by kind/name, a realmailbox's own parent account name
" too) rather than leaving it whatever s:rebuild()'s own %delete+append
" happens to land on, since an async answer can rebuild the buffer
" under the cursor at any time.
function! s:rebuild_preserving_cursor() abort
  let cur = goda_himalaya#account_picker#current()
  let parent = !empty(cur) && cur.kind ==# 'realmailbox' ? s:parent_account_name_at_cursor() : ''
  call s:rebuild()
  if empty(cur)
    return
  endif
  if cur.kind ==# 'realmailbox'
    call s:go_to_entry(parent, 'account')
    " s:try_jump_to_child(), not the public goda_himalaya#account_picker#jump_to_child():
    " that one's own "not found yet" fallback OVERWRITES
    " b:himalaya_account_picker_pending_jump, which is exactly wrong here --
    " this call just wants to put the cursor back where it logically
    " was, not register a new deferred jump every single animation
    " tick (s:tick_anim()) or fetch completion (s:settle()) this runs
    " from. Discards the found/not-found result: if the child is not
    " there right now, there is nothing better to do than leave the
    " cursor on the parent account entry, same as the "no particular
    " realmailbox child" branch below already does for every other
    " kind of item.
    call s:try_jump_to_child(parent, cur.name)
  else
    call s:go_to_entry(cur.name, cur.kind)
  endif
endfunction

" Moves {account} to the front of {bufnr}'s own b:himalaya_account_picker_queue
" (a no-op if it is not queued at all -- already cached, or already
" running) and drains the queue, so an account the user just asked to
" expand jumps ahead of the rest of the initial badge batch instead of
" waiting its turn behind them. Never starts more than
" goda_himalaya#max_concurrent_requests() at once itself -- it only
" reorders the queue, same as every other entry in it.
function! s:prioritize(bufnr, account) abort
  let queue = getbufvar(a:bufnr, 'himalaya_account_picker_queue', [])
  let idx = index(queue, a:account)
  if idx > 0
    call remove(queue, idx)
    call insert(queue, a:account)
  endif
  call setbufvar(a:bufnr, 'himalaya_account_picker_queue', queue)
  call s:drain_queue(a:bufnr)
endfunction

" Toggles whether the account entry under the cursor is expanded (its
" own real mailboxes shown indented right below it). No-op if the
" cursor is not on an account entry.
function! goda_himalaya#account_picker#toggle_expand() abort
  let item = goda_himalaya#account_picker#current()
  if empty(item) || item.kind !=# 'account'
    return
  endif
  if get(b:himalaya_account_picker_expanded, item.name, v:false)
    call goda_himalaya#account_picker#collapse()
  else
    call goda_himalaya#account_picker#expand()
  endif
endfunction

" Expands the account entry under the cursor (a no-op, not an error, if
" it already is). No-op if the cursor is not on an account entry.
" Already cached (the common case: every registered account is queued
" for its own badge fetch from the moment the account picker opens, see
" s:kick_off_badge_fetches()), its real mailboxes show immediately;
" still queued/in flight, s:prioritize() below just moves it ahead of
" the rest of that same batch (never past
" goda_himalaya#max_concurrent_requests() itself) and s:rebuild_preserving_cursor()
" fills them in once it lands.
function! goda_himalaya#account_picker#expand() abort
  let item = goda_himalaya#account_picker#current()
  if empty(item) || item.kind !=# 'account'
    return
  endif
  let b:himalaya_account_picker_expanded[item.name] = v:true
  call s:prioritize(bufnr('%'), item.name)
  call s:rebuild()
  call s:go_to_entry(item.name, 'account')
endfunction

" Collapses the account entry under the cursor. No-op if the cursor is
" not on an account entry.
function! goda_himalaya#account_picker#collapse() abort
  let item = goda_himalaya#account_picker#current()
  if empty(item) || item.kind !=# 'account'
    return
  endif
  if has_key(b:himalaya_account_picker_expanded, item.name)
    call remove(b:himalaya_account_picker_expanded, item.name)
  endif
  call s:rebuild()
  call s:go_to_entry(item.name, 'account')
endfunction

" Moves the cursor onto {account}'s own real-mailbox child named
" {mailbox} (case-insensitive) if {account} is both expanded and
" already has it among b:himalaya_account_picker_items right now. False
" otherwise -- {account} not expanded at all, no such child, or
" (see goda_himalaya#account_picker#jump_to_child()'s own comment) {account}'s
" own mailbox fetch simply has not landed yet, so there is nothing
" to find there yet either.
function! s:try_jump_to_child(account, mailbox) abort
  let entry_idx = s:find_index({i -> i.kind ==# 'account' && i.name ==# a:account})
  if entry_idx ==# -1
    return v:false
  endif
  for idx in range(entry_idx + 1, len(b:himalaya_account_picker_items) - 1)
    let it = b:himalaya_account_picker_items[idx]
    if it.depth <=# 0
      break
    endif
    if it.kind ==# 'realmailbox' && tolower(it.name) ==# tolower(a:mailbox)
      call goda_himalaya#popup#goto(idx)
      return v:true
    endif
  endfor
  return v:false
endfunction

" Moves the cursor onto the account entry under the cursor's (or, if
" the cursor is already on one of its children, that entry's) own
" real mailbox named {mailbox} (case-insensitive), among those
" immediately following it -- it must already be expanded (see
" goda_himalaya#account_picker#expand()). If that account's own mailbox fetch
" has not landed yet (goda_himalaya#account_picker#render() queues every
" registered account's own fetch, but goda_himalaya#max_concurrent_requests()
" caps how many run at once, so an account can still be waiting its
" turn when this runs -- e.g. right after expand(), or
" goda_himalaya#account_picker#render()'s own default_mailbox handling, both of
" which call this immediately, with no wait of their own), there is
" nothing to find YET: remembers {account}/{mailbox} instead
" (b:himalaya_account_picker_pending_jump), and goda_himalaya#account_picker#_mailboxes_loaded()
" finishes the jump once that account's own fetch actually lands. No-op
" if there is no account to resolve from the cursor at all.
function! goda_himalaya#account_picker#jump_to_child(mailbox) abort
  let item = goda_himalaya#account_picker#current()
  let account = !empty(item) && item.kind ==# 'account' ? item.name
        \ : !empty(item) && item.kind ==# 'realmailbox' ? s:parent_account_name_at_cursor()
        \ : ''
  if empty(account)
    return
  endif
  if s:try_jump_to_child(account, a:mailbox)
    return
  endif
  let b:himalaya_account_picker_pending_jump = #{account: account, mailbox: a:mailbox}
endfunction

" The cursor's own parent account entry's name, walking back from its
" own index while depth stays > 0.
function! s:parent_account_name_at_cursor() abort
  for idx in range(goda_himalaya#popup#index(), 0, -1)
    let it = b:himalaya_account_picker_items[idx]
    if it.depth <=# 0
      return it.kind ==# 'account' ? it.name : ''
    endif
  endfor
  return ''
endfunction

function! s:go_to_entry(name, kind) abort
  let idx = s:find_index({i -> i.kind ==# a:kind && i.name ==# a:name})
  if idx >= 0
    call goda_himalaya#popup#goto(idx)
  endif
endfunction

" Positions the cursor per goda_himalaya#config()'s own default_mailbox (see
" the file header): 2 elements [{account}, {mailbox}] expand {account}
" first and move onto that child; 1 element [{name}] just moves onto
" that custom_mailbox entry. No-op (the cursor lands on the first item,
" line 2 -- line 1 is the title, see autoload/goda_himalaya/popup.vim) if
" none is configured, or it names something no longer there.
function! s:go_to_default() abort
  let default = goda_himalaya#default_mailbox()
  " Set upfront rather than only on the "nothing configured" path: the
  " cursor otherwise simply stays wherever s:rebuild()'s own %delete +
  " append + $delete left it (its last line, not line 1/2) if {default}
  " names something no longer there either, same as nothing being
  " configured at all is documented to leave it.
  call goda_himalaya#popup#goto(0)
  if empty(default)
    return
  endif
  if len(default) >= 2
    let account = default[0]
    call s:go_to_entry(account, 'account')
    if !get(b:himalaya_account_picker_expanded, account, v:false)
      let b:himalaya_account_picker_expanded[account] = v:true
      call s:rebuild()
      call s:go_to_entry(account, 'account')
    endif
    call goda_himalaya#account_picker#jump_to_child(default[1])
    return
  endif
  call s:go_to_entry(default[0], 'custom')
endfunction

" The 0-based index of the first b:himalaya_account_picker_items entry {pred}
" (a func(item) -> bool) matches, or -1 if none does.
function! s:find_index(pred) abort
  for i in range(len(b:himalaya_account_picker_items))
    if a:pred(b:himalaya_account_picker_items[i])
      return i
    endif
  endfor
  return -1
endfunction

" The item under the cursor, or {} if none (see the file header for its
" shape).
function! goda_himalaya#account_picker#current() abort
  if &filetype !=# 'goda-himalaya-account-picker' || !exists('b:himalaya_account_picker_items')
    return {}
  endif
  return goda_himalaya#popup#item(b:himalaya_account_picker_items)
endfunction

" Acts on the item under the cursor: a real-mailbox child opens that
" (account, mailbox) pair directly (see goda_himalaya#account_picker#open_mailbox());
" an account or custom_mailbox entry runs its own {default_action} if
" it has one (see goda_himalaya#accounts_registry()/
" goda_himalaya#custom_mailbox_registry()), or else expands it (an account
" entry) or opens its merged view (a custom_mailbox entry, see
" goda_himalaya#account_picker#open_entry()).
function! goda_himalaya#account_picker#select() abort
  let item = goda_himalaya#account_picker#current()
  if empty(item)
    return
  endif
  if item.kind ==# 'realmailbox'
    call goda_himalaya#account_picker#open_mailbox(item.account, item.name)
    return
  endif
  if item.kind ==# 'account'
    let spec = goda_himalaya#account_spec(item.name)
    if has_key(spec, 'default_action')
      call spec.default_action()
    else
      call goda_himalaya#account_picker#expand()
    endif
    return
  endif
  let spec = goda_himalaya#custom_mailbox_spec(item.name)
  if has_key(spec, 'default_action')
    call spec.default_action()
  else
    call goda_himalaya#account_picker#open_entry(item.name)
  endif
endfunction

" Closes the account picker window, returns to its own anchor window (see the
" file header), and opens custom_mailbox entry {name}'s own merged view
" there (see goda-himalaya-mailbox).
function! goda_himalaya#account_picker#open_entry(name) abort
  let name = a:name
  call s:open_and_close('goda-himalaya-mailbox' . "\x01" . name, {-> goda_himalaya#mailbox#open(name)})
endfunction

" Closes the account picker window, returns to its own anchor window, and
" opens {account}/{mailbox} there directly (see goda-himalaya-envelope).
function! goda_himalaya#account_picker#open_mailbox(account, mailbox) abort
  let account = a:account
  let mailbox = a:mailbox
  call s:open_and_close('goda-himalaya-envelope' . "\x01" . account . "\x01" . mailbox,
        \ {-> goda_himalaya#envelope#open(account, mailbox)})
endfunction

" Closes the account picker window, returns to the anchor window, and calls
" {opener} (a func() with no arguments) there. First drops whatever is
" staged (see goda-himalaya-envelope/goda-himalaya-mailbox's own b:himalaya_staged)
" in whichever goda-himalaya-envelope/goda-himalaya-mailbox buffer the anchor
" window currently shows, before {opener} replaces it with the one just
" selected here -- UNLESS {target_key} (s:anchor_key()'s own shape)
" already matches what the anchor is currently showing: re-selecting
" the very same mailbox nothing is actually about to change for, and
" dropping its own staging just because the account picker happened to be
" used to pick it again would not match "switching to a different
" mailbox" at all. No-op entirely (the anchor's own buffer untouched)
" if the anchor window itself is no longer there by the time this
" runs -- rather than acting against whatever window happened to
" become current after close() instead, which win_gotoid() failing
" would otherwise silently fall through to.
function! s:open_and_close(target_key, opener) abort
  let anchor = exists('w:himalaya_account_picker_anchor') ? w:himalaya_account_picker_anchor : win_getid()
  close
  if win_gotoid(anchor) ==# 0
    echomsg 'himalaya: the window this account picker was opened from is gone'
    return
  endif
  if s:anchor_key() !=# a:target_key
    call s:clear_staged_in_anchor()
    " a:opener() is about to swap this window's own buffer out from
    " under it (:edit, not :bwipeout -- the old one just goes hidden,
    " never wiped), so neither ftplugin/goda-himalaya-envelope.vim's nor
    " autoload/goda_himalaya/mailbox.vim's own BufWipeout/BufDelete autocmd
    " fires here at all. Without this, a preview or search attached to
    " the OLD buffer (that state lives on the list buffer itself, see
    " preview.vim's/search.vim's own doc comments) would keep showing
    " stale content tied to a buffer no longer displayed anywhere, and
    " the NEW buffer's own fresh, empty b: state would then let
    " "p"/"g/" open a SECOND one right alongside it.
    call goda_himalaya#preview#close_for(bufnr('%'))
    call goda_himalaya#search#close_for(bufnr('%'))
  endif
  call a:opener()
endfunction

" The anchor window's own current goda-himalaya-envelope/goda-himalaya-mailbox
" identity, in the same shape goda_himalaya#account_picker#open_entry()/
" open_mailbox() build {target_key} in -- '' if it is showing neither.
function! s:anchor_key() abort
  if &filetype ==# 'goda-himalaya-mailbox'
    return 'goda-himalaya-mailbox' . "\x01" . get(b:, 'himalaya_mailbox_name', '')
  elseif &filetype ==# 'goda-himalaya-envelope'
    return 'goda-himalaya-envelope' . "\x01" . get(b:, 'himalaya_account', '') . "\x01" . get(b:, 'himalaya_mailbox', '')
  endif
  return ''
endfunction

function! s:clear_staged_in_anchor() abort
  if &filetype ==# 'goda-himalaya-envelope'
    call goda_himalaya#envelope#clear_staged()
  elseif &filetype ==# 'goda-himalaya-mailbox'
    call goda_himalaya#mailbox#clear_staged()
  endif
endfunction
