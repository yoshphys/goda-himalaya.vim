# goda-himalaya.vim

A [himalaya](https://github.com/pimalaya/himalaya) CLI frontend for
Vim/Neovim, built on [goda.vim](https://github.com/Shougo/goda.vim).

Status: early (pre-1.0) -- function/variable names and the RPC shape
between the Vim and Go sides may still change between releases.

## Features

- An account picker (opens on the default mailbox, listing every
  registered account and bundle together; manages no window
  of its own, only a buffer to put in one -- see `:help
  goda-himalaya-account-picker`), and a move-target picker the same way
  (`:help goda-himalaya-move`).
- An envelope-list buffer (flag/move/delete, loading more envelopes as
  the cursor nears the bottom). Loading, refreshing, searching and every
  action on messages (flag, move, delete, send, ...) run in the
  background instead of blocking Vim; the rows already shown stay usable
  until the answer lands.
- Optional automatic fetching of new mail for the lists on screen
  (`auto_fetch_interval`, see `:help goda-himalaya-config-auto_fetch_interval`),
  quiet unless it fails, with a `User GodaHimalaya:NewMail` event to hook
  a notification onto.
- A query builder for himalaya's own envelope search (`:help
  goda-himalaya-search`, a form instead of typing the raw query
  language by hand) pushing results into that same list view.
- User-defined bundles binding arbitrary (account, mailbox,
  himalaya-query) sources into one list the same way (e.g. every
  account's inbox at once; nothing of the kind predefined on its own;
  see [Mailboxes and bundles](#mailboxes-and-bundles)).
- A read buffer (showing a decoded, user-level view by default, with a
  raw-detail toggle), and a compose/reply/forward buffer whose field
  labels (`To:`, `Subject:`, ...) are virtual text, so only the values
  can be edited, with an `Attach:` field for the files to attach.
- A full-screen finder combining Go-side fuzzy matching
  (subject/sender) with a persistent background full-text index of
  message bodies in one live search (triggered manually per mailbox,
  or kept up automatically per account via `auto_index`, including
  following a move/delete into it -- see Known limitations below).
  The same index shows a message in the preview before its fetch lands,
  and completes recipients in a compose buffer (an `omnifunc`, and a
  goda-cmp source in `ext/`), those you have written to first.
- Every buffer has a header saying what it shows (e.g. `Work/INBOX`)
  and, while something runs for it, an animated status. On Neovim it is
  the window's `winbar`, so it stays at the top while the buffer
  scrolls; on Vim it is the buffer's first line
  (`:help goda-himalaya-header`, including what to do if another plugin
  already draws `winbar`; restyle it by linking `GodaHimalayaHeader`).

See `:help goda-himalaya.txt` for the full reference.

Reads the same `~/.config/himalaya/config.toml` the `himalaya` CLI itself
uses. All `himalaya` CLI invocation and JSON decoding is isolated in the
`himalayacli` package, so a future breaking change in the CLI's command
surface should only require editing that one package.

## Known limitations

- `auto_index` is experimental: setting it on any account starts an
  indexing pass over every one of its real mailboxes the first time
  goda-himalaya is used in a session (not when Vim starts: calling
  `goda_himalaya#config()` from your vimrc touches no binary or
  network on its own). The pass runs in the background, and re-scans
  every page of a mailbox from the start each time it runs rather than
  resuming from where an earlier pass left off.
- The full-text index can only be held open by one Vim process at a
  time; a second one's own searches/indexing against the same account
  wait briefly, then fail with a clear error (never a silent hang)
  until the first one closes.
- "Fetch new mail" walks a PLAIN listing from the top and stops at the
  first row it already holds, which assumes that listing is ordered by
  arrival. A plain IMAP mailbox is (so the walk is sound), a plain
  maildir one is ordered by date instead, where a message whose `Date:`
  is older than the newest row held sits below the boundary and is not
  picked up. The other backends (gmail, jmap, msgraph) have not been
  checked. A query source has no such problem -- it is re-evaluated
  over the view's own range rather than walked -- and "refresh all"
  recovers either way.
- Composing/replying/forwarding has no attachment support.
- "Open in browser" hands an HTML message to your system's default
  browser via a `file://` URL as is -- remote images and any script
  content load exactly as they would for mail opened any other way;
  only use it on mail you trust.

This plugin defines no keymaps of its own choosing, and manages no
window of its own either: it only exposes plain functions
(`goda_himalaya#accounts()`, `goda_himalaya#mailboxes()`, ...) and buffers to put
wherever you like; bind keys and wrap windows around them in your own
config (see `:help goda-himalaya-account-picker` for a worked example). The
finder's query input is no exception: `<CR>`/`<Esc>`/`<C-c>` need no
binding of your own (on Neovim, `input()`'s own built-in
confirm/cancel; on plain Vim, which has no such built-in, the finder
briefly binds them itself for the duration of the prompt instead --
either way, nothing for you to wire up), but move selection/scroll the
preview/toggle search mode are,
like everywhere else, plain `cnoremap`s onto this plugin's own
functions, scoped to the prompt's own duration via two `User` events
this plugin fires; see `:help goda-himalaya-finder`.

## Requirements

- [goda.vim](https://github.com/Shougo/goda.vim) itself, installed via
  your own plugin manager, loaded before this plugin's own config runs
  (v0.20.0 or later, matching `go.mod`'s own pin: the Vim side needs
  `goda#configured#new()` and `goda#rebuild()`, the Go side needs
  `sdk.Func*`/`sdk.Pure*`).
- Vim or Neovim recent enough for `#{...}` dict literals and lambda
  closures (developed and tested against Vim 9.1 and Neovim 0.13;
  older versions are untested, not confirmed incompatible).
- [Go](https://go.dev/) 1.27 or newer on `PATH`, only for building the
  binary (see Setup below) -- not needed afterward.
- The [`himalaya`](https://github.com/pimalaya/himalaya) CLI itself,
  v2.x (developed against v2.2.1; v1.x's own `--json` output shape is
  not compatible), installed and already configured on its own --
  `~/.config/himalaya/config.toml` set up (run bare `himalaya` once for
  its own setup wizard if you have not) -- BEFORE this plugin is asked
  to do anything: without that, the first real request fails with
  himalaya's own "No configuration found" error, not a failure from
  this plugin.

## Setup

Install this repository with your own plugin manager, same as any
other Vim plugin (a goda.vim-managed one builds its own binary itself,
with no separate step; otherwise see below). Nothing else is required
for normal use: goda.vim builds the binary itself, automatically, the
first time this plugin's own binary is actually needed (the first
function call that reaches the Go side) -- NOT merely from loading
this plugin or calling `goda_himalaya#config()` on their own, which
try and configure things but touch no binary yet.

```vim
call goda#rebuild('himalaya')
```

(re)builds the binary outright, skipping goda.vim's own
auto-build-on-first-use above. Only needed after editing this
repository's own Go source -- the running binary, if any, is stopped
first; the newly-built one starts with the next request. (goda.vim
0.20.0 or later; before v0.2.0 this plugin had its own
`goda_himalaya#build()` for it.)

The binary is built into `{cache}/goda-himalaya/goda-himalaya`
(`{cache}`: `stdpath('cache')` on Neovim; on Vim `$XDG_CACHE_HOME/vim`,
else `$LOCALAPPDATA/vim` on Windows, else `~/.cache/vim`). It
moved there in v0.2.0, from `{cache}/himalaya/himalaya`; an old one
left behind is no longer used and can be deleted. The full-text index
is unaffected and stays in `{cache}/himalaya`.

## Mailboxes and bundles

A list view shows one of two things:

- **A mailbox** -- one mailbox of one account, in himalaya's own sense
  (`INBOX`, `Sent`, ...). Every mailbox of every registered account can
  be listed; nothing needs defining per mailbox.
- **A bundle** -- a list you define that binds one or more sources,
  each an (account, mailbox, query), into one list merged by date,
  across accounts if you like. A bundle holds no messages of its own:
  every row still lives in its own mailbox, and flag/move/delete act
  there.

|                | mailbox                                | bundle                                       |
|----------------|----------------------------------------|----------------------------------------------|
| defined by     | the account (himalaya's `config.toml`) | `bundles` in `goda_himalaya#config()`        |
| rows come from | that one mailbox                       | each source, merged by date                  |
| page size      | the account's `page_size`              | the bundle's `pages * page_size`, whole list |
| account column | no                                     | yes (`account_width`)                        |
| search form    | yes                                    | no (no single mailbox to search)             |
| loading more   | `envelope_prefetch_margin`             | `bundle_load_more_lines`                     |
| filetype       | `goda-himalaya-envelope`               | `goda-himalaya-bundle`                       |
| functions      | `goda_himalaya#envelope#*`             | `goda_himalaya#bundle#*`                     |

Both show up in the account picker. `default_list` names the one to
show first: `#{account: 'work', mailbox: 'INBOX'}` or
`#{bundle: 'unified'}`. See `:help goda-himalaya-lists`.

## Configuration example

This plugin binds no keys and opens no windows on its own (see above);
the shape below is one way to wire it up (a goda.vim per-plugin hooks
file), not a requirement. The gist: only the handful of actions used
constantly get a direct key of their own; nearly everything else lives
behind one key that opens an action menu listing whatever that buffer
supports (`:help goda-himalaya-action`).

### Accounts and bundles

```vim
" goda_himalaya#account_picker#expand()/jump_to_child() let an account's own
" default_action land on one mailbox at once, instead of merely
" expanding it.
function! s:expand_and_move(mailbox) abort
  let mailbox = a:mailbox
  return {-> [goda_himalaya#account_picker#expand(), goda_himalaya#account_picker#jump_to_child(mailbox)]}
endfunction

call goda_himalaya#config(#{
      \ default_list: #{bundle: 'unified'},
      \ max_concurrent_requests: 4,
      \ accounts: [
      \   #{name: 'work', display_name: 'work', default_action: s:expand_and_move('Inbox')},
      \   #{name: 'personal', display_name: 'personal', default_action: s:expand_and_move('Inbox')},
      \ ],
      \ bundles: [
      \   #{name: 'unseen', display_name: 'Unseen', sources: [
      \     #{account: 'work', mailbox: 'Inbox', query: 'not flag seen'},
      \     #{account: 'personal', mailbox: 'Inbox', query: 'not flag seen'},
      \   ]},
      \   #{name: 'unified', display_name: 'All', sources: [
      \     #{account: 'work', mailbox: 'Inbox'},
      \     #{account: 'personal', mailbox: 'Inbox'},
      \   ]},
      \ ],
      \ })

command! Himalaya call goda_himalaya#open_default()
```

`display_name` can carry a [Nerd Font](https://www.nerdfonts.com/)
glyph too: write it in a *double*-quoted string (`"\ue7f0 work"` --
never single-quoted, which Vim never escapes at all). `\uXXXX` always
consumes up to 4 hex digits, so a 4-digit Nerd Font codepoint followed
by ordinary text is never ambiguous.

### One shared popup window

The account picker, the move-target picker, the sending-account picker, and
the action menu all render
into a buffer (`:help goda-himalaya-popup`) without ever opening a window
of their own -- `goda_himalaya#popup#open()` provides the policy (at
most one of them open at a time; opening a second kind replaces the
first, re-opening the same kind from its own anchor window closes it)
-- and since the popup takes focus on open while none of `gs`/`ga`/etc.
are bound inside it, it needs a key of its own to close (a second press
of whichever key opened it does not reach it): that is the `q` the
plugin binds in every picker, see [Pickers](#pickers) below. Which
leaves only how that window gets created up to you:

```vim
function! s:create_popup_window(anchor) abort
  if has('nvim')
    let buf = nvim_create_buf(v:false, v:true)
    call nvim_buf_set_option(buf, 'bufhidden', 'wipe')
    call nvim_open_win(buf, v:true, #{
          \   relative: 'editor', anchor: 'NE', row: 1, col: &columns,
          \   width: 40, height: &lines - 4, border: 'rounded', style: 'minimal',
          \ })
  else
    vertical topleft 30 new
  endif
endfunction

function! s:open_himalaya_popup(kind, Render) abort
  call goda_himalaya#popup#open(a:kind, function('s:create_popup_window'), a:Render)
endfunction

function! s:open_account_picker() abort
  call s:open_himalaya_popup('account-picker', {anchor -> goda_himalaya#account_picker#render(anchor)})
endfunction
```

### Keymaps

Five buffer kinds, one `FileType` autocmd each. `<CR>`/`gc`/`gr`/`gf`
(open/compose/reply/forward), `>>`/`<<` (stage/unstage), `gR` (fetch new
mail) and `<C-l>` (refresh all),
`p`/`<C-d>`/`<C-u>` (preview), `]u`/`[u`/`]r`/`[r` (jump to the next/
previous unread/read envelope), `gS` (finder) and `gs`
(account picker)/`ga` (action menu) cover what gets used constantly;
everything else that targets one item or the whole list
(move/delete/flag/download/open in browser/send/save/discard/full-text
indexing/...) lives in the action menu instead -- pure navigation
(`]u`/`[u`/`]r`/`[r`, `gS`) is deliberately left out of it (see
`goda_himalaya#envelope#actions()`'s own doc comment for why), so it
needs its own direct keys.

```vim
function! s:open_envelope_action_menu() abort
  call s:open_himalaya_popup('action',
        \ {anchor -> goda_himalaya#action#render(goda_himalaya#envelope#actions(), anchor)})
endfunction

function! s:open_bundle_action_menu() abort
  call s:open_himalaya_popup('action',
        \ {anchor -> goda_himalaya#action#render(goda_himalaya#bundle#actions(), anchor)})
endfunction

function! s:open_read_action_menu() abort
  call s:open_himalaya_popup('action',
        \ {anchor -> goda_himalaya#action#render(goda_himalaya#read#actions(), anchor)})
endfunction

function! s:open_compose_action_menu() abort
  call s:open_himalaya_popup('action',
        \ {anchor -> goda_himalaya#action#render(goda_himalaya#draft#actions(), anchor)})
endfunction

" A bundle spans several accounts, so gc there asks which one to send
" from (`:help goda-himalaya-sender`), starting on the account of the
" message under the cursor -- read here, before the picker's window takes
" the cursor away.
function! s:compose_from_bundle() abort
  let account = get(goda_himalaya#bundle#current(), 'account', '')
  call s:open_himalaya_popup('sender', {anchor -> goda_himalaya#sender#render(account,
        \ {name -> goda_himalaya#draft#compose(name)}, anchor)})
endfunction

" Scrolls the preview pane if one is open for this list, else falls
" back to a plain page down/up.
function! s:scroll_or_preview(dir) abort
  if goda_himalaya#preview#active()
    call goda_himalaya#preview#scroll(a:dir)
  else
    execute 'normal! ' . (a:dir > 0 ? "\<C-d>" : "\<C-u>")
  endif
endfunction

" Opens the search form below this envelope-list window, pushing
" results back into it.
function! s:search_envelope() abort
  let target = win_getid()
  let account = b:himalaya_account
  let mailbox = b:himalaya_mailbox
  botright 10 new
  call goda_himalaya#search#render(account, mailbox, target)
endfunction

function! s:init_envelope() abort
  nnoremap <buffer> <CR> <Cmd>call goda_himalaya#envelope#open_current()<CR>
  nnoremap <buffer> gc   <Cmd>call goda_himalaya#draft#compose(b:himalaya_account)<CR>
  nnoremap <buffer> gr   <Cmd>call goda_himalaya#envelope#reply_current()<CR>
  nnoremap <buffer> gf   <Cmd>call goda_himalaya#envelope#forward_current()<CR>
  nnoremap <buffer> >>   <Cmd>call goda_himalaya#envelope#stage_current()<CR>
  nnoremap <buffer> <<   <Cmd>call goda_himalaya#envelope#unstage_current()<CR>
  xnoremap <buffer> >>   :<C-u>call goda_himalaya#envelope#stage_visual_range()<CR>
  xnoremap <buffer> <<   :<C-u>call goda_himalaya#envelope#unstage_visual_range()<CR>
  nnoremap <buffer> gR    <Cmd>call goda_himalaya#envelope#fetch_new_mail()<CR>
  nnoremap <buffer> <C-l> <Cmd>call goda_himalaya#envelope#refresh_all()<CR>
  nnoremap <buffer> g/   <Cmd>call <SID>search_envelope()<CR>
  nnoremap <buffer> p    <Cmd>call goda_himalaya#preview#toggle()<CR>
  nnoremap <buffer> <C-d> <Cmd>call <SID>scroll_or_preview(1)<CR>
  nnoremap <buffer> <C-u> <Cmd>call <SID>scroll_or_preview(-1)<CR>
  nnoremap <buffer> gs   <Cmd>call <SID>open_account_picker()<CR>
  nnoremap <buffer> ga   <Cmd>call <SID>open_envelope_action_menu()<CR>
  " ga's own visual-mode equivalent stages the range first (most
  " actions() entries prefer the staged set when non-empty), then
  " opens the same menu -- :<C-u>...<CR>, not <Cmd>, for the same
  " reason as >>/<< above.
  xnoremap <buffer> ga   :<C-u>call goda_himalaya#envelope#stage_visual_range()<Bar>call <SID>open_envelope_action_menu()<CR>
  " Pure navigation: deliberately not in actions() (see its own doc
  " comment), so it needs these direct keys instead.
  nnoremap <buffer> gS   <Cmd>call goda_himalaya#envelope#open_finder()<CR>
  nnoremap <buffer> ]u   <Cmd>call goda_himalaya#envelope#jump_unread(1)<CR>
  nnoremap <buffer> [u   <Cmd>call goda_himalaya#envelope#jump_unread(-1)<CR>
  nnoremap <buffer> ]r   <Cmd>call goda_himalaya#envelope#jump_read(1)<CR>
  nnoremap <buffer> [r   <Cmd>call goda_himalaya#envelope#jump_read(-1)<CR>
endfunction

" Same keys as s:init_envelope() above; a bundle's own functions just
" live under goda_himalaya#bundle# instead (no g/, goda-himalaya-search
" being envelope-only), and gc picks the account to send from first.
function! s:init_bundle() abort
  nnoremap <buffer> <CR> <Cmd>call goda_himalaya#bundle#open_current()<CR>
  nnoremap <buffer> gc   <Cmd>call <SID>compose_from_bundle()<CR>
  nnoremap <buffer> gr   <Cmd>call goda_himalaya#bundle#reply_current()<CR>
  nnoremap <buffer> gf   <Cmd>call goda_himalaya#bundle#forward_current()<CR>
  nnoremap <buffer> >>   <Cmd>call goda_himalaya#bundle#stage_current()<CR>
  nnoremap <buffer> <<   <Cmd>call goda_himalaya#bundle#unstage_current()<CR>
  xnoremap <buffer> >>   :<C-u>call goda_himalaya#bundle#stage_visual_range()<CR>
  xnoremap <buffer> <<   :<C-u>call goda_himalaya#bundle#unstage_visual_range()<CR>
  nnoremap <buffer> gR    <Cmd>call goda_himalaya#bundle#fetch_new_mail()<CR>
  nnoremap <buffer> <C-l> <Cmd>call goda_himalaya#bundle#refresh_all()<CR>
  nnoremap <buffer> p    <Cmd>call goda_himalaya#preview#toggle()<CR>
  nnoremap <buffer> <C-d> <Cmd>call <SID>scroll_or_preview(1)<CR>
  nnoremap <buffer> <C-u> <Cmd>call <SID>scroll_or_preview(-1)<CR>
  nnoremap <buffer> gs   <Cmd>call <SID>open_account_picker()<CR>
  nnoremap <buffer> ga   <Cmd>call <SID>open_bundle_action_menu()<CR>
  xnoremap <buffer> ga   :<C-u>call goda_himalaya#bundle#stage_visual_range()<Bar>call <SID>open_bundle_action_menu()<CR>
  nnoremap <buffer> gS   <Cmd>call goda_himalaya#bundle#open_finder()<CR>
  nnoremap <buffer> ]u   <Cmd>call goda_himalaya#bundle#jump_unread(1)<CR>
  nnoremap <buffer> [u   <Cmd>call goda_himalaya#bundle#jump_unread(-1)<CR>
  nnoremap <buffer> ]r   <Cmd>call goda_himalaya#bundle#jump_read(1)<CR>
  nnoremap <buffer> [r   <Cmd>call goda_himalaya#bundle#jump_read(-1)<CR>
endfunction

function! s:init_read() abort
  " Not a bare :bwipeout: close() also restores the cursor in the list
  " this was opened from.
  nnoremap <buffer> q  <Cmd>call goda_himalaya#read#close()<CR>
  nnoremap <buffer> gr <Cmd>call goda_himalaya#read#reply()<CR>
  nnoremap <buffer> gf <Cmd>call goda_himalaya#read#forward()<CR>
  nnoremap <buffer> ]] <Cmd>call goda_himalaya#read#next()<CR>
  nnoremap <buffer> [[ <Cmd>call goda_himalaya#read#prev()<CR>
  nnoremap <buffer> gs <Cmd>call <SID>open_account_picker()<CR>
  nnoremap <buffer> ga <Cmd>call <SID>open_read_action_menu()<CR>
endfunction

function! s:init_compose() abort
  " Send/save as draft/discard all live in the action menu too.
  nnoremap <buffer> ga <Cmd>call <SID>open_compose_action_menu()<CR>
endfunction

function! s:init_search() abort
  nnoremap <buffer> <CR> <Cmd>call goda_himalaya#search#submit()<CR>
  " !: the search buffer's own bufname is not a real path, so a plain
  " :close refuses (E37) once the form has been typed into at all.
  nnoremap <buffer> q    <Cmd>close!<CR>
endfunction

augroup himalaya-keymaps
  autocmd!
  autocmd FileType goda-himalaya-envelope call s:init_envelope()
  autocmd FileType goda-himalaya-bundle   call s:init_bundle()
  autocmd FileType goda-himalaya-read     call s:init_read()
  autocmd FileType goda-himalaya-compose  call s:init_compose()
  autocmd FileType goda-himalaya-search   call s:init_search()
augroup END
```

### Pickers

The account picker, the move-target picker, the flag-color picker and the
action menu each bind `<CR>` (select) and `q` (close) themselves, so
they work the moment they open -- including the config-driven
`default_action` above, which runs from `select()` and nothing else.

Those two are overridable: they are bound from `render()` *before*
`'filetype'` is set, so an autocmd on these FileTypes runs afterwards
and wins. Every picker filetype is named `goda-himalaya-*-picker`, so
one wildcard autocmd covers the family. Anything past `<CR>`/`q` is
yours to bind -- for the account picker that means
`goda_himalaya#account_picker#toggle_expand()`:

```vim
augroup MyHimalayaPickers
  autocmd!
  " Override the plugin's own q, in every picker.
  autocmd FileType goda-himalaya-*-picker
        \ nnoremap <buffer> q <Cmd>close!<CR>
  " The account tree is expandable; the flat pickers are not.
  autocmd FileType goda-himalaya-account-picker
        \ nnoremap <buffer> <C-o>
        \   <Cmd>call goda_himalaya#account_picker#toggle_expand()<CR>
augroup END
```

`:help goda-himalaya-picker` has the filetype/function table.

### Finder

`gS` above only opens the finder (`:help goda-himalaya-finder`);
`<CR>`/`<Esc>`/`<C-c>` there need no binding of their own (see above), but
moving the selection, scrolling the preview, and toggling local/global search
are, like everywhere else, left entirely to your own `cnoremap`s -- scoped to
the prompt's own duration via the two `User` events the finder fires around
it, not a plain unscoped `cnoremap` (which a cmdline-completion plugin's own
permanent `CmdlineChanged` autocmd could otherwise fight over the same keys
with):

```vim
" One autocmd per key, not bar-chained: :map/:unmap commands (and
" their c-/n-/x- variants) treat a bare "|" as literal text of their
" own argument rather than a command separator, unlike most other Ex
" commands.
augroup himalaya-finder-keymaps
  autocmd!
  autocmd User GodaHimalaya:FinderEnter cnoremap <C-n> <Cmd>call goda_himalaya#finder#move_next()<CR>
  autocmd User GodaHimalaya:FinderEnter cnoremap <C-p> <Cmd>call goda_himalaya#finder#move_prev()<CR>
  autocmd User GodaHimalaya:FinderEnter cnoremap <C-d> <Cmd>call goda_himalaya#finder#scroll_preview_down()<CR>
  autocmd User GodaHimalaya:FinderEnter cnoremap <C-u> <Cmd>call goda_himalaya#finder#scroll_preview_up()<CR>
  autocmd User GodaHimalaya:FinderEnter cnoremap <C-g> <Cmd>call goda_himalaya#finder#toggle_global()<CR>
  autocmd User GodaHimalaya:FinderLeave cunmap <C-n>
  autocmd User GodaHimalaya:FinderLeave cunmap <C-p>
  autocmd User GodaHimalaya:FinderLeave cunmap <C-d>
  autocmd User GodaHimalaya:FinderLeave cunmap <C-u>
  autocmd User GodaHimalaya:FinderLeave cunmap <C-g>
augroup END
```

The `cunmap`s above remove these keys outright, not restore whatever
they meant before the finder opened -- fine for keys not already
bound to anything else in cmdline mode, but if you already use e.g.
`<C-n>` for something there, save/restore it with `maparg()`/`mapset()`
around the `cnoremap`/`cunmap` pair instead of clobbering it.
