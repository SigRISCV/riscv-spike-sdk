CRYPDOM_FID_BITS ?= 3
# Toolchain build rules: LLVM/Clang/LLD, OpenSBI, GDB (native & cross)

llvm_srcdir := $(srcdir)/llvm-project
llvm_wrkdir := $(wrkdir)/llvm-project
llvm_debug_wrkdir := $(wrkdir)/llvm-project-debug
llvm_sysroot := $(toolchain_dest)/sysroot
LLVM_BUILD_TYPE ?= Release
LLVM_JOBS ?= $(NPROC)

opensbi_srcdir := $(srcdir)/opensbi
opensbi_wrkdir := $(wrkdir)/opensbi
fw_jump := $(opensbi_wrkdir)/platform/generic/firmware/fw_jump.elf

gmp_srcdir := $(srcdir)/cross/gmp
gmp_wrkdir := $(wrkdir)/gmp
gmp_lib := $(freebsd_usr_local)/lib/libgmp.so

mpfr_srcdir := $(srcdir)/cross/mpfr
mpfr_wrkdir := $(wrkdir)/mpfr
mpfr_lib := $(freebsd_usr_local)/lib/libmpfr.so

gdb_srcdir := $(srcdir)/gdb
gdb_native_wrkdir := $(wrkdir)/gdb-native
gdb_cross_wrkdir := $(wrkdir)/gdb-cross
gdb_native := $(toolchain_dest)/bin/gdb
gdb_cross := $(freebsd_usr_local)/bin/gdb

.PHONY: llvm llvm-debug libcrypdom fw_image gdb-native gmp-cross mpfr-cross gdb-cross

llvm $(toolchain_dest)/bin/clang: $(llvm_srcdir)
	mkdir -p $(llvm_wrkdir) $(toolchain_dest)
	cd $(llvm_wrkdir) && $(CMAKE) -G Ninja \
		-DLLVM_ENABLE_PROJECTS="clang;lld" \
		-DCMAKE_BUILD_TYPE:String=$(LLVM_BUILD_TYPE) \
		-DLLVM_ENABLE_ASSERTIONS=True \
		-DLLVM_USE_SPLIT_DWARF=True \
		-DLLVM_OPTIMIZED_TABLEGEN=True \
		-DCMAKE_INSTALL_PREFIX=$(toolchain_dest) \
		-DLLVM_DEFAULT_TARGET_TRIPLE=riscv64-unknown-freebsd16 \
		-DLLVM_TARGETS_TO_BUILD="RISCV" \
		-DDEFAULT_SYSROOT=$(llvm_sysroot) \
		-DLLVM_USE_LINKER=lld \
		$(llvm_srcdir)/llvm
	$(CMAKE) --build $(llvm_wrkdir) -j$(LLVM_JOBS) --target install

llvm-debug: $(llvm_srcdir)
	mkdir -p $(llvm_debug_wrkdir) $(toolchain_dest)
	cd $(llvm_debug_wrkdir) && $(CMAKE) -G Ninja \
		-DLLVM_ENABLE_PROJECTS="clang;lld" \
		-DCMAKE_BUILD_TYPE:String=Debug \
		-DLLVM_ENABLE_ASSERTIONS=True \
		-DLLVM_USE_SPLIT_DWARF=False \
		-DLLVM_OPTIMIZED_TABLEGEN=False \
		-DCMAKE_INSTALL_PREFIX=$(toolchain_dest) \
		-DLLVM_DEFAULT_TARGET_TRIPLE=riscv64-unknown-freebsd16 \
		-DLLVM_TARGETS_TO_BUILD="RISCV" \
		-DDEFAULT_SYSROOT=$(llvm_sysroot) \
		-DLLVM_USE_LINKER=lld \
		$(llvm_srcdir)/llvm
	$(CMAKE) --build $(llvm_debug_wrkdir) -j$(LLVM_JOBS) --target install

ifeq ($(CRYPDOM_ENABLE_OPENSBI),1)
OPENSBI_EXTRA_ARGS := CRYPDOM=y \
	firmware-cflags-y="-Wno-error=incompatible-pointer-types-discards-qualifiers"
else
OPENSBI_EXTRA_ARGS := \
	firmware-cflags-y="-Wno-error=incompatible-pointer-types-discards-qualifiers"
endif

fw_image $(fw_jump): $(opensbi_srcdir) $(toolchain_dest)/bin/clang
	mkdir -p $(opensbi_wrkdir)
	$(MAKE) -C $(opensbi_srcdir) -j$(NPROC) \
		FW_TEXT_START=0x80000000 \
		PLATFORM=generic O=$(opensbi_wrkdir) \
		CROSS_COMPILE=riscv64-unknown-freebsd16- \
		LLVM=$(toolchain_dest)/bin/ \
		$(OPENSBI_EXTRA_ARGS)

gdb-native $(gdb_native): $(gdb_srcdir)
	mkdir -p $(gdb_native_wrkdir)
	cd $(gdb_native_wrkdir) && $(gdb_srcdir)/configure \
		--disable-nls --enable-tui --disable-ld --disable-libstdcxx \
		--disable-gold --disable-sim --disable-werror \
		--enable-64-bit-bfd --without-gnu-as \
		--prefix=$(toolchain_dest) \
		--enable-targets=all \
		CC=/usr/bin/clang CXX=/usr/bin/clang++ \
		CFLAGS='-O2 -fcommon' CXXFLAGS='-O2 -fcommon' \
		LDFLAGS='-latomic'
	$(MAKE) -C $(gdb_native_wrkdir) -j$(NPROC) all-gdb all-binutils all-ld
	$(MAKE) -C $(gdb_native_wrkdir) install-gdb

LLVM_CROSS_TOOLCHAIN := CC=$(toolchain_dest)/bin/clang \
	AS=$(toolchain_dest)/bin/clang \
	CXX=$(toolchain_dest)/bin/clang++ \
	LD=$(toolchain_dest)/bin/ld.lld \
	AR=$(toolchain_dest)/bin/llvm-ar \
	NM=$(toolchain_dest)/bin/llvm-nm \
	OBJCOPY=$(toolchain_dest)/bin/llvm-objcopy \
	OBJDUMP=$(toolchain_dest)/bin/llvm-objdump \
	READELF=$(toolchain_dest)/bin/llvm-readelf \
	STRIP=$(toolchain_dest)/bin/llvm-strip \
	RANLIB=$(toolchain_dest)/bin/llvm-ranlib

LLVM_CROSS_BASE_CFLAGS := -target riscv64-unknown-freebsd16 \
	--sysroot=$(freebsd_rootfs) -B$(toolchain_dest)/bin \
	-mno-relax -menable-experimental-extensions

LLVM_CROSS_RAWCFLAGS := $(LLVM_CROSS_BASE_CFLAGS) -march=$(RAW_ISA) -mabi=$(RAW_ABI)
LLVM_CROSS_RAWLDFLAGS := $(LLVM_CROSS_RAWCFLAGS) -fuse-ld=lld --ld-path=$(toolchain_dest)/bin/ld.lld

ifeq ($(MODE),raw)
LLVM_CROSS_CFLAGS := $(LLVM_CROSS_RAWCFLAGS)
else ifeq ($(MODE),crypdom)
LLVM_CROSS_CFLAGS := $(LLVM_CROSS_BASE_CFLAGS) -march=$(CRYPDOM_ISA) -mabi=$(CRYPDOM_ABI) \
	-mcrypdom \
	-mcrypdom-spill=$(CRYPDOM_SPILL) \
	-mcrypdom-protect-data=$(CRYPDOM_PROTECT_DATA) \
	-mcrypdom-fid-mode=$(CRYPDOM_FID_MODE) \
	-mllvm -crypdom-fid-bits=$(CRYPDOM_FID_BITS)
else
$(error "Unknown MODE $(MODE), expected raw or crypdom")
endif

LLVM_CROSS_NOWARN := -Wno-error=unused-command-line-argument \
	-Wno-error=implicit-function-declaration -Wno-error=format \
	-Wno-error=incompatible-pointer-types -Wno-error=pass-failed \
	-Wno-error=undefined-internal -Wno-unused-command-line-argument \
	-Wno-error=incompatible-pointer-types-discards-qualifiers \
	-Wno-error

CRYPDOM_ALIGN_FLAGS ?= -falign-functions=32 -falign-loops=32
CRYPDOM_SCHED_FLAGS ?=
LLVM_CROSS_CFLAGS_NOWARN := $(LLVM_CROSS_CFLAGS) $(CRYPDOM_ALIGN_FLAGS) $(CRYPDOM_SCHED_FLAGS) $(LLVM_CROSS_NOWARN)
LLVM_CROSS_LDFLAGS := $(LLVM_CROSS_CFLAGS) -fuse-ld=lld --ld-path=$(toolchain_dest)/bin/ld.lld

LLVM_CROSS_TARGET := --prefix=$(freebsd_usr_local) \
	--host=riscv64-unknown-freebsd16 \
	--target=riscv64-unknown-freebsd16 \
	--build=x86_64-pc-linux-gnu

LLVM_CROSS_COMPILE_ARGS := CC='$(toolchain_dest)/bin/clang $(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_RAWLDFLAGS)' \
	CXX='$(toolchain_dest)/bin/clang++ $(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_RAWLDFLAGS)' \
	CPP='$(toolchain_dest)/bin/clang-cpp $(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_RAWLDFLAGS)' \
	CFLAGS='$(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN)' \
	CXXFLAGS='$(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN)' \
	LDFLAGS='$(LLVM_CROSS_RAWLDFLAGS)'

libcrypdom_srcdir := $(topdir)/runtime/libcrypdom
libcrypdom_wrkdir := $(wrkdir)/libcrypdom
libcrypdom_lib = $(freebsd_rootfs)/usr/lib/libcrypdom.a
libcrypdom_fidoff_lib = $(freebsd_rootfs)/usr/lib/libcrypdom_fidoff.a

libcrypdom: $(wildcard $(libcrypdom_srcdir)/*.c) $(toolchain_dest)/bin/clang
	mkdir -p $(libcrypdom_wrkdir) $(libcrypdom_wrkdir)/fidoff $(freebsd_rootfs)/usr/lib
	for f in crypdom_rt environ_rt exec_wrap qsort bsearch getopt pthread_wrap vprintf_wrap strto_wrap setjmp_wrap; do \
		$(toolchain_dest)/bin/clang --target=riscv64-unknown-freebsd16.0 \
			--sysroot=$(freebsd_rootfs) -mcrypdom -mllvm -crypdom-fid-bits=$(CRYPDOM_FID_BITS) -O2 -Wall -Wextra \
			-c $(libcrypdom_srcdir)/$$f.c -o $(libcrypdom_wrkdir)/$$f.o; \
		$(toolchain_dest)/bin/clang --target=riscv64-unknown-freebsd16.0 \
			--sysroot=$(freebsd_rootfs) -mcrypdom -mcrypdom-fid-mode=off -O2 -Wall -Wextra \
			-c $(libcrypdom_srcdir)/$$f.c -o $(libcrypdom_wrkdir)/fidoff/$$f.o; \
	done
	rm -f $(libcrypdom_lib) $(libcrypdom_fidoff_lib)
	$(toolchain_dest)/bin/llvm-ar rcs $(libcrypdom_lib) \
		$(libcrypdom_wrkdir)/crypdom_rt.o \
		$(libcrypdom_wrkdir)/qsort.o \
		$(libcrypdom_wrkdir)/bsearch.o \
		$(libcrypdom_wrkdir)/getopt.o \
		$(libcrypdom_wrkdir)/pthread_wrap.o \
		$(libcrypdom_wrkdir)/vprintf_wrap.o \
	$(libcrypdom_wrkdir)/strto_wrap.o \
		$(libcrypdom_wrkdir)/setjmp_wrap.o \
		$(libcrypdom_wrkdir)/environ_rt.o \
		$(libcrypdom_wrkdir)/exec_wrap.o
	$(toolchain_dest)/bin/llvm-ar rcs $(libcrypdom_fidoff_lib) \
		$(libcrypdom_wrkdir)/fidoff/crypdom_rt.o \
		$(libcrypdom_wrkdir)/fidoff/qsort.o \
		$(libcrypdom_wrkdir)/fidoff/bsearch.o \
		$(libcrypdom_wrkdir)/fidoff/getopt.o \
		$(libcrypdom_wrkdir)/fidoff/pthread_wrap.o \
		$(libcrypdom_wrkdir)/fidoff/vprintf_wrap.o \
	$(libcrypdom_wrkdir)/fidoff/strto_wrap.o \
		$(libcrypdom_wrkdir)/fidoff/setjmp_wrap.o \
		$(libcrypdom_wrkdir)/fidoff/environ_rt.o \
		$(libcrypdom_wrkdir)/fidoff/exec_wrap.o
	touch $(freebsd_change_flag)

gmp-cross $(gmp_lib): $(gmp_srcdir) $(freebsd_distribution_done)
	mkdir -p $(gmp_wrkdir)
	cd $(gmp_srcdir) && ./.bootstrap
	cd $(gmp_wrkdir) && $(gmp_srcdir)/configure $(LLVM_CROSS_TARGET) $(LLVM_CROSS_TOOLCHAIN) $(LLVM_CROSS_COMPILE_ARGS)
	$(MAKE) -C $(gmp_wrkdir) -j$(NPROC)
	$(MAKE) -C $(gmp_wrkdir) install
	touch $(freebsd_change_flag)

mpfr-cross $(mpfr_lib): $(mpfr_srcdir) $(gmp_lib)
	mkdir -p $(mpfr_wrkdir)
	cd $(mpfr_srcdir) && ./autogen.sh
	cd $(mpfr_wrkdir) && $(mpfr_srcdir)/configure --with-gmp=$(freebsd_usr_local) $(LLVM_CROSS_TARGET) $(LLVM_CROSS_TOOLCHAIN) $(LLVM_CROSS_COMPILE_ARGS)
	$(MAKE) -C $(mpfr_wrkdir) -j$(NPROC)
	$(MAKE) -C $(mpfr_wrkdir) install
	touch $(freebsd_change_flag)

GDB_CROSS_CFLAGS := $(LLVM_CROSS_RAWCFLAGS) $(LLVM_CROSS_NOWARN) -O2 -fcommon -DRL_NO_COMPAT -DLIBICONV_PLUG

gdb-cross $(gdb_cross): $(gdb_srcdir) $(gmp_lib) $(mpfr_lib)
	mkdir -p $(gdb_cross_wrkdir)
	cd $(gdb_cross_wrkdir) && $(gdb_srcdir)/configure \
		--with-gmp=$(freebsd_usr_local) --with-mpfr=$(freebsd_usr_local) \
		--disable-shared --disable-nls --disable-libstdcxx --enable-tui \
		--disable-ld --disable-gold --disable-sim --enable-64-bit-bfd --without-gnu-as \
		--enable-targets=all --without-python --without-expat --without-libunwind-ia64 \
		$(LLVM_CROSS_TARGET) $(LLVM_CROSS_TOOLCHAIN) \
		CC='$(toolchain_dest)/bin/clang $(GDB_CROSS_CFLAGS)' \
		CXX='$(toolchain_dest)/bin/clang++ $(GDB_CROSS_CFLAGS)' \
		CPP='$(toolchain_dest)/bin/clang-cpp $(GDB_CROSS_CFLAGS)' \
		CFLAGS='$(GDB_CROSS_CFLAGS)' CXXFLAGS='$(GDB_CROSS_CFLAGS)' \
		LDFLAGS='-lelf -lmd $(LLVM_CROSS_RAWLDFLAGS)'
	$(MAKE) -C $(gdb_cross_wrkdir) -j$(NPROC) all-gdb all-binutils all-ld
	$(MAKE) -C $(gdb_cross_wrkdir) install-gdb
	touch $(freebsd_change_flag)
