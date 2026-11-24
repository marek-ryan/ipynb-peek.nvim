; extends

; Each markdown cell's "# " lines become one combined markdown document; the
; cell marker contributes only its newline so cells stay separate blocks.
((comment) @injection.content
  (#ipynb-peek-markdown? @injection.content)
  (#ipynb-peek-markdown-range! @injection.content "source")
  (#set! injection.language "markdown")
  (#set! injection.combined))
