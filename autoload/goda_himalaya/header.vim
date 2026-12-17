" The header line every buffer of this plugin carries as its line 1: a
" tag saying what the buffer is (" work/INBOX ", " Account picker ", ...),
" then, while something runs in the background for that buffer, an
" animated " {frame} {label}" after it.
"
" Only the tag is buffer TEXT. The status after it is virtual text (an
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
" A buffer's own code keeps the header on line 1 and its own content from
" line 2 on; goda_himalaya#header#replace() is the usual way to draw both.
" Each list kind maps its rows to lines through goda_himalaya#header#lines(),
" the one place the offset lives.

" How many lines the header takes at the top of a buffer.
function! goda_himalaya#header#lines() abort
  return 1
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

" The text line 1 of a buffer tagged {tag} holds.
function! goda_himalaya#header#text(tag) abort
  return ' ' . a:tag . ' '
endfunction

" Sets {bufnr}'s tag and redraws its header. Does not add a line: line 1
" is overwritten, so a buffer that has no header yet should be drawn with
" goda_himalaya#header#replace() instead.
function! goda_himalaya#header#set(bufnr, tag) abort
  call setbufvar(a:bufnr, 'himalaya_header_tag', a:tag)
  call s:write_line(a:bufnr)
  call goda_himalaya#header#draw(a:bufnr)
endfunction

" Replaces {bufnr}'s whole text with its header followed by {lines}, and
" leaves 'modifiable' and 'modified' as they were. For the buffers this
" plugin draws programmatically; an editable one (compose) keeps its own
" text and only ever gets goda_himalaya#header#set().
function! goda_himalaya#header#replace(bufnr, lines) abort
  let modifiable = getbufvar(a:bufnr, '&modifiable')
  call setbufvar(a:bufnr, '&modifiable', 1)
  silent! call deletebufline(a:bufnr, 1, '$')
  call setbufline(a:bufnr, 1,
        \ [goda_himalaya#header#text(goda_himalaya#header#tag(a:bufnr))] + a:lines)
  call setbufvar(a:bufnr, '&modifiable', modifiable)
  call setbufvar(a:bufnr, '&modified', 0)
  call goda_himalaya#header#draw(a:bufnr)
endfunction

" Line 1's text, if it is not already what the tag says.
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

" (Re-)applies the header's highlighting and status to {bufnr}'s line 1.
" Anything that rewrites the buffer wholesale has to call this afterwards
" (goda_himalaya#header#replace() does): deleting every line takes the
" line highlight with it on Neovim.
function! goda_himalaya#header#draw(bufnr) abort
  if !bufexists(a:bufnr)
    return
  endif
  call s:ensure_defined()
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

" What the status after the tag says right now: '' when nothing runs.
function! goda_himalaya#header#status(bufnr) abort
  let jobs = get(s:jobs, a:bufnr, [])
  if empty(jobs)
    return ''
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
