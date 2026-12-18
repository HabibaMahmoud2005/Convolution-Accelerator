# One-command rebuild for all conv_accel Architecture Gold & Cream LaTeX documents
TEX_FILES := $(wildcard *.tex)
PDF_FILES := $(TEX_FILES:.tex=.pdf)

.PHONY: all clean

all: $(PDF_FILES)

%.pdf: %.tex arch_gold_cream.sty
	pdflatex -interaction=nonstopmode $<
	pdflatex -interaction=nonstopmode $<
	pdflatex -interaction=nonstopmode $<

clean:
	rm -f *.aux *.log *.out *.toc *.fls *.fdb_latexmk
