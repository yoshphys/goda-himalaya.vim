" The header every buffer of this plugin carries: a tag saying what the
" buffer is (" work/INBOX ", " Account picker ", ...), then, while something
" runs in the background for that buffer, an animated " {frame} {label}"
" after it -- or, while nothing does, the buffer's note if it has one
" (goda_himalaya#header#note(): " unreachable: work/INBOX ").
"
" Where it is drawn is goda_himalaya#config()'s header, read once, the first time
" any header is drawn:
"   'winbar'  the window's 'winbar' (Neovim only; the default there): stays
"             at the top of the window however the buffer scrolls. Set
"             only on windows showing one of these buffers, and taken off
"             again when such a window moves on to another buffer.
"   'buffer'  line 1 of the buffer itself (the default on Vim, which has no
"             'winbar'; also what 'winbar' falls back to there). Scrolls
"             with the buffer.
"   'none'    nowhere: for drawing it yourself, through
"             goda_himalaya#header#winbar(), in a winbar or statusline
"             plugin of your own.
" A buffer's content starts below the header in 'buffer' mode and on line
" 1 otherwise: goda_himalaya#header#lines() says which, and is the one place
" every row/line mapping takes the offset from.
"
" The rest of this comment is about 'buffer' mode. Only the tag is buffer
" TEXT. The status after it is virtual text (an
" extmark on Neovim, a text property on Vim), so animating it never
" touches the buffer itself: no 'modifiable' juggling, nothing on the undo
" list of an editable buffer such as a compose one, and the cursor and
" line numbers are left alone.
"
" Highlighting is buffer-local too, so it holds whichever window shows the
" buffer, and needs no window at all to be set:
"   GodaHimalayaHeader        the whole line, including the empty space
"                             after the text (default: linked to Pmenu)
"   GodaHimalayaHeaderTag     the tag, bold on GodaHimalayaHeader's colours
"   GodaHimalayaHeaderStatus  the status, Comment's foreground on
"                             GodaHimalayaHeader's background
" The last two are derived from the first whenever they are not defined
" already, so linking GodaHimalayaHeader alone is enough to restyle all
" three; define either of the others yourself to override just that one.
"
" The whole-line background is a line highlight rather than a match: a
" match only covers characters, and the space after the text is no
" character. Neovim has one on an extmark (line_hl_group); Vim only on a
" sign, which this pairs with a window-local 'signcolumn' of "no", since a
" placed sign otherwise opens the sign column even with no text of its own.
"
" goda_himalaya#header#replace() is the usual way to draw a buffer's content
" and header together, whatever the mode.

" Where headers are drawn: 'winbar', 'buffer' or 'none' (see above).
function! goda_himalaya#header#mode() abort
  if !exists('s:mode')
    let mode = goda_himalaya#option('header')
    " goda_himalaya#config() accepts only the three; Vim has no 'winbar'.
    let s:mode = mode ==# 'winbar' && !exists('+winbar') ? 'buffer' : mode
  endif
  return s:mode
endfunction

" Whether the mode is fixed already (some header has been drawn).
function! goda_himalaya#header#fixed() abort
  return exists('s:mode')
endfunction

" How many lines the header takes at the top of a buffer: 1 in 'buffer'
" mode, 0 otherwise.
function! goda_himalaya#header#lines() abort
  return goda_himalaya#header#mode() ==# 'buffer' ? 1 : 0
endfunction

let s:ns = has('nvim') ? nvim_create_namespace('goda_himalaya_header') : 0
let s:sign_group = 'goda_himalaya_header'
let s:jobs = {}    " bufnr -> [{id, label}], oldest first
let s:timers = {}  " bufnr -> timer id
let s:frames = {}  " bufnr -> current frame index
let s:next_id = 1
let s:defined = v:false

" The colour attributes of highlight group {name} (after links), as a
" string of :highlight arguments: {which} 'fg' or 'bg'.
function! s:attrs(name, which) abort
  let id = synIDtrans(hlID(a:name))
  let out = []
  let gui = synIDattr(id, a:which . '#', 'gui')
  if !empty(gui)
    call add(out, 'gui' . a:which . '=' . gui)
  endif
  let cterm = synIDattr(id, a:which, 'cterm')
  if !empty(cterm) && cterm !~# '^-'
    call add(out, 'cterm' . a:which . '=' . cterm)
  endif
  return join(out, ' ')
endfunction

function! s:define_highlights() abort
  highlight default link GodaHimalayaHeader Pmenu
  let bg = s:attrs('GodaHimalayaHeader', 'bg')
  execute 'highlight default GodaHimalayaHeaderTag cterm=bold gui=bold '
        \ . s:attrs('GodaHimalayaHeader', 'fg') . ' ' . bg
  execute 'highlight default GodaHimalayaHeaderStatus '
        \ . s:attrs('Comment', 'fg') . ' ' . bg
  if !has('nvim')
    call sign_define('GodaHimalayaHeader', #{linehl: 'GodaHimalayaHeader'})
    for [type, group] in [['goda_himalaya_header_tag', 'GodaHimalayaHeaderTag'],
          \ ['goda_himalaya_header_status', 'GodaHimalayaHeaderStatus']]
      if empty(prop_type_get(type))
        call prop_type_add(type, #{highlight: group})
      endif
    endfor
  endif
endfunction

function! s:ensure_defined() abort
  if s:defined
    return
  endif
  let s:defined = v:true
  call s:define_highlights()
  augroup goda_himalaya_header
    autocmd!
    " A colorscheme clears every group, the derived ones included, so they
    " are derived again from whatever GodaHimalayaHeader now is.
    autocmd ColorScheme * call s:define_highlights()
  augroup END
endfunction

" The tag {bufnr} carries, as goda_himalaya#header#set() last gave it.
function! goda_himalaya#header#tag(bufnr) abort
  return getbufvar(a:bufnr, 'himalaya_header_tag', '')
endfunction

" The text a header tagged {tag} shows (line 1's whole text, in 'buffer'
" mode).
function! goda_himalaya#header#text(tag) abort
  return ' ' . a:tag . ' '
endfunction

" Whether {bufnr}'s header already shows {tag}.
function! goda_himalaya#header#shows(bufnr, tag) abort
  if goda_himalaya#header#tag(a:bufnr) !=# a:tag
    return v:false
  endif
  return goda_himalaya#header#mode() !=# 'buffer'
        \ || get(getbufline(a:bufnr, 1), 0, v:null) is# goda_himalaya#header#text(a:tag)
endfunction

" Sets {bufnr}'s tag and redraws its header. In 'buffer' mode it does not
" add a line: line 1 is overwritten, so a buffer that has no header yet
" should be drawn with goda_himalaya#header#replace() instead.
function! goda_himalaya#header#set(bufnr, tag) abort
  call setbufvar(a:bufnr, 'himalaya_header_tag', a:tag)
  if goda_himalaya#header#mode() ==# 'buffer'
    call s:write_line(a:bufnr)
  endif
  call goda_himalaya#header#draw(a:bufnr)
endfunction

" Replaces {bufnr}'s whole text with its header (in 'buffer' mode)
" followed by {lines}, and leaves 'modifiable' and 'modified' as they were.
function! goda_himalaya#header#replace(bufnr, lines) abort
  let modifiable = getbufvar(a:bufnr, '&modifiable')
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent! call deletebufline(a:bufnr, 1, '$')
  let head = goda_himalaya#header#mode() ==# 'buffer'
        \ ? [goda_himalaya#header#text(goda_himalaya#header#tag(a:bufnr))] : []
  let lines = head + a:lines
  if !empty(lines)
    call setbufline(a:bufnr, 1, lines)
  endif
  call setbufvar(a:bufnr, '&modifiable', modifiable)
  call setbufvar(a:bufnr, '&modified', 0)
  call goda_himalaya#header#draw(a:bufnr)
endfunction

" Line 1's text, if it is not already what the tag says ('buffer' mode).
function! s:write_line(bufnr) abort
  let text = goda_himalaya#header#text(goda_himalaya#header#tag(a:bufnr))
  if get(getbufline(a:bufnr, 1), 0, v:null) is# text
    return
  endif
  let modifiable = getbufvar(a:bufnr, '&modifiable')
  let modified = getbufvar(a:bufnr, '&modified')
  call setbufvar(a:bufnr, '&modifiable', 1)
  call setbufline(a:bufnr, 1, text)
  call setbufvar(a:bufnr, '&modifiable', modifiable)
  call setbufvar(a:bufnr, '&modified', modified)
endfunction

" (Re-)draws {bufnr}'s header. In 'buffer' mode, anything that rewrites the
" buffer wholesale has to call this afterwards (goda_himalaya#header#replace()
" does): deleting every line takes the line highlight with it on Neovim.
function! goda_himalaya#header#draw(bufnr) abort
  if !bufexists(a:bufnr)
    return
  endif
  call s:ensure_defined()
  let mode = goda_himalaya#header#mode()
  if mode ==# 'winbar'
    call s:ensure_winbar_autocmds()
    for winid in win_findbuf(a:bufnr)
      if getwinvar(winid, '&winbar') !=# s:winbar_expr
        call setwinvar(winid, '&winbar', s:winbar_expr)
      endif
    endfor
  endif
  if mode !=# 'buffer'
    call s:redraw_bars(a:bufnr)
    return
  endif
  let tag_len = strlen(goda_himalaya#header#text(goda_himalaya#header#tag(a:bufnr)))
  if has('nvim')
    call nvim_buf_clear_namespace(a:bufnr, s:ns, 0, 1)
    call nvim_buf_set_extmark(a:bufnr, s:ns, 0, 0, #{id: 2,
          \ end_col: min([tag_len, strlen(get(getbufline(a:bufnr, 1), 0, ''))]),
          \ hl_group: 'GodaHimalayaHeaderTag',
          \ line_hl_group: 'GodaHimalayaHeader',
          \ priority: 200})
  else
    call sign_unplace(s:sign_group, #{buffer: a:bufnr})
    call sign_place(0, s:sign_group, 'GodaHimalayaHeader', a:bufnr, #{lnum: 1, priority: 200})
    for winid in win_findbuf(a:bufnr)
      call setwinvar(winid, '&signcolumn', 'no')
    endfor
    silent! call prop_remove(#{type: 'goda_himalaya_header_tag', bufnr: a:bufnr, all: 1}, 1)
    let len = min([tag_len, strlen(get(getbufline(a:bufnr, 1), 0, ''))])
    if len > 0
      call prop_add(1, 1, #{type: 'goda_himalaya_header_tag', bufnr: a:bufnr, length: len})
    endif
  endif
  call s:draw_status(a:bufnr)
endfunction

" Sets the note {bufnr}'s header shows after its tag whenever nothing runs
" for it ('' takes it away): something lasting to say about the buffer,
" such as which of a list's sources could not be reached, where a job's
" label says what is being done right now. It is not a job: it does not
" animate, and goda_himalaya#header#busy() does not count it.
function! goda_himalaya#header#note(bufnr, text) abort
  if !bufexists(a:bufnr) || getbufvar(a:bufnr, 'himalaya_header_note', '') ==# a:text
    return
  endif
  call setbufvar(a:bufnr, 'himalaya_header_note', a:text)
  call s:ensure_defined()
  call s:draw_status(a:bufnr)
endfunction

" What the status after the tag says right now: the job running, or else
" the buffer's note (goda_himalaya#header#note()); '' with neither.
function! goda_himalaya#header#status(bufnr) abort
  let jobs = get(s:jobs, a:bufnr, [])
  if empty(jobs)
    return getbufvar(a:bufnr, 'himalaya_header_note', '')
  endif
  " The most recent job speaks for the rest; how many more there are is
  " still worth knowing, since each of them updates the list when it lands.
  let text = goda_himalaya#spinner#glyph(get(s:frames, a:bufnr, 0)) . ' ' . jobs[-1].label
  if len(jobs) > 1
    let text .= printf(' (+%d)', len(jobs) - 1)
  endif
  return text
endfunction

function! s:draw_status(bufnr) abort
  if goda_himalaya#header#mode() !=# 'buffer'
    call s:redraw_bars(a:bufnr)
    return
  endif
  let text = goda_himalaya#header#status(a:bufnr)
  if has('nvim')
    " Its own extmark (id 1; the tag's is 2), so that the tag's is not
    " re-made on every frame.
    call nvim_buf_del_extmark(a:bufnr, s:ns, 1)
    if !empty(text)
      call nvim_buf_set_extmark(a:bufnr, s:ns, 0, 0, #{id: 1,
            \ virt_text: [[' ' . text . ' ', 'GodaHimalayaHeaderStatus']],
            \ virt_text_pos: 'eol', priority: 200})
    endif
  else
    silent! call prop_remove(#{type: 'goda_himalaya_header_status', bufnr: a:bufnr, all: 1}, 1)
    if !empty(text)
      call prop_add(1, 0, #{type: 'goda_himalaya_header_status', bufnr: a:bufnr,
            \ text: ' ' . text . ' ', text_align: 'after'})
    endif
  endif
endfunction

" Starts showing {label} as running for {bufnr}, animated until the id
" this returns is handed to goda_himalaya#header#end(). Any number may run
" at once; the most recent is the one shown.
function! goda_himalaya#header#begin(bufnr, label) abort
  let id = s:next_id
  let s:next_id += 1
  if !has_key(s:jobs, a:bufnr)
    let s:jobs[a:bufnr] = []
  endif
  call add(s:jobs[a:bufnr], #{id: id, label: a:label})
  if !has_key(s:timers, a:bufnr)
    let s:frames[a:bufnr] = 0
    let s:timers[a:bufnr] = timer_start(goda_himalaya#spinner#interval(),
          \ {-> s:tick(a:bufnr)}, #{repeat: -1})
  endif
  if bufexists(a:bufnr)
    call s:ensure_defined()
    call s:draw_status(a:bufnr)
  endif
  return id
endfunction

" Stops showing job {id} of {bufnr}. Unknown ids are ignored, so a caller
" whose job was already ended (by goda_himalaya#header#clear(), say) need
" not keep track.
function! goda_himalaya#header#end(bufnr, id) abort
  if !has_key(s:jobs, a:bufnr)
    return
  endif
  call filter(s:jobs[a:bufnr], 'v:val.id !=# a:id')
  if empty(s:jobs[a:bufnr])
    call s:stop(a:bufnr)
  endif
  if bufexists(a:bufnr)
    call s:draw_status(a:bufnr)
  endif
endfunction

" Ends every job of {bufnr} at once.
function! goda_himalaya#header#clear(bufnr) abort
  if has_key(s:jobs, a:bufnr)
    let s:jobs[a:bufnr] = []
  endif
  call s:stop(a:bufnr)
  if bufexists(a:bufnr)
    call s:draw_status(a:bufnr)
  endif
endfunction

" Whether anything is running for {bufnr}.
function! goda_himalaya#header#busy(bufnr) abort
  return !empty(get(s:jobs, a:bufnr, []))
endfunction

function! s:stop(bufnr) abort
  if has_key(s:timers, a:bufnr)
    call timer_stop(remove(s:timers, a:bufnr))
  endif
  if has_key(s:jobs, a:bufnr) && empty(s:jobs[a:bufnr])
    call remove(s:jobs, a:bufnr)
  endif
endfunction

function! s:tick(bufnr) abort
  if !bufexists(a:bufnr)
    " Wiped with jobs still running: nothing will end them now.
    if has_key(s:jobs, a:bufnr)
      call remove(s:jobs, a:bufnr)
    endif
    call s:stop(a:bufnr)
    return
  endif
  let s:frames[a:bufnr] = get(s:frames, a:bufnr, 0) + 1
  call s:draw_status(a:bufnr)
endfunction

" The 'winbar'/'statusline' text for {bufnr}'s header, with its highlight
" groups: tag, status, then GodaHimalayaHeader filling the rest of the line.
" '' for a buffer that has no header. {bufnr} defaults to the buffer of the
" window the bar is being drawn for (g:statusline_winid), so that this can
" be used as is in a bar expression of your own:
"   set winbar=%{%goda_himalaya#header#winbar()%}
" or as a component of a winbar or statusline plugin. In 'none' mode
" nothing else draws the header; the bars are redrawn whenever it changes.
function! goda_himalaya#header#winbar(bufnr = -1) abort
  let bufnr = a:bufnr >= 0 ? a:bufnr
        \ : winbufnr(get(g:, 'statusline_winid', win_getid()))
  if bufnr < 0 || getbufvar(bufnr, 'himalaya_header_tag', v:null) is v:null
    return ''
  endif
  call s:ensure_defined()
  let bar = '%#GodaHimalayaHeaderTag#'
        \ . s:escape(goda_himalaya#header#text(goda_himalaya#header#tag(bufnr)))
  let status = goda_himalaya#header#status(bufnr)
  if !empty(status)
    let bar .= '%#GodaHimalayaHeaderStatus# ' . s:escape(status) . ' '
  endif
  return bar . '%#GodaHimalayaHeader#%='
endfunction

function! s:escape(text) abort
  return substitute(a:text, '%', '%%', 'g')
endfunction

let s:winbar_expr = '%{%goda_himalaya#header#winbar()%}'

" Redraws the bars of the windows showing {bufnr}, where 'winbar'/'none'
" mode draws (or lets you draw) its header.
function! s:redraw_bars(bufnr) abort
  let wins = win_findbuf(a:bufnr)
  if empty(wins)
    return
  endif
  if exists('*nvim__redraw')
    for winid in wins
      call nvim__redraw(#{win: winid, winbar: v:true, statusline: v:true})
    endfor
  else
    redrawstatus!
  endif
endfunction

" 'winbar' is a window option, so it stays with the window, not the
" buffer: a window that moves on to another buffer (or a split off one
" of these windows) would keep showing it. BufWinEnter puts it on every
" window one of these buffers comes into, and takes it off a window
" whose new buffer is not one -- only if it is this plugin's own, so a
" 'winbar' of anyone else's is left alone.
function! s:ensure_winbar_autocmds() abort
  if exists('#goda_himalaya_header_winbar')
    return
  endif
  augroup goda_himalaya_header_winbar
    autocmd!
    autocmd BufWinEnter,WinEnter * call s:sync_winbar()
  augroup END
endfunction

function! s:sync_winbar() abort
  if exists('b:himalaya_header_tag')
    if &l:winbar !=# s:winbar_expr
      let &l:winbar = s:winbar_expr
    endif
  elseif &l:winbar ==# s:winbar_expr
    " Drops the local value, so that the global one (if any) shows again.
    set winbar<
  endif
endfunction
