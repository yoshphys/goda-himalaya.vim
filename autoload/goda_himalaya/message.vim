" Draws a readable message (goda_himalaya#readable()'s dict) into a buffer the
" way the compose buffer lays out a draft: the header fields' labels are
" virtual text, right-aligned at the start of each field's line, and the
" rule above the body a virtual line, so the buffer holds the values only
" (yanking an address gets just the address):
"
"          From: Alice <alice@example.com>
"            To: bob@example.com
"                "Doe, John" <john@example.com>
"          Date: 2026-12-17 10:00
"       Subject: Hello
"   Attachments: report.pdf
"                photo.jpg
"   ──────────────────────────────
"   Body...
"
" An address list or the attachments go one per line, each line after the
" first indented to line up under the first. The labels are as wide as the
" widest one the message shows. Used by goda-himalaya-read and both
" previews; goda_himalaya#format_readable() still gives the plain-text form.
"
"   GodaHimalayaMessageLabel      the labels (default: linked to Label)
"   GodaHimalayaMessageSeparator  the rule above the body (default: NonText)

let s:ns = has('nvim') ? nvim_create_namespace('goda_himalaya_message') : 0
let s:label_type = 'goda_himalaya_message_label'
let s:rule_type = 'goda_himalaya_message_rule'

function! s:define() abort
  highlight default link GodaHimalayaMessageLabel Label
  highlight default link GodaHimalayaMessageSeparator NonText
  if has('nvim')
    return
  endif
  if empty(prop_type_get(s:label_type))
    call prop_type_add(s:label_type, #{highlight: 'GodaHimalayaMessageLabel'})
  endif
  if empty(prop_type_get(s:rule_type))
    call prop_type_add(s:rule_type, #{highlight: 'GodaHimalayaMessageSeparator'})
  endif
endfunction

" {text}, a list of addresses as one string, split into one address each:
" at commas, except inside a quoted name or an <address>.
function! s:addresses(text) abort
  let out = []
  let current = ''
  let quoted = v:false
  let angle = v:false
  for char in split(a:text, '\zs')
    if char ==# '"' && !angle
      let quoted = !quoted
    elseif char ==# '<' && !quoted
      let angle = v:true
    elseif char ==# '>' && !quoted
      let angle = v:false
    elseif char ==# ',' && !quoted && !angle
      call add(out, trim(current))
      let current = ''
      continue
    endif
    let current .= char
  endfor
  call add(out, trim(current))
  return filter(out, '!empty(v:val)')
endfunction

" {msg} laid out: {lines} (the values, then the body), {labels} ([index
" into lines, label text]), {pads} (indexes of continuation lines), {body}
" (the index the body starts at) and {width} (the labels' width).
function! goda_himalaya#message#layout(msg) abort
  let fields = [['From', s:addresses(a:msg.from)], ['To', s:addresses(a:msg.to)]]
  if !empty(a:msg.cc)
    call add(fields, ['Cc', s:addresses(a:msg.cc)])
  endif
  call extend(fields, [['Date', [a:msg.date]], ['Subject', [a:msg.subject]]])
  if !empty(a:msg.attachments)
    call add(fields, ['Attachments', copy(a:msg.attachments)])
  endif
  let width = max(map(copy(fields), {_, f -> len(f[0])}))
  let lines = []
  let labels = []
  let pads = []
  for [label, values] in fields
    call add(labels, [len(lines), printf('%*s: ', width, label)])
    let values = empty(values) ? [''] : values
    for i in range(len(values))
      if i > 0
        call add(pads, len(lines))
      endif
      call add(lines, values[i])
    endfor
  endfor
  let body = split(substitute(a:msg.body, "\r", '', 'g'), "\n")
  return #{lines: lines + (empty(body) ? [''] : body), labels: labels, pads: pads,
        \ body: len(lines), width: width}
endfunction

" Replaces {bufnr}'s content (below its header, see
" goda_himalaya#header#replace()) with {msg} laid out as above, or with a
" "failed to load" line if {msg} is empty.
function! goda_himalaya#message#draw(bufnr, msg) abort
  call goda_himalaya#message#clear(a:bufnr)
  if empty(a:msg)
    call goda_himalaya#header#replace(a:bufnr, ['(failed to load this message)'])
    return
  endif
  let layout = goda_himalaya#message#layout(a:msg)
  call goda_himalaya#header#replace(a:bufnr, layout.lines)
  call s:define()
  let h = goda_himalaya#header#lines()
  let pad = repeat(' ', layout.width + 2)
  let marks = map(copy(layout.labels), {_, l -> [l[0], l[1]]})
        \ + map(copy(layout.pads), {_, i -> [i, pad]})
  for [idx, text] in marks
    if has('nvim')
      call nvim_buf_set_extmark(a:bufnr, s:ns, h + idx, 0, #{
            \ virt_text: [[text, 'GodaHimalayaMessageLabel']], virt_text_pos: 'inline'})
    else
      call prop_add(h + idx + 1, 1, #{type: s:label_type, bufnr: a:bufnr, text: text})
    endif
  endfor
  let rule = repeat('─', 200)
  if has('nvim')
    call nvim_buf_set_extmark(a:bufnr, s:ns, h + layout.body, 0, #{
          \ virt_lines: [[[rule, 'GodaHimalayaMessageSeparator']]], virt_lines_above: v:true})
  else
    call prop_add(h + layout.body + 1, 0, #{type: s:rule_type, bufnr: a:bufnr,
          \ text: rule, text_align: 'above', text_wrap: 'truncate'})
  endif
endfunction

" Takes the labels and the rule off {bufnr}: whatever draws something else
" into it has to, since on Neovim they would otherwise stay behind (an
" extmark outlives the lines it was on).
function! goda_himalaya#message#clear(bufnr) abort
  if !bufexists(a:bufnr)
    return
  endif
  if has('nvim')
    call nvim_buf_clear_namespace(a:bufnr, s:ns, 0, -1)
  elseif !empty(prop_type_get(s:label_type))
    for type in [s:label_type, s:rule_type]
      silent! call prop_remove(#{type: type, bufnr: a:bufnr, all: 1})
    endfor
  endif
endfunction
