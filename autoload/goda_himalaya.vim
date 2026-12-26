" goda-himalaya.vim - a himalaya CLI frontend for Vim/Neovim, on goda.vim.
"
" Unlike goda-term.vim/goda-cmp.vim, this plugin has no separate "ecosystem
" vs. configuration" split: main.go lives in this very repository, so the
" binary is built from this repository's own directory, not from a
" dotfiles-side configuration directory.
"
" This file defines no keymaps. It only registers the plugin and exposes
" plain functions; bind them to whatever keys you like in your own config.

" The version of this Vim script that the binary goes with (ScriptVersion of
" its Go side): goda.vim refuses a binary of another one, and says to build
" it again. Bumped with it when they no longer work together.
let s:version = #{version: 5, module: 'github.com/yoshphys/goda-himalaya.vim'}

" This file's own directory, two levels up from
" autoload/goda_himalaya.vim: the repository root, where go.mod and
" main.go live.
let s:repo_root = fnamemodify(resolve(expand('<sfile>:p')), ':h:h')

" goda_himalaya#config()'s own state, the common "a single setup()-style call
" in the user's own config" shape plugins usually offer, instead of a
" growing set of separate g: variables. Deliberately holds no keymaps
" and no window-management policy: those stay in the user's own config,
" same as every other part of this plugin (see goda-himalaya-account-picker for
" the window side of that).
let s:config = #{
      \ default_list: {},
      \ accounts: [],
      \ bundles: [],
      \ auto_index_max_ids: 20,
      \ index_dir: '',
      \ max_concurrent_requests: 1,
      \ sender_width: 24,
      \ account_width: 12,
      \ header: exists('+winbar') ? 'winbar' : 'buffer',
      \ preview_split: 'below',
      \ preview_mark_seen: v:false,
      \ envelope_prefetch_margin: 5,
      \ bundle_load_more_lines: 5,
      \ fetch_new_mail_max_pages: 10,
      \ auto_fetch_interval: 0,
      \ read_prefetch_radius: 3,
      \ call_timeout: 30,
      \ }

" (Re-)configures this plugin. {opts} is merged into whatever was set
" before (a key {opts} omits keeps its previous value, so a second call
" can change just one thing; passing "accounts"/"bundles" again
" replaces that WHOLE list, same as any other key here -- there is no
" per-entry merging):
"   accounts          goda_himalaya#accounts_registry()'s own shape: a list
"                      of {name, display_name, default_action,
"                      auto_index, page_size, call_timeout}, {name} the
"                      account's own name (as
"                      goda_himalaya#accounts() itself names it) -- there is
"                      no further indirection, registering one just
"                      makes it show up in the account picker (see
"                      goda-himalaya-account-picker, in this list's own order) and
"                      lets default_list/open_default() name it.
"                      goda_himalaya#account_spec({name}) looks one up by its
"                      own name afterward.
"                      {display_name} (default: {name} itself) is
"                      shown in the account picker in its place. NOTE: a
"                      {default_action} runs from
"                      goda_himalaya#account_picker#select() and from
"                      nothing else, which <CR> is bound to by default
"                      (see goda-himalaya-picker).
"                      {default_action}
"                      is what the account picker runs on selecting it (see
"                      goda-himalaya-account-picker); omitted, selecting it simply
"                      expands it (there being no "merged view" open an
"                      account by itself could fall back to the way a
"                      bundle does). {auto_index} (default
"                      false) keeps this account's full-text index
"                      (goda_himalaya#fulltext_index(), goda-himalaya-bundle's gI)
"                      maintained on its own: every one of its real
"                      mailboxes is indexed in the background, starting
"                      the first time goda-himalaya is used (not when
"                      Vim starts), and goda_himalaya#move()/goda_himalaya#delete()
"                      additionally follow a move/delete of up to
"                      auto_index_max_ids (below) message(s) into the
"                      index right away, skipping (with a warning,
"                      rather than silently falling behind) a larger
"                      one -- a single bulk operation should not by
"                      itself start that many synchronous himalaya reads
"                      in the background. {page_size} (default 0:
"                      himalaya's own configured default) is how many
"                      envelopes a single page of this account's own
"                      envelope-list buffer holds (goda_himalaya#list()/
"                      list_more()/search_async()/fuzzy_search() apply it
"                      automatically; see goda_himalaya#account_page_size()).
"                      A bundle source against this account also
"                      uses it, but only as that one source's own fetch
"                      granularity -- see a bundle's own page_size
"                      below for what actually ends up displayed.
"                      {call_timeout} (default: the call_timeout option
"                      below) is that option for this account alone:
"                      how many seconds each himalaya process run for a
"                      bundle source of this account may take. Raise it
"                      for an account whose server is slow but does
"                      answer (see goda_himalaya#account_call_timeout()).
"   bundles     goda_himalaya#bundle_registry()'s own shape: a
"                      list of {name, display_name, sources, pages,
"                      default_action, page_size} (see autoload/goda_himalaya/
"                      mailbox.vim for {sources}/{pages}/{page_size}).
"                      {display_name} as above. {default_action} is what the account picker
"                      runs on selecting it; omitted, selecting it opens
"                      its own merged view (goda_himalaya#bundle#open()).
"                      [] (the default) is "no bundles
"                      registered". goda_himalaya#bundle_spec({name})
"                      looks one up by its own name afterward. Shown in
"                      the account picker entirely before every "accounts"
"                      entry, in this list's own order (see
"                      goda-himalaya-account-picker).
"   default_list      What a list view shows first: either a mailbox,
"                     #{account: {account}, mailbox: {mailbox}} --
"                     {account} an entry of "accounts" above, by its
"                     own name, and {mailbox} one of its mailboxes,
"                     matched case-insensitively against
"                     goda_himalaya#mailboxes() the same way the account
"                     picker's own jump_to_child() does -- or a bundle,
"                     #{bundle: {name}}, an entry of "bundles" above.
"                     goda_himalaya#open_default() opens it directly
"                     (bypassing the account picker), and the account
"                     picker itself starts the cursor there too
"                     (expanding {account} first, for a mailbox). {}
"                     (the default) leaves goda_himalaya#open_default() a
"                     no-op and the account picker with no particular
"                     starting line. Any other shape is warned about and
"                     ignored.
"   auto_index_max_ids (default 20) How many ids goda_himalaya#move()/
"                     goda_himalaya#delete() will still follow into the
"                     full-text index for an auto_index account before
"                     skipping that follow-up and warning instead; see
"                     auto_index above.
"   index_dir         Where the full-text index itself is stored (a
"                     subdirectory per account, below it); '' (the
"                     default) uses this plugin's own cache directory
"                     (s:cache_dir(); since v0.2.0 the binary no longer
"                     lives there, see s:cache_dir()), not whatever the Go side's own
"                     os.UserCacheDir() would otherwise pick -- the two
"                     can disagree (e.g. on macOS, Neovim's own
"                     stdpath('cache') is XDG-style, Go's own
"                     os.UserCacheDir() is not). Sent to the Go side
"                     synchronously, every call, before anything else
"                     this call might schedule could touch the index --
"                     set it before auto_index (above) or
"                     goda_himalaya#fulltext_index() ever run: an
"                     account's index already open keeps its directory
"                     until it is next closed (after a few seconds
"                     unused).
"   max_concurrent_requests (default 1) At most how many of this
"                     plugin's own batched background fetches ever run
"                     at once (goda_himalaya#max_concurrent_requests()):
"                     goda-himalaya-account-picker's own per-account mailbox fetch
"                     for its unread badges, queued and drained at this
"                     limit as accounts grow; a bundle's own
"                     sources (goda_himalaya#bundle_more(), see
"                     goda-himalaya-bundle), fetched this concurrently on the
"                     Go side. The default keeps this plugin's previous
"                     always-synchronous, one-at-a-time feel;
"                     raise it (e.g. 4) once the backend/network can
"                     actually take advantage of several requests at
"                     once.
"   sender_width      (default 24) How many display cells goda-himalaya-
"                     envelope's and goda-himalaya-bundle's own sender
"                     column is padded/truncated to (see
"                     goda_himalaya#sender_width()) -- both read the same
"                     setting, there being no reason the two would want
"                     a different one.
"   account_width     (default 12) How many display cells goda-himalaya-
"                     mailbox's own account column (the one naming
"                     which account/mailbox a row in its merged view
"                     actually came from) is padded/truncated to (see
"                     goda_himalaya#account_width()). goda-himalaya-envelope has
"                     no such column (every row there is already known
"                     to be the same one mailbox), so this does not
"                     apply there.
"   header            (default "winbar" on Neovim, "buffer" on Vim) Where
"                     every buffer's header is drawn: "winbar", "buffer"
"                     or "none" (see autoload/goda_himalaya/header.vim).
"                     Read once, when the first header is drawn: set it
"                     before opening any of this plugin's buffers.
"   preview_split     (default "below") Which side of a list window a
"                     fresh preview opens on: "below", "above", "left"
"                     or "right" (see autoload/goda_himalaya/preview.vim).
"   preview_mark_seen (default false) Whether previewing an unseen
"                     message marks it seen, the way opening it in a
"                     read buffer does. Only the row the cursor settles
"                     on is marked: the preview waits for the cursor to
"                     stop before fetching.
"   envelope_prefetch_margin (default 5) How close (in lines) to the end
"                     of an envelope list the cursor gets before its next
"                     page is fetched.
"   bundle_load_more_lines (default 5) The same, for a bundle's merged
"                     view.
"   fetch_new_mail_max_pages (default 10) How many pages fetching new
"                     mail looks through for the list's first row before
"                     giving up and refreshing the whole list instead.
"   auto_fetch_interval (default 0) Seconds between automatic fetches of
"                     new mail for every envelope/bundle list shown in the
"                     current tab page (see autoload/goda_himalaya/auto.vim);
"                     0 turns them off, and anything else below 60 is
"                     taken as 60.
"   read_prefetch_radius (default 3) How many envelopes on each side of
"                     the cursor have their message read ahead in the
"                     background; new mail's newest 2 * this + 1 are
"                     read ahead as it arrives.
"   call_timeout      (default 30) How many seconds each himalaya process
"                     run for one source of a bundle may take -- a page,
"                     a search, a listing of its mailboxes, and each read
"                     of a message that has no date to find it one --
"                     before the source is given up on for that fetch
"                     ("no answer within 30s") and the others' rows are
"                     shown without it. A whole number of 1 or more; an
"                     accounts entry's own call_timeout replaces it for
"                     that account. It bounds each process, not the
"                     fetch: an automatic fetch as a whole still ends
"                     after goda_himalaya#auto#timeout() seconds, so a
"                     value near or over that has the whole fetch fail
"                     first, rows of the other sources included.
" Unknown keys, and a header value that is none of the three, are warned
" about and ignored. So is a call_timeout that is not a whole number of 1
" or more; an accounts entry with such a call_timeout is warned about and
" kept, that key of it counting as not given.
" s:config.index_dir, resolved to an absolute path (the Go side's own
" fulltext.Store refuses a relative one outright -- see its own doc
" comment -- rather than risk resolving against whatever its process'
" own current directory happens to be).
function! s:fulltext_index_dir() abort
  return empty(s:config.index_dir) ? s:cache_dir() . '/fulltext' : expand(s:config.index_dir, 1)
endfunction

" Only sent while the binary is already running (goda#is_running(),
" never starting it just to check): s:start() already resends this
" itself right after the binary actually comes up, so skipping it
" here when it is not running YET costs nothing -- but NOT skipping
" it would otherwise make calling this from the user's own vimrc, on
" its own, start the binary (building it on first use) and warm every
" account's inbox (newPlugin's own warmInboxes) on every single Vim
" startup, logging into every configured IMAP account whether this
" session ever actually opens mail or not.
function! goda_himalaya#config(opts) abort
  let opts = copy(a:opts)
  for key in keys(opts)
    if !has_key(s:config, key)
      call s:warn(printf('goda_himalaya#config(): unknown key %s, ignored', string(key)))
      call remove(opts, key)
    endif
  endfor
  if has_key(opts, 'default_list') && !s:valid_default_list(opts.default_list)
    call s:warn(printf('goda_himalaya#config(): default_list must be #{account: ..., mailbox: ...}'
          \ . ' or #{bundle: ...}, not %s; ignored', string(opts.default_list)))
    call remove(opts, 'default_list')
  endif
  if has_key(opts, 'auto_fetch_interval')
        \ && (type(opts.auto_fetch_interval) != v:t_number || opts.auto_fetch_interval < 0)
    call s:warn(printf('goda_himalaya#config(): auto_fetch_interval must be a number of seconds'
          \ . ' (0 to turn it off), not %s; ignored', string(opts.auto_fetch_interval)))
    call remove(opts, 'auto_fetch_interval')
  endif
  if has_key(opts, 'call_timeout') && !s:valid_call_timeout(opts.call_timeout)
    call s:warn(printf('goda_himalaya#config(): call_timeout must be a whole number of seconds,'
          \ . ' 1 or more, not %s; ignored', string(opts.call_timeout)))
    call remove(opts, 'call_timeout')
  endif
  if has_key(opts, 'accounts') && type(opts.accounts) == v:t_list
    for spec in opts.accounts
      if type(spec) == v:t_dict && has_key(spec, 'call_timeout')
            \ && !s:valid_call_timeout(spec.call_timeout)
        call s:warn(printf('goda_himalaya#config(): call_timeout of account %s must be a whole'
              \ . ' number of seconds, 1 or more, not %s; the call_timeout option is used instead',
              \ string(get(spec, 'name', '')), string(spec.call_timeout)))
      endif
    endfor
  endif
  if has_key(opts, 'header')
    if index(['winbar', 'buffer', 'none'], opts.header) < 0
      call s:warn(printf('goda_himalaya#config(): header must be "winbar", "buffer" or "none", not %s; ignored',
            \ string(opts.header)))
      call remove(opts, 'header')
    elseif goda_himalaya#header#fixed() && opts.header !=# goda_himalaya#header#mode()
      call s:warn('goda_himalaya#config(): header takes effect from the next start of Vim')
    endif
  endif
  call extend(s:config, opts)
  " auto_index starts with the binary (s:start()), the first time
  " goda-himalaya is used, not here: rc files call this as Vim starts,
  " and indexing then would cost Vim's start for mail not yet asked for.
  " Already running, the accounts may have changed: start it again.
  if exists('*goda#is_running') && goda#is_running('himalaya')
    call s:request_ok('fulltextIndexDir', s:fulltext_index_dir())
    call timer_start(0, {-> s:start_auto_index()})
  endif
  call goda_himalaya#auto#ensure()
endfunction

" One goda_himalaya#fulltext_index() pass per real mailbox of every account
" whose own accounts_registry() entry has auto_index true (see
" goda_himalaya#config()), picking up where the last pass left off
" (goda_himalaya#fulltext_index() itself skips what is already indexed)
" rather than starting over every time this runs. Runs when the binary
" starts (s:start()), so the first time goda-himalaya is used rather than
" when Vim starts, and again when goda_himalaya#config() is called with
" it running. Each account's mailboxes are listed in the background
" (goda_himalaya#mailboxes_async()), so nothing here waits on himalaya.
" Does nothing when the binary is not running: it runs from a timer, by
" which time the binary may have stopped or crashed, and asking it
" anything then would start it again (and with it, this).
function! s:start_auto_index() abort
  if !exists('*goda#is_running') || !goda#is_running('himalaya')
    return
  endif
  for spec in goda_himalaya#accounts_registry()
    if get(spec, 'auto_index', v:false)
      call goda_himalaya#mailboxes_async('goda_himalaya#_auto_index_listed',
            \ spec.name, spec.name)
    endif
  endfor
endfunction

" goda_himalaya#mailboxes_async()'s callback for s:start_auto_index():
" starts a pass for every mailbox of {account} listed in {result}. A
" listing that failed starts nothing; the binary's next start, or the next
" goda_himalaya#config() with it running, tries again.
function! goda_himalaya#_auto_index_listed(account, result) abort
  if !empty(get(a:result, 'error', ''))
    return
  endif
  let mailboxes = get(a:result, 'mailboxes', [])
  if type(mailboxes) != v:t_list
    return
  endif
  call s:remember_roles(a:account, mailboxes)
  for m in mailboxes
    call goda_himalaya#fulltext_index(a:account, m.name)
  endfor
endfunction

" Whether account's own accounts_registry() entry has auto_index true
" (see goda_himalaya#config()); false for an account not registered at all.
function! s:auto_index_enabled(account) abort
  return get(goda_himalaya#account_spec(a:account), 'auto_index', v:false)
endfunction

" goda_himalaya#move()/goda_himalaya#delete()'s own follow-up into the full-text
" index, {verb} 'moved'/'deleted' only for the warning message. Silently
" does nothing when account's auto_index is off; past
" goda_himalaya#config()'s own auto_index_max_ids ids, warns and does nothing
" rather than starting that many synchronous himalaya reads in the
" background.
function! s:follow_auto_index(account, verb, rpc, rpc_args, ids) abort
  if !s:auto_index_enabled(a:account)
    return
  endif
  let limit = s:config.auto_index_max_ids
  if len(a:ids) > limit
    echomsg printf(
          \ 'himalaya: skipped auto-index follow-up for %d %s message(s) in %s (over auto_index_max_ids = %d)',
          \ len(a:ids), a:verb, a:account, limit)
    return
  endif
  try
    call call('goda#request', ['himalaya', a:rpc] + a:rpc_args)
  catch
    call s:print_error(v:exception)
  endtry
endfunction

function! goda_himalaya#default_list() abort
  return s:config.default_list
endfunction

function! s:valid_default_list(value) abort
  if type(a:value) != v:t_dict
    return v:false
  endif
  let keys = sort(keys(a:value))
  return empty(keys) || keys ==# ['bundle'] || keys ==# ['account', 'mailbox']
endfunction

" The list goda_himalaya#config()'s own "accounts" currently holds, in
" registration order (a Vim List, unlike a Dictionary, really does
" keep the order its elements were given in -- see goda_himalaya#account_spec()
" for a by-name lookup into it).
function! goda_himalaya#accounts_registry() abort
  return s:config.accounts
endfunction

" goda_himalaya#accounts_registry()'s own entry named {name} (its own
" "name" field, not a dict key -- this list has no keys), or {} if
" there is none by that name.
" The current value of goda_himalaya#config()'s own option {name}.
function! goda_himalaya#option(name) abort
  return s:config[a:name]
endfunction

function! s:warn(message) abort
  echohl WarningMsg
  echomsg 'himalaya: ' . a:message
  echohl None
endfunction

function! goda_himalaya#account_spec(name) abort
  return s:find_by_name(s:config.accounts, a:name)
endfunction

" How account {name} is shown to the user: its registry entry's
" display_name, or {name} itself when it has none (or is not registered).
function! goda_himalaya#account_label(name) abort
  return get(goda_himalaya#account_spec(a:name), 'display_name', a:name)
endfunction

" goda_himalaya#bundle_registry()'s own analogue of
" goda_himalaya#accounts_registry()'s own doc comment above.
function! goda_himalaya#bundle_registry() abort
  return s:config.bundles
endfunction

" goda_himalaya#bundle_registry()'s own analogue of
" goda_himalaya#account_spec().
function! goda_himalaya#bundle_spec(name) abort
  return s:find_by_name(s:config.bundles, a:name)
endfunction

" goda_himalaya#config()'s own max_concurrent_requests, clamped to at least 1
" -- a queue that could never drain anything (a caller dividing its own
" work by this) would otherwise just hang.
function! goda_himalaya#max_concurrent_requests() abort
  return max([1, s:config.max_concurrent_requests])
endfunction

" Fires `User GodaHimalaya:NewMail` for list {bufnr}, into which fetching
" new mail ({auto}: the automatic fetch, see autoload/goda_himalaya/auto.vim)
" just put {envelopes}, after setting b:himalaya_new_mail and
" b:himalaya_new_mail_auto there for listeners to read (see
" goda-himalaya-events). Fired once, in the current window if it shows
" {bufnr}, else in the first window that does; not at all while none does.
function! goda_himalaya#_fire_new_mail(bufnr, envelopes, auto) abort
  call setbufvar(a:bufnr, 'himalaya_new_mail', a:envelopes)
  call setbufvar(a:bufnr, 'himalaya_new_mail_auto', a:auto ? v:true : v:false)
  " Vim (unlike Neovim) puts "No matching autocommands" in the message
  " history for an event nobody listens to.
  if !exists('#User#GodaHimalaya:NewMail')
    return
  endif
  let wins = win_findbuf(a:bufnr)
  if index(wins, win_getid()) >= 0
    doautocmd <nomodeline> User GodaHimalaya:NewMail
  elseif !empty(wins)
    call win_execute(wins[0], 'doautocmd <nomodeline> User GodaHimalaya:NewMail')
  endif
endfunction

" Scrolls the current window so that its cursor is {row} lines below the
" window's top line, as it was before a list redrew its rows from scratch
" (which leaves the top line wherever the cursor drags it): the rows
" around the cursor stay where they were on screen instead of jumping.
function! goda_himalaya#keep_screen_row(row) abort
  let view = winsaveview()
  let view.topline = max([1, line('.') - max([0, a:row])])
  call winrestview(view)
endfunction

" Scrolls the current window as far up as it goes with its cursor still
" in view, the cursor staying on its line: the list's top, new mail
" included, when the cursor's row is within the first screenful, and
" otherwise the cursor's row on the last screen line 'scrolloff' allows.
" For a list new mail has just landed in, so the arrivals are in view
" without the cursor leaving the envelope it was on.
function! goda_himalaya#show_newest() abort
  let so = &l:scrolloff
  if so < 0
    let so = &g:scrolloff
  endif
  let height = winheight(0)
  let so = min([so, (height - 1) / 2])
  let view = winsaveview()
  let view.topline = max([1, line('.') - max([0, height - 1 - so])])
  call winrestview(view)
endfunction

" goda_himalaya#config()'s own auto_fetch_interval: 0 (off), or at least
" 60 -- every automatic fetch logs into the server, and a bundle's query
" source re-runs its search each time.
function! goda_himalaya#auto_fetch_interval() abort
  let n = s:config.auto_fetch_interval
  return n <= 0 ? 0 : max([60, n])
endfunction

" goda_himalaya#config()'s own current sender_width, clamped to at least 1
" (a zero/negative width would make printf()'s own %-N.NS nonsensical).
function! goda_himalaya#sender_width() abort
  return max([1, s:config.sender_width])
endfunction

" goda_himalaya#config()'s own current account_width, same clamp as
" goda_himalaya#sender_width().
function! goda_himalaya#account_width() abort
  return max([1, s:config.account_width])
endfunction

" {account}'s own accounts_registry() page_size, or 0 (himalaya's own
" configured default) for an account not registered at all, or one
" registered with no page_size of its own. goda_himalaya#list()/
" list_more()/search_async()/fuzzy_search() apply this automatically, so
" callers need not pass it themselves; autoload/goda_himalaya/bundle.vim
" applies it per source too, as that one source's own fetch granularity
" within a bundle's own merged view (see its own file
" header) -- unrelated to that merged view's own "page_size", a
" separate, single target for the WHOLE merge, not any one source's
" own.
function! goda_himalaya#account_page_size(account) abort
  return max([0, get(goda_himalaya#account_spec(a:account), 'page_size', 0)])
endfunction

" Whether {value} can be a call_timeout, goda_himalaya#config()'s own or
" an accounts entry's: a whole number of seconds, 1 or more. There is no
" value for "no bound": a source that never answers would then hold back
" every other source of its bundle for as long as himalaya took to give
" up.
function! s:valid_call_timeout(value) abort
  return type(a:value) == v:t_number && a:value >= 1
endfunction

" How many seconds each himalaya process run for a bundle source of
" {account} may take: its accounts_registry() entry's call_timeout, or
" goda_himalaya#config()'s own call_timeout for an account not
" registered, one registered without the key, or one whose key is not a
" whole number of 1 or more. autoload/goda_himalaya/bundle.vim puts it on
" every source of a bundle when the bundle is opened, and the Go side
" applies it (see sourceBound in merge.go).
function! goda_himalaya#account_call_timeout(account) abort
  let own = get(goda_himalaya#account_spec(a:account), 'call_timeout', 0)
  return s:valid_call_timeout(own) ? own : s:config.call_timeout
endfunction

" {name}'s own real mailbox matching {mailbox} case-insensitively (as
" goda_himalaya#mailboxes({name}) itself names it), or '' if {name} has none
" by that name. Shared by goda_himalaya#open_default() and the account
" picker's own jump_to_child(), so the two always agree on which real
" mailbox a typed name resolves to.
function! goda_himalaya#resolve_mailbox(account, mailbox) abort
  for m in goda_himalaya#mailboxes(a:account)
    if tolower(m.name) ==# tolower(a:mailbox)
      return m.name
    endif
  endfor
  return ''
endfunction

" The buffer number of the one buffer named exactly {name} (as
" bufname() itself returns it), or -1 if there is none -- unlike
" bufnr({name}), which falls back to a substring match with no exact
" one (see :help bufname()), the reason goda_himalaya#envelope#/
" goda_himalaya#bundle#/goda_himalaya#read#'s own buffers (all named like
" "goda-himalaya://account/mailbox", each a substring of plenty of others)
" each need this instead of a plain bufnr() call.
function! goda_himalaya#bufnr_exact(name) abort
  for b in range(1, bufnr('$'))
    if bufexists(b) && bufname(b) ==# a:name
      return b
    endif
  endfor
  return -1
endfunction

" Highlight groups for goda_himalaya#flag_color()'s own 7 color names --
" `highlight default`, so an existing link/set from a colorscheme or
" the user's own config (loaded after this) wins; override these
" yourself to change the colors. (Re-)defined every time
" goda_himalaya#flag_color_highlight() itself runs, not just once here at
" load time -- the same reason autoload/goda_himalaya/header.vim redefines
" its own groups on ColorScheme: a colorscheme normally `hi clear`s
" everything first, which would otherwise wipe these back to nothing
" until Vim is restarted.
function! s:define_flag_highlights() abort
  highlight default GodaHimalayaFlagRed    guifg=#ff3b30 ctermfg=9
  highlight default GodaHimalayaFlagOrange guifg=#ff9500 ctermfg=208
  highlight default GodaHimalayaFlagYellow guifg=#ffcc00 ctermfg=220
  highlight default GodaHimalayaFlagGreen  guifg=#34c759 ctermfg=10
  highlight default GodaHimalayaFlagBlue   guifg=#007aff ctermfg=12
  highlight default GodaHimalayaFlagPurple guifg=#af52de ctermfg=133
  highlight default GodaHimalayaFlagGray   guifg=#8e8e93 ctermfg=8
endfunction

" Apple Mail's own colored-flag encoding: \Flagged plus three custom
" IMAP keywords, $MailFlagBit0/1/2, combined as a 3-bit number select
" one of 7 colors (RFC 9979 S3.1; confirmed against a real message:
" bit0+bit1 set, bit2 clear, shown green in Mail.app). "flag flagged"
" is added on top of the bits themselves in goda_himalaya#flag_color_query()
" below: a message can keep a stale bit after being unflagged (seen in
" the wild), which should not count as still being that color -- and
" goda_himalaya#flag_color() itself likewise returns '' outright for
" anything not currently flagged, regardless of what bits it still
" carries.
let s:flag_colors = {
      \ 'red':    [0, 0, 0],
      \ 'orange': [1, 0, 0],
      \ 'yellow': [0, 1, 0],
      \ 'green':  [1, 1, 0],
      \ 'blue':   [0, 0, 1],
      \ 'purple': [1, 0, 1],
      \ 'gray':   [0, 1, 1],
      \ }

" {flags} (an envelope's own list, e.g. goda_himalaya#list()'s own
" {flags}) own Apple Mail colored-flag name ('red'/'orange'/'yellow'/
" 'green'/'blue'/'purple'/'gray'), or '' if it is not flagged at all,
" or is flagged but its own $MailFlagBit0/1/2 (matched
" case-insensitively: himalayacli.Envelope's own doc comment only
" promises a raw custom keyword "as the backend reports it", case
" unspecified) don't resolve to one of the 7 named colors (e.g. all
" three bits set, Apple Mail's own "no color" state).
function! goda_himalaya#flag_color(flags) abort
  if index(a:flags, 'flagged') < 0
    return ''
  endif
  let lower = map(copy(a:flags), {_, f -> tolower(f)})
  let bits = [index(lower, '$mailflagbit0') >= 0 ? 1 : 0,
        \ index(lower, '$mailflagbit1') >= 0 ? 1 : 0,
        \ index(lower, '$mailflagbit2') >= 0 ? 1 : 0]
  for [color, pattern] in items(s:flag_colors)
    if bits ==# pattern
      return color
    endif
  endfor
  return ''
endfunction

" goda_himalaya#flag_color()'s own inverse: the himalaya query-language
" clause (`himalaya envelope search --help`) matching every message
" colored {color} -- for a bundle source's own {query} (see
" goda-himalaya-bundle), e.g. goda_himalaya#flag_color_query('yellow'). Throws
" if {color} is not one of the 7 names goda_himalaya#flag_color() itself
" ever returns.
function! goda_himalaya#flag_color_query(color) abort
  if !has_key(s:flag_colors, a:color)
    throw 'himalaya: no such flag color: ' . a:color
  endif
  let parts = ['flag flagged']
  for i in range(3)
    call add(parts, (s:flag_colors[a:color][i] ? '' : 'not ') . 'flag $MailFlagBit' . i)
  endfor
  return join(parts, ' and ')
endfunction

" Re-applies goda_himalaya#flag_color()'s own highlight groups to the
" current window: one window-match per flagged-and-colored envelope
" among {envelopes} (in the same order they were just rendered, 1 line
" each -- see goda_himalaya#envelope#'s/goda_himalaya#bundle#'s own
" s:render_line()), matched by exact line and virtual column 3, where
" the flagged mark ('!') always lands in both of those (not byte
" column: the leading staged mark is '»' (2 bytes) when staged, ' '
" (1 byte) otherwise, which would throw a byte-column match off by
" one depending on the row) -- so a literal '!' elsewhere on the line
" (e.g. in a subject) is never mistaken for the flagged mark.
"
" Removes only the matches this function itself added last time
" (w:himalaya_flag_match_ids), not a blanket clearmatches(): matches
" are window-local, not buffer-local, and this same window can go on
" to show something else entirely afterward (goda_himalaya#read#open()'s
" own :edit reuses the current window in place, see
" ftplugin/goda-himalaya-{envelope,mailbox}.vim's own BufWinLeave cleanup
" below) or already be carrying the user's own :match/matchadd() (a
" plugin like vim-illuminate, say) -- a blanket clearmatches() here
" would stomp either just as readily as its own stale matches from a
" previous render.
function! goda_himalaya#flag_color_highlight(envelopes) abort
  call s:define_flag_highlights()
  for id in get(w:, 'himalaya_flag_match_ids', [])
    silent! call matchdelete(id)
  endfor
  let w:himalaya_flag_match_ids = []
  for i in range(len(a:envelopes))
    let color = goda_himalaya#flag_color(a:envelopes[i].flags)
    if !empty(color)
      call add(w:himalaya_flag_match_ids, matchadd('GodaHimalayaFlag' . toupper(color[0]) . color[1:],
            \ '\%' . (i + 1 + goda_himalaya#header#lines()) . 'l\%3v!'))
    endif
  endfor
endfunction

" ftplugin/goda-himalaya-{envelope,mailbox}.vim's own BufWinLeave cleanup
" (see goda_himalaya#flag_color_highlight()'s own comment for why this
" cannot just be a blanket clearmatches() either).
function! goda_himalaya#flag_color_clear() abort
  for id in get(w:, 'himalaya_flag_match_ids', [])
    silent! call matchdelete(id)
  endfor
  let w:himalaya_flag_match_ids = []
endfunction

" Opens whichever mailbox goda_himalaya#config()'s own default_list names
" (see there), directly, bypassing the account picker. No-op (with a message)
" if none is configured, or it no longer resolves to anything real.
function! goda_himalaya#open_default() abort
  let default = goda_himalaya#default_list()
  if empty(default)
    echomsg 'himalaya: no default_list configured (see goda_himalaya#config())'
    return
  endif
  if has_key(default, 'account')
    let account = default.account
    if empty(goda_himalaya#account_spec(account))
      echomsg 'himalaya: default_list names an unregistered account: ' . account
      return
    endif
    let mailbox = goda_himalaya#resolve_mailbox(account, default.mailbox)
    if empty(mailbox)
      echomsg printf('himalaya: default_list: %s has no mailbox named %s', account, default.mailbox)
      return
    endif
    call goda_himalaya#envelope#open(account, mailbox)
    return
  endif
  let name = default.bundle
  if empty(goda_himalaya#bundle_spec(name))
    echomsg 'himalaya: default_list names an unknown bundle: ' . name
    return
  endif
  call goda_himalaya#bundle#open(name)
endfunction

" This plugin's own cache directory, {cache}/himalaya. Since v0.2.0 this is
" the full-text index's home only: goda#configured#new() names the binary
" after the prefix, so that now lives in {cache}/goda-himalaya instead. The
" index keeps this path on purpose -- moving it would orphan the bleve
" index a user has already built.
function! s:cache_dir() abort
  if has('nvim')
    let base = stdpath('cache')
  elseif !empty($XDG_CACHE_HOME)
    let base = $XDG_CACHE_HOME . '/vim'
  elseif has('win32') && !empty($LOCALAPPDATA)
    let base = $LOCALAPPDATA . '/vim'
  else
    let base = expand('~/.cache/vim', 1)
  endif
  return base . '/himalaya'
endfunction

" Checked when goda#rebuild() runs, not when the plugin is registered, so a
" g:goda_himalaya#binary set later still counts. Says so rather than
" throwing: for a user-managed binary "nothing to build" is the right
" outcome, not an error, and goda#rebuild() with no argument (the installer's
" own call) would otherwise report a failure after every plugin update.
function! s:rebuild() abort
  if exists('g:goda_himalaya#binary')
    echomsg 'goda-himalaya: g:goda_himalaya#binary is set; not building over it'
    return
  endif
  call s:goda.build()
endfunction

" This plugin on goda.vim (see :help goda-plugin-own): where its binary is,
" how it is built and how it is started. goda.vim builds the binary when
" there is none, when its sources are newer (goda#outdated(): an update of
" this plugin) or when it is of another version than this script, and
" goda#rebuild('himalaya') builds it by hand.
"
" No "prefix": the default for the name "himalaya" is already
" "goda_himalaya", so g:goda_himalaya#binary and g:goda_himalaya#config_dir
" keep their names (the binary is named after the prefix, hence
" {cache}/goda-himalaya/goda-himalaya).
" "dir": main.go lives in this very repository, so the build has no separate
" user configuration module to look for (a user who sets
" g:goda_himalaya#config_dir still gets their own module built instead).
" "status": v:false, because the Go side has no "status" handler.
" "rebuild": to keep g:goda_himalaya#binary's promise. s:register() of
" goda/configured.vim guards only "build" with that variable, never
" "rebuild" ("goda#rebuild() builds the binary of the user too, as asked"),
" and build() writes to s:binary(), which IS the user's own path when the
" variable is set -- so the default rebuild would overwrite a binary the
" user manages themselves, which is exactly what setting it asks us not to
" do. The installer of goda-pm-ext 0.2.1 makes that reachable without any
" explicit call: it runs goda#rebuild() with no argument after an update of
" any plugin, which rebuilds every plugin registered with one.
let s:goda = goda#configured#new('himalaya', extend(#{
      \ dir: s:repo_root,
      \ status: v:false,
      \ rebuild: function('s:rebuild'),
      \ }, s:version))

function! s:start() abort
  call s:goda.start()
  " The Go side's own fulltext.Store starts out with no base directory
  " at all (see its own doc comment) until told one -- goda_himalaya#
  " config() sends it, but a fresh binary can start WITHOUT that: a
  " crash, goda#stop(), or goda.vim's own auto-rebuild-on-mismatch can
  " all restart it (see goda#register()'s own build callback) without
  " config() ever running again, and the full-text index should not
  " sit unusable (or, before this, silently write into wherever this
  " process happened to start from) until it does. Safe to send here,
  " past s:goda.start() just above: s:route()'s own s:starting guard
  " (goda.vim, autoload/goda.vim) only blocks a SECOND autostart
  " attempt for a plugin not yet routed -- by now the start has
  " already registered this one as alive, so this request reaches it
  " directly rather than recursing back into starting it again
  " (confirmed by reading goda.vim's own s:route()/goda#start()).
  call s:request_ok('fulltextIndexDir', s:fulltext_index_dir())
  " Deferred: this runs inside the request that started the binary, which
  " is waiting on it.
  call timer_start(0, {-> s:start_auto_index()})
endfunction

call s:goda.register(function('s:start'))

function! s:print_error(msg) abort
  echohl ErrorMsg
  for line in split(a:msg, "\n")
    echomsg line
  endfor
  echohl None
endfunction

" Whether the most recent s:request() threw: goda.vim could not reach the
" binary, the method itself failed, the request timed out. Callers that
" cannot otherwise tell a failed request from a legitimately empty answer
" -- goda_himalaya#list() hands back [] for both -- read it through
" goda_himalaya#last_request_failed() immediately afterwards.
let s:request_failed = v:false

" Runs goda#request('himalaya', {method}, {...}) and returns whatever it
" returns, or {default} if it throws (printed via s:print_error(), never
" left to propagate) -- shared by every goda_himalaya#X() below that is
" nothing more than a thin RPC wrapper around one goda#request() call.
" Not for one whose own default depends on the error itself (e.g.
" goda_himalaya#fulltext_status()'s own {error: v:exception}), which stays a
" plain try/catch of its own instead.
function! s:request(default, method, ...) abort
  let s:request_failed = v:false
  try
    return call('goda#request', ['himalaya', a:method] + a:000)
  catch
    let s:request_failed = v:true
    call s:print_error(v:exception)
    return a:default
  endtry
endfunction

" Whether the synchronous request just made failed rather than answering
" with nothing. Only meaningful immediately after one: any further call
" resets it.
function! goda_himalaya#last_request_failed() abort
  return s:request_failed
endfunction

" s:request()'s own "fire and succeed/fail" variant, for a goda_himalaya#X()
" that reports only whether {method} itself succeeded, discarding
" whatever it actually returned (e.g. goda_himalaya#send(), where the only
" thing a caller ever needs is "did this work").
function! s:request_ok(method, ...) abort
  try
    call call('goda#request', ['himalaya', a:method] + a:000)
    return v:true
  catch
    call s:print_error(v:exception)
    return v:false
  endtry
endfunction

" s:request_ok()'s own g:goda#request_timeout-less variant
" (goda#request_wait(), goda.vim), for a method a user is actively
" waiting on the real-world result of (goda_himalaya#send()/
" save_draft(): failing a send/save after the ordinary timeout
" elapses -- while himalaya itself is still working on it -- would
" otherwise report failure for something that may still go on to
" succeed moments later, risking a confused resend). Never meant for
" anything running in the background unattended; those keep using
" s:request_ok() above, so a himalaya subprocess that is genuinely
" stuck still times out instead of hanging Vim forever.
function! s:request_wait_ok(method, ...) abort
  try
    call call('goda#request_wait', ['himalaya', a:method] + a:000)
    return v:true
  catch
    call s:print_error(v:exception)
    return v:false
  endtry
endfunction

" Callbacks of goda_himalaya#async() calls still running, by the token
" each was sent with.
let s:async_callbacks = {}
let s:async_next = 1

" Runs {method} with {args} (exactly what goda#request('himalaya',
" {method}, ...) would take) in the background, and returns at once:
" true once it is running, false (the error printed) when it could not
" even be started, in which case {Callback} is never called.
" {Callback}({result}, {error}) is called when it finishes -- {result}
" being what the method answered and {error} '' on success, or v:null and
" the error message on failure. Errors are left to {Callback} to report.
"
" This is how an operation runs without holding Vim up for as long as
" himalaya takes over it (a flag change, a move, ...): no method needs an
" asynchronous twin of its own, the Go side's "async" runs any of them.
"
" {timeout} (seconds, 0 for none) bounds how long the method may run: past
" it, the Go side kills whatever himalaya process it started and {Callback}
" gets an error saying so.
function! goda_himalaya#async(method, args, Callback, timeout = 0) abort
  let token = s:async_next
  let s:async_next += 1
  let s:async_callbacks[token] = a:Callback
  try
    call goda#request('himalaya', 'async', 'goda_himalaya#_async_done', token, a:method, a:args,
          \ a:timeout)
    return v:true
  catch
    call remove(s:async_callbacks, token)
    call s:print_error(v:exception)
    return v:false
  endtry
endfunction

" goda_himalaya#async()'s own callback, from the Go side.
function! goda_himalaya#_async_done(token, result) abort
  if !has_key(s:async_callbacks, a:token)
    return
  endif
  let Callback = remove(s:async_callbacks, a:token)
  let error = get(a:result, 'error', '')
  call Callback(empty(error) ? get(a:result, 'result', v:null) : v:null, error)
endfunction

" {list}'s own entry whose "name" field is {name} (a list of the shape
" goda_himalaya#config()'s own "accounts"/"bundles" are, which have
" no dict keys of their own to look up by instead), or {} if there is
" none -- shared by goda_himalaya#account_spec()/goda_himalaya#bundle_spec().
function! s:find_by_name(list, name) abort
  for spec in a:list
    if spec.name ==# a:name
      return spec
    endif
  endfor
  return {}
endfunction

" ---------------------------------------------------------------------------
" API

" The accounts declared in himalaya's own config.toml: a list of
" {name, default, backends}.
function! goda_himalaya#accounts() abort
  return s:request([], 'accounts')
endfunction

" The mailboxes of {account} ('' for the default account): a list of
" {id, name, role, total, unread}.
function! goda_himalaya#mailboxes(account = '') abort
  let mailboxes = s:request([], 'mailboxes', a:account)
  call s:remember_roles(a:account, mailboxes)
  return mailboxes
endfunction

" Mailbox roles by account, {account: {mailbox name: role}}, filled from
" every answer goda_himalaya#mailboxes() and
" goda_himalaya#load_mailbox_roles() get. Kept for the session: a role
" only changes when himalaya's own config.toml does.
let s:roles = {}
" Accounts whose roles goda_himalaya#load_mailbox_roles() is fetching,
" each with the callbacks waiting for them.
let s:roles_waiting = {}

function! s:remember_roles(account, mailboxes) abort
  if type(a:mailboxes) != v:t_list || empty(a:mailboxes)
    return
  endif
  let roles = {}
  for m in a:mailboxes
    let role = get(m, 'role', '')
    let roles[m.name] = type(role) == v:t_string ? tolower(role) : ''
  endfor
  let s:roles[a:account] = roles
endfunction

" {account}'s {mailbox}'s role as himalaya reports it ('inbox', 'sent',
" 'drafts', 'trash', ...; '' for none): the backend's own, or what
" mailbox.alias.* in himalaya's config.toml names. Also '' while
" {account}'s mailboxes are not known yet -- see
" goda_himalaya#load_mailbox_roles().
function! goda_himalaya#mailbox_role(account, mailbox) abort
  return get(get(s:roles, a:account, {}), a:mailbox, '')
endfunction

" Starts fetching {account}'s mailbox roles in the background unless they
" are known already, and calls {Then}() once they land. Returns true if
" they were known (then {Then} is never called), false otherwise.
" Concurrent calls for one account share one fetch. A failed fetch calls
" nothing; the next call tries again.
function! goda_himalaya#load_mailbox_roles(account, Then) abort
  if has_key(s:roles, a:account)
    return v:true
  endif
  if has_key(s:roles_waiting, a:account)
    call add(s:roles_waiting[a:account], a:Then)
    return v:false
  endif
  let s:roles_waiting[a:account] = [a:Then]
  if !goda_himalaya#mailboxes_async('goda_himalaya#_roles_loaded', a:account, a:account)
    call remove(s:roles_waiting, a:account)
  endif
  return v:false
endfunction

function! goda_himalaya#_roles_loaded(account, result) abort
  let waiting = has_key(s:roles_waiting, a:account) ? remove(s:roles_waiting, a:account) : []
  if !empty(get(a:result, 'error', ''))
    return
  endif
  call s:remember_roles(a:account, get(a:result, 'mailboxes', []))
  for F in waiting
    call F()
  endfor
endfunction

" What a list row shows in its sender column for {envelope} of
" {account}/{mailbox}: in a mailbox whose role is "sent" or "drafts"
" (goda_himalaya#mailbox_role()) -- one's own mail, sent by oneself --
" "To: " and the first recipient, with "+N" for any more; elsewhere the
" sender.
function! goda_himalaya#correspondent(account, mailbox, envelope) abort
  if index(['sent', 'drafts'], goda_himalaya#mailbox_role(a:account, a:mailbox)) < 0
    return a:envelope.sender
  endif
  let to = get(a:envelope, 'to', [])
  if type(to) != v:t_list || empty(to)
    return 'To: '
  endif
  let name = empty(get(to[0], 'name', '')) ? get(to[0], 'email', '') : to[0].name
  return 'To: ' . name . (len(to) > 1 ? printf(' +%d', len(to) - 1) : '')
endfunction

" goda_himalaya#mailboxes()'s asynchronous equivalent: starts a background
" fetch of {account}'s own mailboxes, returning immediately (true), or
" false if it could not even be started. {callback} (a function name) is
" called once it finishes -- {callback}({token}, {result}), {token}
" never interpreted here, only carried back verbatim, {result} a dict
" {mailboxes, error} (same shape as goda_himalaya#list_more()'s own
" {envelopes, error}). {callback} runs via goda.vim's own Notify
" mechanism, deferred to a timer the same way any other asynchronous
" Vim-side callback is.
"
" Unlike goda_himalaya#list_more()/search_async()/bundle_more(),
" concurrent calls for the same {account} never cancel one another (see
" mailboxesAsync, main.go): this exists for independent callers
" (goda-himalaya-account-picker's own badge fetch and its own expand(),
" the move-target picker) that may each want the same account's
" mailboxes around the same time, each getting its own answer rather than one
" cancelling the other's.
function! goda_himalaya#mailboxes_async(callback, token, account) abort
  return s:request(v:false, 'mailboxesAsync', a:callback, a:token, a:account)
endfunction

" Page {page} (1-based) of {mailbox}'s envelopes, cached on the Go side
" until invalidated by a mutating action, or fetched again regardless when
" {refresh} is true, at {account}'s own goda_himalaya#account_page_size().
" A list of {id, subject, from, to, sender, date,
" flags}: {from}/{to} lists of {name, email}, {sender} the first From's
" name (or email), {flags} a list of flag names ('seen', 'flagged', ...).
function! goda_himalaya#list(account, mailbox, page = 1, refresh = v:false) abort
  return s:request([], 'list', a:account, a:mailbox, a:page, a:refresh ? v:true : v:false,
        \ goda_himalaya#account_page_size(a:account))
endfunction

" goda_himalaya#list()'s asynchronous equivalent: starts a background fetch
" of {account}/{mailbox}'s page {page}, returning immediately (true), or
" false if it could not even be started. {callback} (a function name) is
" called once it finishes -- {callback}({token}, {result}), {token}
" never interpreted here, only carried back verbatim, {result} a dict
" {envelopes, error} ({error} non-empty on failure; an empty but
" error-less {envelopes} is a legitimate "no more pages" answer, not a
" failure). {callback} runs via goda.vim's own Notify mechanism,
" deferred to a timer the same way any other asynchronous Vim-side
" callback is.
"
" The page is the window [{page_size}*({page}-1), {page_size}*{page}).
" {page_size} is the CALLER's to choose, which is what lets an envelope list
" ask for a window overlapping the rows it already holds (see
" goda_himalaya#envelope#maybe_load_more()); omitted (0), that account's own
" goda_himalaya#account_page_size() answers, as for goda_himalaya#list().
function! goda_himalaya#list_more(callback, token, account, mailbox, page, page_size = 0) abort
  return s:request(v:false, 'listMore', a:callback, a:token, a:account, a:mailbox, a:page,
        \ a:page_size > 0 ? a:page_size : goda_himalaya#account_page_size(a:account))
endfunction

" Starts a background search of {mailbox}'s envelopes matching {query}
" (himalaya's shared query language, e.g. "subject foo and not flag
" seen"), uncached, returning immediately (true), or false if it could
" not even be started. himalaya's own search has no bound on how long
" it takes (a slow backend's own IMAP SEARCH can run minutes against a
" large mailbox), so there is no synchronous equivalent: {callback} (a
" function name) is called once it finishes -- {callback}({token},
" {result}), {token} never interpreted here, only carried back verbatim,
" {result} a dict {envelopes, error} (same shape as
" goda_himalaya#list_more()'s own). {callback} runs via goda.vim's own
" Notify mechanism, deferred to a timer, so it never runs while this
" function (or whatever called it) is still on the call stack. Run at
" {account}'s own goda_himalaya#account_page_size(), same as
" goda_himalaya#list() itself.
function! goda_himalaya#search_async(callback, token, account, mailbox, query) abort
  return s:request(v:false, 'searchAsync', a:callback, a:token, a:account, a:mailbox, a:query,
        \ goda_himalaya#account_page_size(a:account))
endfunction

" {mailbox}'s page-1 envelopes, fuzzy-matched against {query} by subject
" and sender (sahilm/fuzzy on the Go side), most relevant first. An empty
" {query} returns them in their given order. Matching reuses whatever
" goda_himalaya#list() already cached (at {account}'s own
" goda_himalaya#account_page_size(), which this passes through so the two
" agree on the cache key -- see cache.go's own cacheKey); it reshells to
" himalaya only when nothing is cached yet.
function! goda_himalaya#fuzzy_search(account, mailbox, query) abort
  return s:request([], 'fuzzySearch', a:account, a:mailbox, a:query,
        \ goda_himalaya#account_page_size(a:account))
endfunction

" Ranks {envelopes} (each already carrying its own {account}/{mailbox},
" the same shape goda_himalaya#bundle_more()'s own result.envelopes
" has) against {query} for
" the finder (see goda-himalaya-finder): first a subject/sender fuzzy match
" among them, then any other of {envelopes} whose body the full-text
" index already covers and matches. With {global} (default false), a
" third pass additionally reaches into each (account, mailbox) pair's
" whole indexed history, not merely {envelopes} itself. An empty
" {query} returns {envelopes} as given, unranked. Not normally called
" directly; goda_himalaya#finder#open() drives this as the query changes.
"
" Returns the matched list alone -- see
" goda_himalaya#match_envelopes_index_error() for whether the full-text
" index itself was actually reachable during this same call (never a
" second return value here: a caller not written to expect one, this
" plugin's own included, would otherwise silently start treating a
" two-element List as if it were two elements of the list itself).
let s:last_match_index_error = ''

function! goda_himalaya#match_envelopes(envelopes, query, global = v:false) abort
  let result = s:request(#{matches: [], indexError: ''}, 'matchEnvelopes',
        \ a:envelopes, a:query, a:global ? v:true : v:false)
  let s:last_match_index_error = get(result, 'indexError', '')
  return get(result, 'matches', [])
endfunction

" goda_himalaya#match_envelopes()'s own full-text index error from its
" most recent call, "" on success (or if the index was never consulted
" at all, e.g. an empty {query}, or every match came from subject/
" sender alone) -- the one case worth telling a caller about
" explicitly: a query that could not actually reach the full-text
" index (e.g. another process holding its lock, see
" |goda-himalaya-finder|) must not look the same as one that simply had
" no body matches. Read right after calling match_envelopes() itself;
" a later, unrelated call to it overwrites this.
function! goda_himalaya#match_envelopes_index_error() abort
  return s:last_match_index_error
endfunction

" Starts a background fetch of {sources} ([{account, mailbox, query}],
" see autoload/goda_himalaya/bundle.vim), merged and sorted newest first
" across all of them, returning immediately (true), or false if it
" could not even be started. himalaya's own merge can run as long as
" any one source's own request does (a Query'd source is an uncached
" search, with no bound on how long it takes against a slow backend),
" so this is the only way Vim ever fetches a bundle's own
" merged view: there is no synchronous equivalent.
"
" {pages} (the caller having already decided how many more than before
" for a "load more", or the same count as before for a plain reload/
" initial open) and {page_size} (default 0: the Go side's own
" defaultMailboxPageSize) together name a single target count,
" {pages}*{page_size}: the result is guaranteed to hold the TRUE
" newest that many envelopes across every one of {sources} combined,
" not merely a per-source sample of them -- a naive "top N from each
" source, unioned" can otherwise silently omit a real message that
" outranks some of what got kept, whenever one source turns out to
" have more hidden just past its own sampled page while another was
" already exhausted (see the Go side's own mergeSources() for exactly
" how this is settled, in at most two rounds -- a cheap, cached
" plain-listing sample, then, only for a source that sample did not
" already rule out, one exact, complete himalaya `after <date>` query
" against that one source alone).
"
" {callback} (a function name) is called once it finishes --
" {callback}({token}, {result}), {token} never interpreted here, only
" carried back verbatim (whatever shape {callback} itself expects, e.g.
" a request id to recognize or discard a stale answer by) -- with
" {result} a dict {envelopes, error, exhausted, failed, failedNames}:
" {failed} the index into {sources} of every source that errored, so its
" rows are missing or cut short, and {failedNames} each one's
" "{account}/{mailbox}"; {error} non-empty on
" failure, an empty (but error-less) {envelopes} a legitimate "no more
" data" answer. {exhausted} is the Go side's own mergeSources() second
" return value verbatim: true once every one of {sources} is already
" known to have nothing more past {envelopes} -- a LATER call with a
" bigger {pages} could not possibly find anything more, so
" autoload/goda_himalaya/bundle.vim uses it to skip even trying a
" load-more for a merged view already this exhausted (a small one,
" e.g. a handful of unseen messages across every account, would
" otherwise immediately start one right after open/reload, as soon as
" the cursor lands anywhere near its own short list of rows, only to
" have it come back and discover that itself one needless round trip
" later).
" {result.envelopes} is a list of dicts {id, subject, from, to, sender,
" date, flags, account, mailbox} (goda_himalaya#list()'s own shape plus
" {account}/{mailbox}, since a row here may be from any source). A
" source's {mailbox} empty resolves to that account's own inbox; a
" source's {query} empty is a plain listing (cached the same as
" goda_himalaya#list()) rather than a search, uncached -- the query language
" itself is himalaya's own, no filtering of this plugin's own on top.
" {refresh} (default false) bypasses the cache for every plain-listing
" source (a search is already always uncached). A source whose mailbox
" cannot be resolved, or whose request errors outright, is left out
" rather than failing the whole thing.
" {callback} runs via goda.vim's own Notify mechanism, deferred to a
" timer the same way any other asynchronous Vim-side callback is, so it
" never runs while this function (or whatever called it) is still on
" the call stack.
" At most goda_himalaya#max_concurrent_requests() of {sources} are ever
" fetched concurrently on the Go side -- the same knob
" goda-himalaya-account-picker's own badge fetch queue obeys, applied here too so
" a bundle merging many sources is not stuck fetching them
" one at a time by default either (the same limit also caps the second,
" verification round above, independently of the first).
" Each himalaya process run for one source may take that source's
" {call_timeout} seconds (30 when it has none or one below 1;
" autoload/goda_himalaya/bundle.vim puts its account's
" goda_himalaya#account_call_timeout() there): past that the source is
" given up on for this fetch and is in {failed}, the others unaffected.
" {timeout}: as goda_himalaya#async()'s, the callback then getting an error.
function! goda_himalaya#bundle_more(callback, token, sources, pages, refresh = v:false, page_size = 0, timeout = 0) abort
  return s:request(v:false, 'bundleMore', a:callback, a:token, a:sources, a:pages,
        \ a:refresh ? v:true : v:false, goda_himalaya#max_concurrent_requests(), a:page_size,
        \ a:timeout)
endfunction

" Starts a background fetch of whatever arrived ABOVE the rows {held} says
" the caller already has, per source, and hands {callback} only those --
" not a re-merged whole list the way goda_himalaya#bundle_more() does.
" {held} is a List PARALLEL TO {sources}: {held}[i] is source i's own held
" ids, newest first, and only the newest few are ever looked at, so there is
" no need to send them all. By index rather than by (account, mailbox),
" because two sources may share a mailbox and must not share a boundary --
" every row carries the index it came from.
" {since} is the date of the OLDEST row the caller holds, which is how far
" down a QUERY source is re-evaluated when the list is not complete: a
" query's result set is a filter that messages enter at any date, so it has
" no "above" to walk to and is re-run over the list's own range instead.
" {complete} says the caller's list holds EVERYTHING its sources have, not
" just their newest slice (b:himalaya_bundle_exhausted). Only then can a
" source with no held id be bounded -- everything it has is above a list
" that was already complete without it; against a truncated list it cannot
" be, and comes back in {unbounded}. {max_pages} bounds how far each source
" is paged looking for its boundary.
"
" The answer carries {unbounded}: every source whose boundary was not
" found within that budget -- nothing held for it yet, its newest rows all
" gone from those pages. Any entry there means
" the arrivals cannot be bounded and the caller should refresh the whole
" view rather than prepend a set that would leave a gap behind it.
"
" Shares its cancellation key with goda_himalaya#bundle_more(), so
" starting either supersedes the other.
" {timeout}: as goda_himalaya#bundle_more()'s.
function! goda_himalaya#bundle_new(callback, token, sources, held, complete, since, max_pages, timeout = 0) abort
  return s:request(v:false, 'bundleNew', a:callback, a:token, a:sources, a:held,
        \ a:complete ? v:true : v:false, a:since, a:max_pages,
        \ goda_himalaya#max_concurrent_requests(), a:timeout)
endfunction

" Starts warming the Go side's own body cache (keyed the same way,
" account/mailbox/id) for every one of {items} (a list of #{account,
" mailbox, id}) not already in it, in the background, at
" goda_himalaya#readable()'s own {mark_seen} always false. A LATER
" {mark_seen} false call for one of these (most commonly
" goda-himalaya-preview's own) then finds it already fetched; a LATER
" {mark_seen} true call (a real "open") skips re-downloading the body
" too (only the mark-seen flag itself still needs the server) -- see
" readRaw's own doc comment, Go side, for exactly how that shortcut
" works and why it is always safe. True fire-and-forget: uses
" goda#notify(), not goda#request(), since nothing here waits on or
" does anything with a response, there being nothing to show for pure
" background warming. See autoload/goda_himalaya/envelope.vim's own
" maybe_prefetch_body()/autoload/goda_himalaya/bundle.vim's own
" s:maybe_prefetch_body() for who calls this and when
" (goda_himalaya#config()'s read_prefetch_radius).
function! goda_himalaya#prefetch_read(items) abort
  try
    call goda#notify('himalaya', 'prefetchRead', a:items)
  catch
    call s:print_error(v:exception)
  endtry
endfunction

" The raw RFC 5322 bytes of message {id}. Marks it seen unless
" {mark_seen} is false.
function! goda_himalaya#read(account, mailbox, id, mark_seen = v:true) abort
  return s:request('', 'read', a:account, a:mailbox, a:id, a:mark_seen ? v:true : v:false)
endfunction

" Message {id} rendered for reading: a dict {from, to, cc, subject, date,
" body, attachments}. Unlike goda_himalaya#read()'s raw RFC 5322 bytes,
" headers are RFC 2047-decoded and the body is decoded from its own
" transfer-encoding/charset (text/plain preferred, text/html stripped to
" text otherwise); {attachments} is just filenames, not content. MIME
" structure itself (boundaries, technical headers) is left out. Marks it
" seen unless {mark_seen} is false.
function! goda_himalaya#readable(account, mailbox, id, mark_seen = v:true) abort
  return s:request({}, 'readable', a:account, a:mailbox, a:id, a:mark_seen ? v:true : v:false)
endfunction

" {msg} (as goda_himalaya#readable() returns it) laid out as plain lines: a
" header block, a blank line, then the body. {} (e.g. goda_himalaya#readable()
" itself failing) renders as a single explanatory line rather than
" erroring on a missing key. Shared by the read buffer and the finder's
" preview (see goda-himalaya-read, goda-himalaya-finder).
function! goda_himalaya#format_readable(msg) abort
  if empty(a:msg)
    return ['(failed to load this message)']
  endif
  let lines = ['From: ' . a:msg.from, 'To: ' . a:msg.to]
  if !empty(a:msg.cc)
    call add(lines, 'Cc: ' . a:msg.cc)
  endif
  call extend(lines, ['Date: ' . a:msg.date, 'Subject: ' . a:msg.subject])
  if !empty(a:msg.attachments)
    call add(lines, 'Attachments: ' . join(a:msg.attachments, ', '))
  endif
  call add(lines, '')
  call extend(lines, split(substitute(a:msg.body, "\r", '', 'g'), "\n"))
  return lines
endfunction

" Message {id}'s own text/html part, verbatim ('' when it has none, not
" an error) -- unlike goda_himalaya#readable()'s body, never stripped to
" text. Does not mark it seen unless {mark_seen} is given true: viewing
" an HTML render is not, on its own, "reading" the message the way
" opening the read buffer (goda_himalaya#open()) is.
function! goda_himalaya#html(account, mailbox, id, mark_seen = v:false) abort
  return s:request('', 'html', a:account, a:mailbox, a:id, a:mark_seen ? v:true : v:false)
endfunction

" goda_himalaya#html()'s own text/html part, written to a throwaway temp file
" and handed to the system's own browser (this plugin renders no HTML
" itself). No-op, with a message, if the message has no HTML part.
" {mark_seen} is goda_himalaya#html()'s own (default false).
function! goda_himalaya#open_in_browser(account, mailbox, id, mark_seen = v:false) abort
  let html = goda_himalaya#html(a:account, a:mailbox, a:id, a:mark_seen)
  if empty(html)
    echomsg 'himalaya: this message has no HTML part'
    return v:false
  endif
  let path = tempname() . '.html'
  call writefile(split(html, "\n", 1), path)
  call s:open_file(path)
  return v:true
endfunction

" Opens {path} in a browser: $BROWSER when it is set (outside Windows),
" else the system's own default application for it (a browser for .html),
" platform-detected: no single shell command does this everywhere. On
" macOS, `open` hands a file to whatever owns its type, never to an http
" handler, so $BROWSER is the one way to send it somewhere else, such as a
" terminal browser in a split beside Vim. Errors are not surfaced -- same
" as a stale/missing `xdg-open` elsewhere would leave the user staring at a
" shell error from inside Vim with no good way to act on it, this just
" silently leaves the temp file unopened (the path itself is still valid; a
" caller could in principle report it, but no caller of this currently
" has anything to show it in).
function! s:open_file(path) abort
  let browser = (has('win32') || has('win64')) ? '' : goda_himalaya#_browser_command(a:path, $BROWSER)
  if !empty(browser)
    " In the background, so a browser that stays in the foreground until
    " it quits does not hold Vim up with it.
    call system(browser . ' >/dev/null 2>&1 &')
  elseif has('mac')
    call system('open ' . shellescape(a:path))
  elseif has('win32') || has('win64')
    " `start` treats its first quoted argument as the new window's own
    " title, not the file to open, when one is given -- the empty ""
    " here is that title, left blank, so the real (quoted) path is
    " read as the file argument instead.
    call system('start "" ' . shellescape(a:path))
  else
    call system('xdg-open ' . shellescape(a:path))
  endif
endfunction

" The shell command {browser} -- a $BROWSER value -- gives for opening
" {path}, or '' when it names none. As in Python's webbrowser: it is a
" ':'-separated list, of which this takes the first entry (it cannot tell
" whether one worked, to go on to the next), and an entry's %s is replaced
" by the path, which is otherwise appended. Unlike Python's, an entry is a
" shell command line, so it may carry arguments.
function! goda_himalaya#_browser_command(path, browser) abort
  let entry = trim(get(filter(split(a:browser, ':'), {_, v -> v !~# '^\s*$'}), 0, ''))
  if empty(entry)
    return ''
  endif
  if entry =~# '%s'
    return substitute(entry, '%s', {-> shellescape(a:path)}, 'g')
  endif
  return entry . ' ' . shellescape(a:path)
endfunction

" Saves message {id}'s own attachments ({attachment_ids}, all of them
" when empty -- the same part ids goda_himalaya#readable()'s own
" {attachments} filenames correspond to positionally, or what
" `himalaya attachment list` reports) to {dir} (himalaya's own
" configured downloads-dir when empty). Returns how many were saved, or
" -1 on failure. A name colliding with an existing file in the
" destination is suffixed by himalaya itself rather than overwritten.
function! goda_himalaya#download_attachments(account, mailbox, id, attachment_ids = [], dir = '') abort
  " expand(): {dir} comes from a plain input() prompt (see
  " goda_himalaya#envelope#download_attachments_prompt()), which never
  " expands a leading ~/$VAR itself -- passed through raw, himalaya
  " would otherwise try to create a literal directory named "~" in its
  " own (Go process) cwd rather than the user's home.
  let dir = empty(a:dir) ? '' : expand(a:dir)
  return s:request(-1, 'downloadAttachments', a:account, a:mailbox, a:id, a:attachment_ids, dir)
endfunction

" goda_himalaya#open_in_browser()'s background counterpart: the HTML part is
" fetched without holding Vim up, then opened. {Callback}({ok}) runs once it
" has been handed to the browser ({ok} true) or there turned out to be
" nothing to open ({ok} false, with the same message as above). Returns
" false when it could not even be started, {Callback} then never called.
function! goda_himalaya#open_in_browser_async(account, mailbox, id, Callback, mark_seen = v:false) abort
  return goda_himalaya#async('html', [a:account, a:mailbox, a:id, a:mark_seen ? v:true : v:false],
        \ {html, error -> s:browser_got(html, error, a:Callback)})
endfunction

function! s:browser_got(html, error, Callback) abort
  if !empty(a:error)
    call s:print_error('himalaya: fetching the HTML part failed: ' . a:error)
    call a:Callback(v:false)
    return
  endif
  if empty(a:html)
    echomsg 'himalaya: this message has no HTML part'
    call a:Callback(v:false)
    return
  endif
  let path = tempname() . '.html'
  call writefile(split(a:html, "\n", 1), path)
  call s:open_file(path)
  call a:Callback(v:true)
endfunction

" goda_himalaya#download_attachments()'s background counterpart.
" {Callback}({n}) gets how many were saved, or -1 on failure (reported
" here). Returns false when it could not even be started, {Callback} then
" never called.
function! goda_himalaya#download_attachments_async(account, mailbox, id, attachment_ids, dir, Callback) abort
  let dir = empty(a:dir) ? '' : expand(a:dir)
  return goda_himalaya#async('downloadAttachments', [a:account, a:mailbox, a:id, a:attachment_ids, dir],
        \ {n, error -> s:download_got(n, error, a:Callback)})
endfunction

function! s:download_got(n, error, Callback) abort
  if !empty(a:error)
    call s:print_error('himalaya: downloading attachments failed: ' . a:error)
    call a:Callback(-1)
    return
  endif
  call a:Callback(a:n is v:null ? 0 : a:n)
endfunction

" Opens a read buffer for message {id} and marks it seen. The common
" "open an envelope" entry point, shared by the envelope-list buffer and
" any picker action. {origin} (optional), when given, is
" {bufnr, idx}: the goda-himalaya-envelope/goda-himalaya-bundle buffer and
" 0-based row this was opened from, letting goda_himalaya#read#next()/prev()
" step to the neighboring envelope without going back to that list --
" see goda_himalaya#read#open()'s own doc comment.
function! goda_himalaya#open(account, mailbox, id, origin = {}) abort
  return goda_himalaya#read#open(a:account, a:mailbox, a:id, a:origin)
endfunction

" A blank draft to compose a new message: {from, to, cc, bcc, subject,
" body}, addresses as plain "Name <email>"/"email" strings.
function! goda_himalaya#compose_draft(account = '') abort
  return s:request({}, 'composeDraft', a:account)
endfunction

" A draft replying to message {id}: same shape as goda_himalaya#compose_draft(),
" the body already carrying the quoted source (posting-style "top").
function! goda_himalaya#reply_draft(account, mailbox, id) abort
  return s:request({}, 'replyDraft', a:account, a:mailbox, a:id)
endfunction

" A draft forwarding message {id}: same shape as goda_himalaya#compose_draft().
function! goda_himalaya#forward_draft(account, mailbox, id) abort
  return s:request({}, 'forwardDraft', a:account, a:mailbox, a:id)
endfunction

" {draft} (as goda_himalaya#compose_draft() and friends return it) rendered
" into compose-buffer text: a dict {lines, bodyLine}, {bodyLine} the
" 1-based line the body starts on. {} on error.
function! goda_himalaya#format_draft(draft) abort
  return s:request({}, 'formatDraft', a:draft)
endfunction

" Compose-buffer text {lines} (a list of strings, as
" goda_himalaya#format_draft() laid them out, then edited) parsed back: a dict
" {to, cc, bcc, subject, attach, body}, ready to extend into a
" goda_himalaya#send() draft once {attach}'s paths, one to a line of the
" Attach header as written, are made absolute. {} (the error reported) if {lines} is malformed, e.g. no blank
" line after the headers or an unknown header.
function! goda_himalaya#parse_draft(lines) abort
  return s:request({}, 'parseDraft', a:lines)
endfunction

" Sends {draft}: a dict {account, mode, sourceId, sourceMailbox, to, cc,
" bcc, subject, attach, body, save}, mode one of 'compose'|'reply'|'forward'
" ('sourceId'/'sourceMailbox' only matter for the latter two; 'save' may be
" left '' to keep himalaya's own message.send.save-copy config in charge).
" {attach} is a list of absolute paths of files to attach.
" {body} is sent as is: for a reply/forward it must already carry
" whatever quote of the source it should (goda_himalaya#reply_draft()'s does).
" Returns true on success. Waits as long as it takes (see
" s:request_wait_ok()'s own doc comment): a slow SMTP server timing
" this out at the ordinary g:goda#request_timeout, while the send
" itself is still actually in flight, would otherwise report failure
" for something that may still succeed moments later -- risking a
" confused resend, not merely a slow one.
function! goda_himalaya#send(draft) abort
  return s:request_wait_ok('send', a:draft)
endfunction

" Saves {draft} (same shape as goda_himalaya#send()'s own; 'save' is never
" consulted here, that field being specifically about where a copy of
" a message actually SENT goes) to the account's own Drafts mailbox,
" WITHOUT sending it. Returns true on success. Waits as long as it
" takes, same reasoning as goda_himalaya#send() above.
function! goda_himalaya#save_draft(draft) abort
  return s:request_wait_ok('saveDraft', a:draft)
endfunction

" Adds ({add} true) or removes ({add} false) {flags} (a list of
" 'seen'|'answered'|'flagged'|'draft') on {ids} in {mailbox}. Returns true
" on success.
function! goda_himalaya#flag(account, mailbox, add, flags, ids) abort
  return s:request_ok('flag', a:account, a:mailbox, a:add ? v:true : v:false, a:flags, a:ids)
endfunction

" goda_himalaya#set_flag_color()'s own add/remove flag Lists for {color}
" (one of goda_himalaya#flag_color()'s own 7 names, throwing otherwise):
" "flagged" plus each of its own 3 bits, split by whether that bit is
" set. Exposed (not just inlined into set_flag_color() below) so
" envelope.vim/mailbox.vim's own local-update mark_flags_locally() can
" apply the exact same flag change after a successful
" goda_himalaya#set_flag_color() without re-deriving s:flag_colors' own bit
" mapping themselves -- that stays private to this file either way.
function! goda_himalaya#flag_color_flags(color) abort
  if !has_key(s:flag_colors, a:color)
    throw 'himalaya: no such flag color: ' . a:color
  endif
  let bits = s:flag_colors[a:color]
  let add_flags = ['flagged']
  let remove_flags = []
  for i in range(3)
    call add(bits[i] ? add_flags : remove_flags, '$MailFlagBit' . i)
  endfor
  return [add_flags, remove_flags]
endfunction

" Sets {ids} ({account}/{mailbox}) to Apple Mail's own colored-flag
" {color} (one of goda_himalaya#flag_color()'s own 7 names, throwing
" otherwise): ensures "flagged" is set and each of its own 3 bits
" matches, via goda_himalaya#flag() -- at most 2 calls (one "add" batch, one
" "remove" batch; goda_himalaya#flag() itself only ever adds or removes,
" never both at once; none of the 7 named colors ever has an empty
" batch on either side, since all of them leave at least one bit 0 and
" "flagged" alone always belongs to the "add" side). Returns true only
" if every call actually made succeeded.
function! goda_himalaya#set_flag_color(account, mailbox, ids, color) abort
  let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
  " remove before add: this is 2 separate goda_himalaya#flag() calls (it
  " only ever adds or removes, never both at once), with no way to
  " make the pair atomic from here -- if the 2nd one fails outright,
  " the message is left with whatever the 1st one alone achieved.
  " Removing bits first means that half-done state is simply "fewer
  " bits than the target color, still flagged" (closer to red, the
  " all-bits-clear color); doing it the other way around, a failed
  " removal after a successful add could instead leave every bit set
  " at once, which is Apple Mail's own "no color" state -- the most
  " confusing of the two to land on by accident.
  let ok = v:true
  if !empty(remove_flags)
    let ok = goda_himalaya#flag(a:account, a:mailbox, v:false, remove_flags, a:ids)
  endif
  return goda_himalaya#flag(a:account, a:mailbox, v:true, add_flags, a:ids) && ok
endfunction

" Moves {ids} from {from} to {to}. Returns true on success. When
" {account}'s auto_index is on (see goda_himalaya#config()), also follows the
" move into its full-text index -- see auto_index_max_ids there for what
" happens past a certain number of {ids}.
function! goda_himalaya#move(account, from, to, ids) abort
  if !s:request_ok('move', a:account, a:from, a:to, a:ids)
    return v:false
  endif
  call s:follow_auto_index(a:account, 'moved', 'fulltextReindexMoved',
        \ [a:account, a:from, a:to, a:ids], a:ids)
  return v:true
endfunction

" goda_himalaya#move()'s non-destructive equivalent.
function! goda_himalaya#copy(account, from, to, ids) abort
  return s:request_ok('copy', a:account, a:from, a:to, a:ids)
endfunction

" Deletes {ids} in {mailbox} (moves to trash, or deletes for good when
" already there). Returns true on success. When {account}'s auto_index
" is on (see goda_himalaya#config()), also removes {ids} from its full-text
" index -- see auto_index_max_ids there for what happens past a certain
" number of {ids}.
function! goda_himalaya#delete(account, mailbox, ids) abort
  if !s:request_ok('delete', a:account, a:mailbox, a:ids)
    return v:false
  endif
  call s:follow_auto_index(a:account, 'deleted', 'fulltextRemove',
        \ [a:account, a:mailbox, a:ids], a:ids)
  return v:true
endfunction

" The background (goda_himalaya#async()) counterparts of the operations
" above. Each returns at once -- false when it could not even be started,
" {Callback} then never being called -- and calls {Callback}({ok}) when
" the operation finishes, {ok} true on success. A failure is reported
" (echoed as an error) here, so {Callback} only has to act on the
" outcome. The follow-ups the synchronous ones do (auto_index) happen
" here too, after a success.
function! s:async_ok(what, method, args, Callback) abort
  return goda_himalaya#async(a:method, a:args,
        \ {_, error -> s:async_finish(a:what, error, a:Callback)})
endfunction

function! s:async_finish(what, error, Callback) abort
  if !empty(a:error)
    call s:print_error('himalaya: ' . a:what . ' failed: ' . a:error)
  endif
  call a:Callback(empty(a:error))
endfunction

function! goda_himalaya#flag_async(account, mailbox, add, flags, ids, Callback) abort
  return s:async_ok(a:add ? 'adding a flag' : 'removing a flag', 'flag',
        \ [a:account, a:mailbox, a:add ? v:true : v:false, a:flags, a:ids], a:Callback)
endfunction

" goda_himalaya#set_flag_color()'s counterpart: the removal first, then the
" addition only once that has succeeded, for the reason that one gives.
function! goda_himalaya#set_flag_color_async(account, mailbox, ids, color, Callback) abort
  let [add_flags, remove_flags] = goda_himalaya#flag_color_flags(a:color)
  let Add = {-> goda_himalaya#flag_async(a:account, a:mailbox, v:true, add_flags, a:ids, a:Callback)}
  if empty(remove_flags)
    return Add()
  endif
  return goda_himalaya#flag_async(a:account, a:mailbox, v:false, remove_flags, a:ids,
        \ {ok -> ok ? (Add() ? 0 : a:Callback(v:false)) : a:Callback(v:false)})
endfunction

function! goda_himalaya#move_async(account, from, to, ids, Callback) abort
  return s:async_ok('moving', 'move', [a:account, a:from, a:to, a:ids],
        \ {ok -> s:after_move(ok, a:account, a:from, a:to, a:ids, a:Callback)})
endfunction

function! s:after_move(ok, account, from, to, ids, Callback) abort
  if a:ok
    call s:follow_auto_index(a:account, 'moved', 'fulltextReindexMoved',
          \ [a:account, a:from, a:to, a:ids], a:ids)
  endif
  call a:Callback(a:ok)
endfunction

function! goda_himalaya#copy_async(account, from, to, ids, Callback) abort
  return s:async_ok('copying', 'copy', [a:account, a:from, a:to, a:ids], a:Callback)
endfunction

function! goda_himalaya#delete_async(account, mailbox, ids, Callback) abort
  return s:async_ok('deleting', 'delete', [a:account, a:mailbox, a:ids],
        \ {ok -> s:after_delete(ok, a:account, a:mailbox, a:ids, a:Callback)})
endfunction

function! s:after_delete(ok, account, mailbox, ids, Callback) abort
  if a:ok
    call s:follow_auto_index(a:account, 'deleted', 'fulltextRemove',
          \ [a:account, a:mailbox, a:ids], a:ids)
  endif
  call a:Callback(a:ok)
endfunction

" goda_himalaya#send()/save_draft()'s counterparts. Nothing times them out,
" the same as the synchronous ones: they run until himalaya answers.
function! goda_himalaya#send_async(draft, Callback) abort
  return s:async_ok('sending', 'send', [a:draft], a:Callback)
endfunction

function! goda_himalaya#save_draft_async(draft, Callback) abort
  return s:async_ok('saving the draft', 'saveDraft', [a:draft], a:Callback)
endfunction

" Starts a background full-text indexing pass of {mailbox}'s message
" bodies (himalaya has no local index of its own: this one lives in the
" Go side's own cache, persists across restarts, and only ever grows).
" Returns true if a pass was started, false if one was already running
" for {mailbox} (not an error). The pass itself keeps running after this
" returns; poll goda_himalaya#fulltext_status() for its progress. With
" {retry}, messages earlier passes gave up on are tried once more.
function! goda_himalaya#fulltext_index(account, mailbox, retry = v:false) abort
  return s:request(v:false, 'fulltextIndex', a:account, a:mailbox,
        \ a:retry ? v:true : v:false)
endfunction

" Addresses of the mail the full-text index holds, for completing a
" recipient: at most {limit} whose address or name contains {query} (case
" ignored; every one for ''), best first -- those one has written to (named
" in To or Cc of a sent mailbox's mail) before the others, then the more
" often and the more recently named. A dict {contacts, complete}: each of
" {contacts} a dict {address, name, word, sentTo, seen}, {word} the text
" for a header ("Name <address>"); {complete} false while some account's
" addresses are still being read from its index. One's own addresses (in
" From of a sent mailbox) are left out.
function! goda_himalaya#contacts(query, limit = 50) abort
  return s:request(#{contacts: [], complete: v:true}, 'contacts', a:query, a:limit)
endfunction

" How much of each indexed mailbox the full-text index holds: a list of
" dicts {account, mailbox, count, done, oldest, newest} (see
" |goda_himalaya#fulltext_coverage()|), [] when nothing is indexed or the
" index cannot be read.
function! goda_himalaya#fulltext_coverage() abort
  try
    return goda#request('himalaya', 'fulltextCoverage')
  catch
    return []
  endtry
endfunction

" One line for a finder's header: how many mailboxes the full-text index
" covers and, when some of them are indexed only part way, how far back
" the least covered reaches. {coverage} as goda_himalaya#fulltext_coverage()
" returns it.
function! goda_himalaya#fulltext_coverage_summary(coverage) abort
  if empty(a:coverage)
    return 'index: none'
  endif
  let n = len(a:coverage)
  let text = printf('index: %d mailbox%s', n, n == 1 ? '' : 'es')
  let partial = filter(copy(a:coverage), '!v:val.done')
  if empty(partial)
    return text
  endif
  " The least covered: the one whose oldest indexed message is newest.
  let since = ''
  for c in partial
    if !empty(c.oldest) && c.oldest[:9] ># since
      let since = c.oldest[:9]
    endif
  endfor
  return text . printf(', %d partial', len(partial))
        \ . (empty(since) ? '' : ' (from ' . since . ')')
endfunction

" {mailbox}'s current indexing progress: a dict {indexed, running, error}.
" {indexed} is how many messages the current (or last) pass has indexed
" so far; himalaya has no cheap way to report a mailbox's total message
" count upfront, so there is no "out of N" to show alongside it. {error}
" is why the last pass stopped early, '' if it did not.
function! goda_himalaya#fulltext_status(account, mailbox) abort
  try
    return goda#request('himalaya', 'fulltextStatus', a:account, a:mailbox)
  catch
    call s:print_error(v:exception)
    return #{indexed: 0, running: v:false, error: v:exception}
  endtry
endfunction

" goda_himalaya#fulltext_index()'s own two-way result ("started" or
" "already running"), worded as a ready-to-echo message -- the exact
" phrasing a person sees when triggering this is not personal/UI
" policy (unlike WHERE a message is shown, |:echomsg| vs a popup, say),
" so it lives here rather than being re-decided by every caller; see
" autoload/goda_himalaya/envelope.vim's own
" fulltext_index()/autoload/goda_himalaya/bundle.vim's own fulltext_index()
" for the two buffer kinds that call this.
function! goda_himalaya#fulltext_index_message(account, mailbox) abort
  if goda_himalaya#fulltext_index(a:account, a:mailbox, v:true)
    return printf('himalaya: full-text indexing started for %s/%s', a:account, a:mailbox)
  endif
  return printf('himalaya: full-text indexing already running for %s/%s', a:account, a:mailbox)
endfunction

" goda_himalaya#fulltext_status()'s own {indexed, running, error},
" worded as a ready-to-echo message -- see
" goda_himalaya#fulltext_index_message()'s own doc comment for why
" this lives here rather than in each caller.
function! goda_himalaya#fulltext_status_message(account, mailbox) abort
  let st = goda_himalaya#fulltext_status(a:account, a:mailbox)
  let total = get(st, 'total', 0)
  let count = total > 0 ? printf('%d of %d message(s)', st.indexed, total)
        \ : printf('%d message(s)', st.indexed)
  let unreadable = get(st, 'unreadable', 0)
  return printf('himalaya: %s/%s: indexed %s in this run%s (%s)', a:account, a:mailbox,
        \ count, unreadable > 0 ? printf(', %d unreadable', unreadable) : '',
        \ st.running ? 'still running'
        \ : empty(st.error) ? 'idle' : 'stopped: ' . st.error)
endfunction

" {account}'s indexed messages matching {query} (bleve's own query-string
" syntax, e.g. "body:foo subject:bar"), most relevant first. A list of
" dicts {mailbox, id, subject, from, date, snippet}, {snippet} the plain
" text of the body around the match.
function! goda_himalaya#fulltext_search(account, query) abort
  return s:request([], 'fulltextSearch', a:account, a:query)
endfunction
