#   make MOD=pc                  compile rtl/ + that tb, run (FAIL exits nonzero)
#   make MOD=<module> MAX_ERRORS=<n>  stop after n mismatches
#   make vsim MOD=pc             fast 2-state Verilator run (perf sweeps + regression; not X-debug)
#   make wave MOD=alu            same, then open the waveform in surfer (opens even on FAIL)
#   make view MOD=alu            open testbench waveform in surfer (no rerun) (error if .vcd missing)
#   make formal MOD=alu          run every SymbiYosys task in formal/$(MOD).sby (FAIL exits nonzero)
#   make formal wave MOD=alu     run the proofs in order, open the waveform of the first FAIL
#   make formal view MOD=alu     open a past formal waveform in surfer; error if .vcd missing
#   make trace MOD=alu           print a formal counterexample as text
#   make hex PROG=program        assemble tests/$(PROG).s -> tests/$(PROG).hex for $readmemh
#   make dis PROG=program        disassemble the built elf (sanity-check the machine code)
#   make cosim PROG=cosim1       lockstep-compare tests/cosim1.s against Spike (needs spike installed)
#   make clean                   delete build artifacts (build/, *.vcd)

SHELL := /bin/bash

# packages must compile before any module that imports them
PKGS := rtl/alu_pkg.sv rtl/csr_pkg.sv rtl/opcode_pkg.sv rtl/muldiv_pkg.sv rtl/bp_pkg.sv rtl/cache_pkg.sv
RTL := $(PKGS) $(filter-out $(PKGS),$(wildcard rtl/*.sv)) $(wildcard rtl/boards/basys3/*.sv) \
       $(wildcard rtl/single_cycle/*.sv)
TB  := tb/$(MOD)_tb.sv
SIM := build/sim
VDIR := build/vobj_$(MOD)
VCD := $(MOD)_tb.vcd
WAVE_STATE := tb/$(MOD).ron
FORMAL := formal/$(MOD).sby
OPEN_FORMAL := $(and $(filter formal,$(MAKECMDGOALS)),$(filter wave view,$(MAKECMDGOALS)))

# program build: RISC-V assembly -> hex words for $readmemh
RVGCC   := riscv64-elf-gcc
RVCOPY  := riscv64-elf-objcopy
RVDUMP  := riscv64-elf-objdump
RVFLAGS := -march=rv32im_zicsr -mabi=ilp32 -nostdlib -nostartfiles -T tests/link.ld

run:
	@test -n "$(MOD)" || { echo "usage: make MOD=<module>  (e.g. MOD=alu)"; exit 1; }
	@mkdir -p build
	iverilog -g2012 -DSIM_BACKDOOR -s $(MOD)_tb -o $(SIM) $(RTL) $(TB)
	vvp $(SIM) $(if $(MAX_ERRORS),+max_errors=$(MAX_ERRORS))

vsim:
	@test -n "$(MOD)" || { echo "usage: make vsim MOD=<module>  (fast 2-state Verilator run)"; exit 1; }
	@mkdir -p build
	verilator --binary --timing -O3 -j 4 -DSIM_BACKDOOR -Wno-fatal -Wno-WIDTH \
		--top-module $(MOD)_tb -Mdir $(VDIR) -o $(MOD)_vsim $(RTL) $(TB)
	$(VDIR)/$(MOD)_vsim $(PLUSARGS)

prog:
	@test -n "$(PROG)" || { echo "usage: make prog PROG=<name>  (tests/<name>.s, PASS = x28==1)"; exit 1; }
	@mkdir -p build
	$(RVGCC) $(RVFLAGS) -o build/$(PROG).elf tests/$(PROG).s
	$(RVCOPY) -O verilog --verilog-data-width=4 build/$(PROG).elf tests/$(PROG).hex
	iverilog -g2012 -s prog_tb -o $(SIM) $(RTL) tb/prog_tb.sv
	vvp $(SIM) +HEX=tests/$(PROG).hex $(if $(MAX_ERRORS),+max_errors=$(MAX_ERRORS))

ifneq ($(OPEN_FORMAL),)
formal:
	@:

pick_trace = awk '/summary: engine_/ {cut = /did not return/} \
	  /summary: .*trace.*: / && !cut {rank = /induction/ ? 1 : 0; if (!n++ || rank < best) {best = rank; vcd = $$NF}} \
	  END {print vcd}' $$dir/logfile.txt

# Replay at abc depth
replay_sby = n=$$(sed -n 's/.*asserted in frame \([0-9]*\).*/\1/p' $$dir/logfile.txt | sort -n | head -1); \
	  awk -v n=$$(($${n:-37} + 3)) '/depth [0-9]+$$/ {next} \
	  {sub(/abc .*/, "smtbmc bitwuzla"); sub(/mode prove/, "mode bmc"); print} \
	  /^\[options\]/ {print "depth " n}' $(FORMAL)

use_replay = if grep -qs FAIL $$dir/replay/status; then dir=$$dir/replay; fi

open_vcd = echo "surfer $$vcd"; surfer $$vcd &

show_fail = awk -v vcd="$$vcd" '/Unreached cover statement at/ {sub(/.*Unreached/, "unreached"); print} \
	  /summary: .*trace.*: / {other = vcd != "" && $$NF != vcd} \
	  /summary:   failed assertion/ && !other {sub(/.*summary: +/, ""); print}' $$dir/logfile.txt | sort -u

wave:
	@test -n "$(MOD)" || { echo "usage: make formal wave MOD=<module>"; exit 1; }
	@mkdir -p build
	sv2v -E Assert -D RISCV_FORMAL $(RTL) formal/$(MOD)_formal.sv > build/$(MOD)_formal.v
	@tasks="$(or $(TASK),$$(sby --dumptasks $(FORMAL)))"; \
	for t in $${tasks:-all}; do \
	  if [ $$t = all ]; then dir=formal/$(MOD); arg=; else dir=formal/$(MOD)_$$t; arg=$$t; fi; \
	  echo "== $(MOD): $$t =="; \
	  if ! sby -f $(FORMAL) $$arg; then \
	    if grep -q '(abc .*) returned FAIL' $$dir/logfile.txt && ! $(pick_trace) | grep -q 'trace\.vcd'; then \
	      echo; echo "abc left no waveform, replaying the failure with smtbmc"; \
	      $(replay_sby) | sby -f -d $$dir/replay $${arg:+-T $$arg}; \
	    fi; \
	    $(use_replay); \
	    vcd=$$($(pick_trace)); \
	    echo; echo "FAILED: $(MOD) $$t"; \
	    $(show_fail) | while read -r hit; do \
	      echo "$$hit"; \
	      ln=$$(echo "$$hit" | sed -n 's/.*_formal\.v:\([0-9]*\).*/\1/p'); \
	      test -z "$$ln" || sed -n "$${ln}s/^[[:space:]]*/  /p" build/$(MOD)_formal.v; \
	    done; \
	    test -n "$$($(show_fail))" || echo "This engine does not name the assertion"; \
	    test -f "$$vcd" || { echo "No waveform for this failure"; exit 1; }; \
	    $(open_vcd) \
	    exit 1; \
	  fi; \
	done; echo "PASS: $(MOD), no failure to open"

view:
	@test -n "$(MOD)" || { echo "usage: make formal view MOD=<module>"; exit 1; }
	@dir=$$($(pick_run)); test -n "$$dir" || exit 1; \
	$(use_replay); \
	vcd=$$($(pick_trace)); \
	test -f "$$vcd" || { echo "Error: no .vcd found in $$dir/"; exit 1; }; \
	$(open_vcd)
else
wave:
	@test -n "$(MOD)" || { echo "usage: make wave MOD=<module>"; exit 1; }
	@mkdir -p build
	iverilog -g2012 -DSIM_BACKDOOR -s $(MOD)_tb -o $(SIM) $(RTL) $(TB)
	-vvp $(SIM) $(if $(MAX_ERRORS),+max_errors=$(MAX_ERRORS))
	surfer $(VCD) $$(test -f $(WAVE_STATE) && echo "-s $(WAVE_STATE)") &

formal:
	@test -n "$(MOD)" || { echo "usage: make formal MOD=<module>  (e.g. MOD=alu)"; exit 1; }
	@mkdir -p build
	sv2v -E Assert -D RISCV_FORMAL $(RTL) formal/$(MOD)_formal.sv > build/$(MOD)_formal.v
	@sby -f $(FORMAL) $(TASK) 2>&1 | tee build/$(MOD)_sby.log; rc=$${PIPESTATUS[0]}; \
	  grep -oE '$(MOD)_formal\.v:[0-9]+' build/$(MOD)_sby.log | sort -u | while read -r hit; do \
	    ln=$${hit##*:}; \
	    printf '  %s:%s  %s\n' "$(MOD)_formal.v" "$$ln" \
	      "$$(sed -n "$${ln}p" build/$(MOD)_formal.v | sed 's/^[[:space:]]*//')"; \
	  done; \
	  exit $$rc

view:
	@test -n "$(MOD)" || { echo "usage: make view MOD=<module>"; exit 1; }
	@test -f $(VCD) || { echo "Error: $(VCD) not found (run make wave MOD=$(MOD) first)"; exit 1; }
	surfer $(VCD) $$(test -f $(WAVE_STATE) && echo "-s $(WAVE_STATE)") &
endif

# Echoes MOD's run directory, prompting when the .sby split into several tasks
define pick_run
	test -n "$(MOD)" || { echo "usage: make $@ MOD=<module>  (e.g. MOD=alu)" >&2; exit 1; }; \
	runs=$$(for d in formal/$(MOD)/ formal/$(MOD)_*/; do [ -f "$$d/status" ] && echo "$${d%/}"; done); \
	[ -n "$$runs" ] || { echo "No runs for $(MOD), try: make formal MOD=$(MOD)" >&2; exit 1; }; \
	if [ $$(echo "$$runs" | wc -l) -eq 1 ]; then echo "$$runs"; else \
	  i=0; for d in $$runs; do i=$$((i+1)); \
	    printf '  %d) %-12s %-6s%s\n' $$i "$$(basename $$d | sed 's/^$(MOD)_//')" \
	      "$$(cut -d' ' -f1 $$d/status)" \
	      "$$(find $$d -name trace.yw 2>/dev/null | head -1 | sed 's/.*/counterexample/')" >&2; \
	  done; \
	  printf 'Select task: ' >&2; read n; \
	  sel=$$(echo "$$runs" | sed -n "$${n}p" 2>/dev/null); \
	  [ -d "$$sel" ] || { echo "No task $$n" >&2; exit 1; }; \
	  echo "$$sel"; fi
endef

trace:
	@dir=$$($(pick_run)); test -n "$$dir" || exit 1; \
	yw=$$(find $$dir -name 'trace.yw' 2>/dev/null | head -1); \
	test -n "$$yw" || { echo "Error: no trace.yw in $$dir/, that run has no counterexample"; exit 1; }; \
	yosys-witness display $$yw | cat

hex:
	@test -n "$(PROG)" || { echo "usage: make hex PROG=<name>  (tests/<name>.s -> tests/<name>.hex)"; exit 1; }
	@mkdir -p build
	$(RVGCC) $(RVFLAGS) -o build/$(PROG).elf tests/$(PROG).s
	$(RVCOPY) -O verilog --verilog-data-width=4 build/$(PROG).elf tests/$(PROG).hex
	@echo "built tests/$(PROG).hex"

dis:
	@test -n "$(PROG)" || { echo "usage: make dis PROG=<name>"; exit 1; }
	$(RVDUMP) -d build/$(PROG).elf

cosim:
	@test -n "$(PROG)" || { echo "usage: make cosim PROG=<name>  (lockstep tests/$(PROG).s vs Spike)"; exit 1; }
	python3 tests/cosim.py $(PROG)

clean:
	rm -rf build *.vcd sim_build results.xml

.DEFAULT_GOAL := run
.PHONY: run vsim prog wave formal view trace hex dis cosim clean
