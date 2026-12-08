# Simulator build & run rules: QEMU and gem5 (Atomic / Timing / MinorCPU / O3CPU)

qemu_srcdir := $(srcdir)/qemu
qemu_wrkdir := $(wrkdir)/qemu
qemu := $(toolchain_dest)/bin/qemu-system-riscv64

gem5_srcdir := $(srcdir)/gem5
gem5_wrkdir := $(wrkdir)/gem5
gem5_builddir := $(gem5_wrkdir)/build/RISCV
gem5_bin := $(toolchain_dest)/bin/gem5.opt
gem5_freebsd_config := $(gem5_srcdir)/configs/crypdom/freebsd.py

m5_srcdir := $(gem5_srcdir)/util/m5
m5_wrkdir := $(m5_srcdir)/build
m5_result := $(m5_wrkdir)/riscv/out/m5
m5_cross := $(freebsd_rootfs)/sbin/m5

QEMU_CPU ?= rv64
QEMU_EXTRA_ARGS ?=

GEM5_SCONS ?= $(firstword $(wildcard $(HOME)/miniconda3/envs/gem5-build/bin/scons $(shell which scons 2>/dev/null)))
GEM5_FREEBSD_CPU_TYPE ?= atomic
GEM5_FREEBSD_MEM_SIZE ?= 2GiB
GEM5_FREEBSD_SYS_CLOCK ?= 1GHz
GEM5_FREEBSD_MAX_TICKS ?= 0
GEM5_FREEBSD_ROOT_MOUNTFROM ?= ufs:/dev/ufs/root
GEM5_FREEBSD_ROOTDEVNAME ?= ufs:/dev/ufs/root\nufs:/dev/vtbd0
GEM5_FREEBSD_CHECKPOINT_DIR ?=
GEM5_FREEBSD_RESTORE_CHECKPOINT ?=
GEM5_FREEBSD_READFILE ?=
GEM5_ARGS ?=
GEM5_FREEBSD_KERNEL_ARGS ?=
GEM5_FREEBSD_EXTRA_ARGS ?=
GEM5_OUTDIR ?= $(CURDIR)/m5out

.PHONY: qemu qemu-run qemu-debug qemu-link gem5 cross-m5 gem5-run-freebsd gem5-checkpoint gem5-restore gem5-link

qemu $(qemu): $(qemu_srcdir)
	mkdir -p $(qemu_wrkdir) $(toolchain_dest)
	cd $(qemu_wrkdir) && $(qemu_srcdir)/configure \
		--disable-docs \
		--prefix=$(toolchain_dest) \
		--target-list=riscv64-linux-user,riscv64-softmmu
	$(MAKE) -C $(qemu_wrkdir) -j$(NPROC)
	$(MAKE) -C $(qemu_wrkdir) -j$(NPROC) install
	touch -c $(qemu)

qemu-run: $(qemu) $(fw_jump) $(freebsd_rootfs_img)
	$(qemu) -M virt -cpu $(QEMU_CPU) -m 2048 -nographic -bios $(fw_jump) \
		-kernel $(freebsd_kernel) \
		-append '-s' \
		-drive if=none,file=$(freebsd_rootfs_img),id=rootdisk,format=raw \
		-device virtio-blk-device,drive=rootdisk \
		$(if $(wildcard $(freebsd_bench_img)),-drive if=none,file=$(freebsd_bench_img),id=benchdisk,format=raw -device virtio-blk-device,drive=benchdisk,) \
		-device virtio-rng-pci $(QEMU_EXTRA_ARGS)

qemu-debug: $(qemu) $(fw_jump) $(freebsd_rootfs_img)
	$(qemu) -M virt -cpu $(QEMU_CPU) -m 2048 -nographic -bios $(fw_jump) \
		-kernel $(freebsd_kernel) \
		-drive if=none,file=$(freebsd_rootfs_img),id=rootdisk,format=raw \
		-device virtio-blk-device,drive=rootdisk \
		$(if $(wildcard $(freebsd_bench_img)),-drive if=none,file=$(freebsd_bench_img),id=benchdisk,format=raw -device virtio-blk-device,drive=benchdisk,) \
		-device virtio-rng-pci -S -s $(QEMU_EXTRA_ARGS)

qemu-link: $(gdb_native)
	$(gdb_native) $(freebsd_kernel)

gem5 $(gem5_bin): $(gem5_srcdir)
	mkdir -p $(gem5_wrkdir) $(toolchain_dest)/bin
	cd $(gem5_wrkdir) && $(GEM5_SCONS) -C $(gem5_srcdir) --linker=lld $(gem5_builddir)/gem5.opt -j$(NPROC)
	cp $(gem5_builddir)/gem5.opt $(gem5_bin)
	ln -sf $(gem5_bin) $(toolchain_dest)/bin/gem5

cross-m5 $(m5_cross): $(m5_srcdir) $(toolchain_dest)/bin/clang $(freebsd_distribution_done)
	mkdir -p $(m5_wrkdir)
	cd $(m5_srcdir) && $(GEM5_SCONS) \
		CC='$(toolchain_dest)/bin/clang' \
		CXX='$(toolchain_dest)/bin/clang++' \
		AS='$(toolchain_dest)/bin/clang' \
		AR='$(toolchain_dest)/bin/llvm-ar' \
		LD='$(toolchain_dest)/bin/ld.lld' \
		RANLIB='$(toolchain_dest)/bin/llvm-ranlib' \
		riscv.CCFLAGS='$(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN)' \
		riscv.CXXFLAGS='$(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN)' \
		riscv.ASFLAGS='$(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN)' \
		riscv.LINKFLAGS='$(LLVM_CROSS_RAWLDFLAGS)' \
		build/riscv/out/m5
	mkdir -p $(freebsd_rootfs)/sbin
	cp $(m5_result) $(m5_cross)
	chmod 755 $(m5_cross)
	touch $(freebsd_change_flag)

gem5-run-freebsd: $(gem5_bin) $(fw_jump) $(freebsd_rootfs_img)
	$(gem5_bin) -d $(GEM5_OUTDIR) \
		$(GEM5_ARGS) $(gem5_freebsd_config) \
		--bootloader $(fw_jump) \
		--kernel $(freebsd_kernel) \
		--disk-image $(freebsd_rootfs_img) \
		$(if $(wildcard $(freebsd_bench_img)),--bench-image $(freebsd_bench_img),) \
		--cpu-type $(GEM5_FREEBSD_CPU_TYPE) \
		--sys-clock $(GEM5_FREEBSD_SYS_CLOCK) \
		--mem-size $(GEM5_FREEBSD_MEM_SIZE) \
		--root-mountfrom '$(GEM5_FREEBSD_ROOT_MOUNTFROM)' \
		--rootdevname '$(GEM5_FREEBSD_ROOTDEVNAME)' \
		--checkpoint-dir '$(GEM5_FREEBSD_CHECKPOINT_DIR)' \
		--restore-checkpoint '$(GEM5_FREEBSD_RESTORE_CHECKPOINT)' \
		--readfile '$(GEM5_FREEBSD_READFILE)' \
		--max-ticks $(GEM5_FREEBSD_MAX_TICKS) \
		--kernel-args='$(GEM5_FREEBSD_KERNEL_ARGS)' \
		$(GEM5_FREEBSD_EXTRA_ARGS)

gem5-link:
	python3 $(gem5_srcdir)/util/term/gem5term 3457
