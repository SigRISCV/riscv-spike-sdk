# SPEC CPU2006 (10 C benchmarks) parallel cross-build targets

spec2006_manifest := $(scriptdir)/spec2006_manifest.json
spec2006_builder := $(scriptdir)/build_spec2006.py
spec2006_opt ?= $(CRYPDOM_OPT)
spec2006_data_root ?= /home/zyy/sigriscv/riscv-spike-sdk/benchmark/spec2006/benchspec/CPU2006

SPEC2006_C_BENCHES := 	400.perlbench 	401.bzip2 	403.gcc 	429.mcf 	433.milc 	456.hmmer 	458.sjeng 	462.libquantum 	464.h264ref 	470.lbm

.PHONY: spec2006 $(addprefix spec2006-,$(SPEC2006_C_BENCHES))

spec2006:
	python3 $(spec2006_builder) 		--root $(topdir) 		--manifest $(spec2006_manifest) 		--mode $(MODE) 		--cc $(toolchain_dest)/bin/clang 		--cflags "$(LLVM_CROSS_CFLAGS_NOWARN) $(spec2006_opt)" 		--ldflags "$(LLVM_CROSS_LDFLAGS)" 		--data-root "$(spec2006_data_root)" 		--jobs $(NPROC) 		$(SPEC2006_C_BENCHES)

$(addprefix spec2006-,$(SPEC2006_C_BENCHES)): spec2006-%:
	python3 $(spec2006_builder) 		--root $(topdir) 		--manifest $(spec2006_manifest) 		--mode $(MODE) 		--cc $(toolchain_dest)/bin/clang 		--cflags "$(LLVM_CROSS_CFLAGS_NOWARN) $(spec2006_opt)" 		--ldflags "$(LLVM_CROSS_LDFLAGS)" 		--data-root "$(spec2006_data_root)" 		--jobs $(NPROC) 		$*
