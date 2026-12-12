" Buffer options for the envelope-list buffer. No keymaps here: bind
" goda_himalaya#envelope#*() yourself. The CursorMoved autocmds below are
" buffer behaviour (loading more envelopes as the cursor nears the end
" of what is shown, see goda_himalaya#envelope#maybe_load_more(); updating
" an open preview pane to match the cursor, see
" goda_himalaya#preview#schedule() -- a no-op while no preview is open;
" warming the message-body cache for whatever is nearby, see
" goda_himalaya#envelope#maybe_prefetch_body()),
" not a keymap. Likewise the BufWipeout/BufDelete ones: this buffer's
" own attached preview pane/search form (if any) should not outlive
" it once it is genuinely gone -- but bufhidden=hide below means
" merely switching away, or opening a different list view in a
" different window, leaves this buffer (and so whatever it has
" attached) alone; only an explicit :bwipeout/:bdelete should take
" those down with it.
if exists('b:did_ftplugin')
  finish
endif
let b:did_ftplugin = 1

setlocal buftype=nofile
setlocal bufhidden=hide
setlocal noswapfile
setlocal nomodifiable
setlocal nowrap
setlocal nonumber norelativenumber
setlocal cursorline
" This buffer's own text is always a wholesale, programmatic rebuild
" (goda_himalaya#envelope#reload()/refresh_current_page()/show_results(),
" the spinner's own ~10/s animation included), never something to undo
" back through -- piling each of those onto the undo stack by default
" would otherwise grow it unboundedly for as long as this buffer stays
" open.
setlocal undolevels=-1

augroup himalaya_envelope_prefetch
  autocmd CursorMoved <buffer> call goda_himalaya#envelope#maybe_load_more()
  autocmd CursorMoved <buffer> call goda_himalaya#preview#schedule()
  autocmd CursorMoved <buffer> call goda_himalaya#envelope#maybe_prefetch_body()
augroup END

augroup himalaya_envelope_lifecycle
  autocmd BufWipeout,BufDelete <buffer> call goda_himalaya#preview#close_for(str2nr(expand('<abuf>')))
  autocmd BufWipeout,BufDelete <buffer> call goda_himalaya#search#close_for(str2nr(expand('<abuf>')))
augroup END

" goda_himalaya#flag_color_highlight()'s own matches are window-local, not
" buffer-local:
" - bufhidden=hide above means this buffer's own text can reappear in
"   a DIFFERENT window later (one that never had any matches of its
"   own applied) without anything re-rendering it (the text itself is
"   already correct, nothing to redraw) -- BufWinEnter re-applies them
"   whenever any window newly shows this buffer.
" - A plain :split of a window ALREADY showing this buffer opens a
"   SECOND window onto it that BufWinEnter itself never fires for
"   (confirmed empirically: :split alone does not re-trigger it) and
"   that starts out with no matches of its own either -- WinEnter
"   (every window, <buffer>-restricted here) catches that case too,
"   redundantly re-applying alongside BufWinEnter whenever both happen
"   to fire for the same transition (harmless: goda_himalaya#flag_color_highlight()
"   always clears its own previous matches before adding the current
"   ones, so re-running it twice in a row changes nothing).
" - goda_himalaya#read#open()'s own :edit reuses the current window in
"   place rather than opening a new one, which leaves this buffer's
"   own matches sitting in that window attached to whatever buffer
"   replaces it there -- BufWinLeave removes them right before that
"   happens (goda_himalaya#flag_color_clear(), not a blanket clearmatches():
"   see goda_himalaya#flag_color_highlight()'s own comment for why).
augroup himalaya_envelope_flags
  autocmd BufWinEnter,WinEnter <buffer> call goda_himalaya#flag_color_highlight(get(b:, 'himalaya_envelopes', []))
  autocmd BufWinLeave <buffer> call goda_himalaya#flag_color_clear()
augroup END

let b:undo_ftplugin = 'setlocal buftype< bufhidden< swapfile< modifiable<'
      \ . ' wrap< number< relativenumber< cursorline< undolevels<'
      \ . ' | autocmd! himalaya_envelope_prefetch * <buffer>'
      \ . ' | autocmd! himalaya_envelope_lifecycle * <buffer>'
      \ . ' | autocmd! himalaya_envelope_flags * <buffer>'
