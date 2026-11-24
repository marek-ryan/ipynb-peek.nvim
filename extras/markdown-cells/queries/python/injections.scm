; extends

; Each markdown cell's "# " lines become one combined document, parsed by the
; markdown grammar under the ipynb_markdown name (see markdown.lua); the cell
; marker contributes only its newline so cells stay separate blocks.
((comment) @injection.content
  (#ipynb-peek-markdown? @injection.content)
  (#ipynb-peek-markdown-range! @injection.content "source")
  (#set! injection.language "ipynb_markdown")
  (#set! injection.combined))
