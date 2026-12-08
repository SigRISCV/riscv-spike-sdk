# FreeBSD 16.0 world, kernel, and disk image build rules

freebsd_srcdir := $(srcdir)/freebsd
freebsd_wrkdir := $(wrkdir)/freebsd
freebsd_wrkdir_legacy := $(freebsd_wrkdir)/$(freebsd_srcdir)/riscv.riscv64/tmp/legacy
freebsd_rootfs := $(topdir)/rootfs/freebsd_sysroot
freebsd_rootfs_img := $(freebsd_rootfs).img
freebsd_rootfs_conf := QEMU_MIN
freebsd_kernel_full := $(freebsd_wrkdir)/$(freebsd_srcdir)/riscv.riscv64/sys/$(freebsd_rootfs_conf)/kernel.full
freebsd_kernel := $(freebsd_rootfs)/boot/kernel/kernel
freebsd_usr_local := $(freebsd_rootfs)/usr/local

freebsd_world_done := $(freebsd_wrkdir)/.buildworld.done
freebsd_distribution_done := $(freebsd_wrkdir)/.distribution.done
freebsd_world_metalog := $(freebsd_rootfs)/METALOG.world
freebsd_kernel_metalog := $(freebsd_rootfs)/METALOG.kernel
freebsd_custom_done := $(freebsd_wrkdir)/.custom.done
freebsd_change_flag := $(freebsd_wrkdir)/.change.flag

freebsd_bench := $(topdir)/rootfs/bench
freebsd_bench_img := $(freebsd_bench).img
freebsd_bench_metalog := $(freebsd_wrkdir)/METALOG.bench
freebsd_bench_root_img := $(freebsd_bench).root.img

HOST_CPP ?= $(firstword $(wildcard /usr/bin/clang-cpp-18 /usr/bin/clang-cpp-14 /usr/bin/clang-cpp))

FREEBSD_ENV := MAKEOBJDIRPREFIX=$(freebsd_wrkdir) \
	X_COMPILER_TYPE=clang \
	CC=/usr/bin/clang \
	CXX=/usr/bin/clang++ \
	CPP=$(HOST_CPP) \
	STRIPBIN=/usr/bin/strip \
	XCC=$(toolchain_dest)/bin/clang \
	XCXX=$(toolchain_dest)/bin/clang++ \
	XCPP=$(toolchain_dest)/bin/clang-cpp \
	XLD=$(toolchain_dest)/bin/ld.lld

FREEBSD_TARGET := TARGET=riscv TARGET_ARCH=riscv64 TARGET_CPUTYPE=

FREEBSD_WNO := "-Wno-unterminated-string-initialization -Wno-switch \
	-Wno-cast-function-type-mismatch -Wno-unused -Wno-format -Wno-parentheses \
	-Wno-string-plus-int -Wno-address-of-packed-member -Wno-tautological-pointer-compare \
	-Wno-implicit-enum-enum-cast -Wno-empty-body -Wno-incompatible-pointer-types-discards-qualifiers \
	-Wno-tautological-constant-out-of-range-compare -Wno-uninitialized -Wno-implicit-function-declaration"

FREEBSD_TOOL := LD=$(toolchain_dest)/bin/ld.lld \
	AR=$(toolchain_dest)/bin/llvm-ar \
	NM=$(toolchain_dest)/bin/llvm-nm \
	SIZE=$(toolchain_dest)/bin/llvm-size \
	STRIPBIN=$(toolchain_dest)/bin/llvm-strip \
	STRINGS=$(toolchain_dest)/bin/llvm-strings \
	OBJCOPY=$(toolchain_dest)/bin/llvm-objcopy \
	RANLIB=$(toolchain_dest)/bin/llvm-ranlib \
	LLVM_LINK=$(toolchain_dest)/bin/llvm-link \
	XLD=$(toolchain_dest)/bin/ld.lld \
	XAR=$(toolchain_dest)/bin/llvm-ar \
	XNM=$(toolchain_dest)/bin/llvm-nm \
	XSIZE=$(toolchain_dest)/bin/llvm-size \
	XSTRIPBIN=$(toolchain_dest)/bin/llvm-strip \
	XSTRINGS=$(toolchain_dest)/bin/llvm-strings \
	XOBJCOPY=$(toolchain_dest)/bin/llvm-objcopy \
	XRANLIB=$(toolchain_dest)/bin/llvm-ranlib \
	XLLVM_LINK=$(toolchain_dest)/bin/llvm-link

FREEBSD_OPT := -DDB_FROM_SRC -DI_REALLY_MEAN_NO_CLEAN -DNO_ROOT -DBUILD_WITH_STRICT_TMPPATH -DWITHOUT_EFI \
	-DWITHOUT_CLEAN -DWITH_TESTS -DWITHOUT_INIT_ALL_ZERO -DWITHOUT_INIT_ALL_PATTERN \
	-DWITHOUT_MAN -DWITHOUT_MAIL -DWITH_DISK_IMAGE_TOOLS_BOOTSTRAP -DWITHOUT_PROFILE \
	-DWITHOUT_OFED -DWITH_MALLOC_PRODUCTION -DWITHOUT_GCC -DWITHOUT_CLANG -DWITHOUT_LLD \
	-DWITHOUT_LLDB -DWITHOUT_GCC_BOOTSTRAP -DWITHOUT_CLANG_BOOTSTRAP -DWITHOUT_LLD_BOOTSTRAP \
	-DWITHOUT_LIB32 -DWITH_ELFTOOLCHAIN_BOOTSTRAP -DWITH_TOOLCHAIN -DWITHOUT_BINUTILS_BOOTSTRAP

FREEBSD_ARGS := $(FREEBSD_TARGET) CWARNFLAGS.clang=$(FREEBSD_WNO) $(FREEBSD_TOOL) $(FREEBSD_OPT) -s -de

ifeq ($(CRYPDOM_ENABLE_KERNEL),1)
FREEBSD_KERNEL_EXTRA := CONF_CFLAGS="-DCRYPDOM" MACHINE_CPU=crypdom
else
FREEBSD_KERNEL_EXTRA :=
endif

.PHONY: buildworld buildkernel installworld installkernel distribution freebsd-all disk-image bench-image

buildworld $(freebsd_world_done): $(freebsd_srcdir) $(toolchain_dest)/bin/clang
	mkdir -p $(freebsd_wrkdir)
	rm -f $(freebsd_world_done)
	cd $(freebsd_srcdir) && env $(FREEBSD_ENV) \
		nice $(freebsd_srcdir)/tools/build/make.py -j$(NPROC) buildworld $(FREEBSD_ARGS)
	touch $(freebsd_world_done) $(freebsd_change_flag)

buildkernel $(freebsd_kernel_full): $(freebsd_world_done) $(confdir)/$(freebsd_rootfs_conf) $(toolchain_dest)/bin/clang
	rm -f $(freebsd_kernel_full)
	cp $(confdir)/$(freebsd_rootfs_conf) $(freebsd_srcdir)/sys/riscv/conf/$(freebsd_rootfs_conf)
	cd $(freebsd_srcdir) && env $(FREEBSD_ENV) \
		nice $(freebsd_srcdir)/tools/build/make.py -j$(NPROC) buildkernel \
		'KERNCONF=$(freebsd_rootfs_conf)' DEBUG=-g $(FREEBSD_ARGS) $(FREEBSD_KERNEL_EXTRA)
	touch $(freebsd_change_flag)

installworld $(freebsd_world_metalog): $(freebsd_world_done)
	mkdir -p $(freebsd_rootfs)
	rm -f $(freebsd_rootfs)/METALOG.world
	cd $(freebsd_srcdir) && env $(FREEBSD_ENV) \
		DESTDIR=$(freebsd_rootfs) METALOG=$(freebsd_rootfs)/METALOG.world \
		nice $(freebsd_srcdir)/tools/build/make.py -j$(NPROC) installworld \
		$(FREEBSD_ARGS) DESTDIR=$(freebsd_rootfs)
	touch $(freebsd_change_flag)

installkernel $(freebsd_kernel_metalog): $(freebsd_kernel_full)
	mkdir -p $(freebsd_rootfs)
	rm -f $(freebsd_rootfs)/METALOG.kernel
	cd $(freebsd_srcdir) && env $(FREEBSD_ENV) \
		DESTDIR=$(freebsd_rootfs) METALOG=$(freebsd_rootfs)/METALOG.kernel \
		nice $(freebsd_srcdir)/tools/build/make.py -j$(NPROC) installkernel \
		'KERNCONF=$(freebsd_rootfs_conf)' DEBUG=-g $(FREEBSD_ARGS) DESTDIR=$(freebsd_rootfs)
	touch $(freebsd_change_flag)

distribution $(freebsd_distribution_done): $(freebsd_kernel_metalog) $(freebsd_world_metalog)
	rm -f $(freebsd_distribution_done)
	cd $(freebsd_srcdir) && env $(FREEBSD_ENV) \
		DESTDIR=$(freebsd_rootfs) METALOG=$(freebsd_rootfs)/METALOG.world \
		nice $(freebsd_srcdir)/tools/build/make.py -j$(NPROC) distribution \
		$(FREEBSD_ARGS) DESTDIR=$(freebsd_rootfs)
	touch $(freebsd_distribution_done) $(freebsd_change_flag)

freebsd-all: buildworld buildkernel installworld installkernel distribution

$(freebsd_custom_done): $(freebsd_distribution_done)
	grep -qxF 'export LD_LIBRARY_PATH=/usr/local/lib:$$LD_LIBRARY_PATH' \
		$(freebsd_rootfs)/root/.shrc || \
		echo 'export LD_LIBRARY_PATH=/usr/local/lib:$$LD_LIBRARY_PATH' >> $(freebsd_rootfs)/root/.shrc
	touch $(freebsd_custom_done) $(freebsd_change_flag)

disk-image $(freebsd_rootfs_img): $(freebsd_distribution_done) $(freebsd_world_metalog) $(freebsd_kernel_metalog) $(freebsd_change_flag) $(freebsd_custom_done)
	cp -r $(confdir)/freebsd_conf/* $(freebsd_rootfs)
	if [ -d $(freebsd_rootfs)/usr/local/bin ]; then chmod 755 $(freebsd_rootfs)/usr/local/bin/*; fi
	mkdir -p $(freebsd_rootfs)/bench
	touch $(freebsd_rootfs)/fastboot
	python3 $(scriptdir)/get_mainfest.py $(freebsd_rootfs) $(freebsd_wrkdir)/METALOG.custom
	cd $(freebsd_rootfs) && $(freebsd_wrkdir_legacy)/bin/makefs -t ffs \
		-o version=2,label=root -o softupdates=1 -Z -b 2g -f 200k -R 4m -M 256m \
		-B le -N $(freebsd_rootfs)/etc \
		$(freebsd_rootfs).root.img $(freebsd_wrkdir)/METALOG.custom
	cd $(freebsd_rootfs) && $(freebsd_wrkdir_legacy)/bin/mkimg -s gpt \
		-p freebsd-ufs:=$(freebsd_rootfs).root.img \
		-p freebsd-swap/swap::2G \
		-o $(freebsd_rootfs_img)
	rm -f $(freebsd_rootfs).root.img
	$(toolchain_dest)/bin/qemu-img info $(freebsd_rootfs_img)

bench-image $(freebsd_bench_img):
	mkdir -p $(freebsd_bench)
	python3 $(scriptdir)/get_mainfest.py $(freebsd_bench) $(freebsd_bench_metalog)
	cd $(freebsd_bench) && $(freebsd_wrkdir_legacy)/bin/makefs -t ffs \
		-o version=2,label=bench -o softupdates=1 -Z -b 1g -f 128k -R 4m -M 128m \
		-B le -N $(freebsd_rootfs)/etc \
		$(freebsd_bench_root_img) $(freebsd_bench_metalog)
	cd $(freebsd_bench) && $(freebsd_wrkdir_legacy)/bin/mkimg -s gpt \
		-p freebsd-ufs:=$(freebsd_bench_root_img) \
		-o $(freebsd_bench_img)
	rm -f $(freebsd_bench_root_img)
	$(toolchain_dest)/bin/qemu-img info $(freebsd_bench_img)
