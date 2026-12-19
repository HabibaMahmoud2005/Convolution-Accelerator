# Makefile — One-command shortcuts for conv_accel (CMPG307 VLSI)
# Run `make` or `make help` to see all commands.

PY := python3 scripts/test_and_report.py

.PHONY: help unit rtl rtl-all rtl-one rtl-ovl rtl-ovl-all gls gls-all gls-ovl gls-ovl-all \
        metrics metrics-ovl package package-ovl check-sub gen-tests docs flow flow-ovl clean

help:
	@echo ""
	@echo "  conv_accel Quick Commands"
	@echo "  ========================="
	@echo "  make unit          Run all 11 unit & subsystem testbenches"
	@echo "  make rtl           Base RTL + monitor on tests/public"
	@echo "  make rtl-all       Base RTL + monitor on tests/public + tests/mine"
	@echo "  make rtl-one T=... Base RTL + monitor on one test (e.g. T=tests/public/p6)"
	@echo "  make rtl-ovl       Overlapped RTL + monitor on tests/public"
	@echo "  make rtl-ovl-all   Overlapped RTL + monitor on tests/public + tests/mine"
	@echo "  make gls           Base Gate-Level Sim (final/nl/conv_accel.nl.v) on tests/public"
	@echo "  make gls-all       Base Gate-Level Sim on tests/public + tests/mine"
	@echo "  make gls-ovl       Overlapped Gate-Level Sim on tests/public"
	@echo "  make gls-ovl-all   Overlapped Gate-Level Sim on tests/public + tests/mine"
	@echo "  make metrics       Official CMPG307 PPA & signoff report (Base)"
	@echo "  make metrics-ovl   Official CMPG307 PPA & signoff report (Overlapped)"
	@echo "  make package RUN=<dir>      Strip & gzip LibreLane run into final/"
	@echo "  make package-ovl RUN=<dir>  Strip & gzip LibreLane run into final_overlapped/"
	@echo "  make check-sub     Audit repo against project.pdf & FAQ rules"
	@echo "  make gen-tests     Regenerate custom stress tests in tests/mine/"
	@echo "  make docs          Regenerate all .tex files & journey HTML bundle from .md"
	@echo "  make flow          Run LibreLane Base flow (inside LibreLane shell)"
	@echo "  make flow-ovl      Run LibreLane Overlapped flow (inside LibreLane shell)"
	@echo "  make clean         Remove temporary .vvp / .vcd / .out files"
	@echo ""

unit:
	$(PY) unit

rtl:
	$(PY) rtl tests/public

rtl-all:
	$(PY) rtl tests/public tests/mine

rtl-one:
	@test -n "$(T)" || (echo "Usage: make rtl-one T=tests/public/p6"; exit 1)
	$(PY) rtl "$(T)"

rtl-ovl:
	$(PY) rtl --overlapped tests/public

rtl-ovl-all:
	$(PY) rtl --overlapped tests/public tests/mine

gls:
	$(PY) gls tests/public

gls-all:
	$(PY) gls tests/public tests/mine

gls-ovl:
	$(PY) gls --overlapped tests/public

gls-ovl-all:
	$(PY) gls --overlapped tests/public tests/mine

metrics:
	$(PY) metrics

metrics-ovl:
	$(PY) metrics --overlapped

package:
	@test -n "$(RUN)" || (echo "Usage: make package RUN=config/runs/RUN_..."; exit 1)
	$(PY) package "$(RUN)"

package-ovl:
	@test -n "$(RUN)" || (echo "Usage: make package-ovl RUN=config/runs/RUN_..."; exit 1)
	$(PY) package --overlapped "$(RUN)"

check-sub:
	$(PY) check-sub

gen-tests:
	bash scripts/gen_tests.sh

docs:
	python3 scripts/build_docs.py

flow:
	librelane config/config.json

flow-ovl:
	librelane config/config_overlapped.json

log-run:
	python3 scripts/log_run.py "$(RUN)" "$(WHO)" "$(NOTE)"

clean:
	rm -f *.vvp *.vcd tests/public/*.out tests/mine/*.out
