# Benchmark build targets: crypdom-tests, RIPE, Juliet, UnixBench, CoreMark, LMBench

crypdom_tests_dir := $(benchdir)/crypdom-tests
ripebench_srcdir := $(benchdir)/RIPE
ripebench_builddir := $(wrkdir)/ripe/$(MODE)
juliet_srcdir := $(benchdir)/juliet-test-suite-c
juliet_wrkdir := $(wrkdir)/juliet/$(MODE)
unixbench_srcdir := $(benchdir)/unixbench/UnixBench
coremark_srcdir := $(benchdir)/coremark
lmbench_srcdir := $(benchdir)/lmbench

ripebench_install := $(freebsd_bench)/ripebench
juliet_install := $(freebsd_bench)/juliet
unixbench_install := $(freebsd_bench)/unixbench
coremark_install := $(freebsd_bench)/coremark
lmbench_install := $(freebsd_bench)/lmbench

JULIET_SELECTED_CWES ?= \
	CWE415_Double_Free \
	CWE416_Use_After_Free \
	CWE562_Return_of_Stack_Variable_Address

.PHONY: ripebench juliet unixbench coremark lmbench

ripebench: $(ripebench_srcdir)
	mkdir -p $(ripebench_builddir)
	cd $(ripebench_builddir) && $(toolchain_dest)/bin/clang \
		$(LLVM_CROSS_CFLAGS_NOWARN) -O0 -g \
		-fno-stack-protector -fno-omit-frame-pointer -fno-pie \
		$(ripebench_srcdir)/source/ripe_attack_generator.c \
		$(LLVM_CROSS_LDFLAGS) -no-pie \
		-o $(ripebench_builddir)/ripe_attack_generator
	mkdir -p $(ripebench_install)/src $(ripebench_install)/$(MODE)
	cp $(ripebench_builddir)/ripe_attack_generator $(ripebench_install)/$(MODE)/
	cp $(ripebench_srcdir)/ripe-run.sh $(ripebench_install)/$(MODE)/
	chmod 755 $(ripebench_install)/$(MODE)/ripe-run.sh
	cp $(ripebench_srcdir)/source/*.c $(ripebench_srcdir)/source/*.h $(ripebench_install)/src/

juliet: $(juliet_srcdir)
	mkdir -p $(juliet_wrkdir)
	{ \
	  echo 'set(CMAKE_SYSTEM_NAME FreeBSD)'; \
	  echo 'set(CMAKE_SYSTEM_PROCESSOR riscv64)'; \
	  echo 'set(CMAKE_C_COMPILER "$(toolchain_dest)/bin/clang")'; \
	  echo 'set(CMAKE_AR "$(toolchain_dest)/bin/llvm-ar" CACHE FILEPATH "" FORCE)'; \
	  echo 'set(CMAKE_RANLIB "$(toolchain_dest)/bin/llvm-ranlib" CACHE FILEPATH "" FORCE)'; \
	  echo 'set(CMAKE_C_FLAGS_INIT "$(LLVM_CROSS_CFLAGS_NOWARN) -g")'; \
	  echo 'set(CMAKE_EXE_LINKER_FLAGS_INIT "$(LLVM_CROSS_LDFLAGS)")'; \
	  echo 'set(CMAKE_C_COMPILER_FORCED TRUE)'; \
	  echo 'set(CMAKE_CXX_COMPILER_FORCED TRUE)'; \
	  echo 'set(CMAKE_FIND_ROOT_PATH "$(freebsd_rootfs)")'; \
	  echo 'set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)'; \
	  echo 'set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY ONLY)'; \
	  echo 'set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE ONLY)'; \
	} > $(juliet_wrkdir)/toolchain.cmake
	for CWE in $(JULIET_SELECTED_CWES); do \
		CWEDIR=$(juliet_srcdir)/testcases/$$CWE; \
		rm -f "$$CWEDIR/CMakeCache.txt"; \
		cp $(scriptdir)/juliet-CMakeLists.txt $$CWEDIR/CMakeLists.txt; \
		$(CMAKE) -DCMAKE_TOOLCHAIN_FILE=$(juliet_wrkdir)/toolchain.cmake -S $$CWEDIR -B $$CWEDIR || exit 1; \
		$(MAKE) -C $$CWEDIR -j$(NPROC) -k; \
	done
	mkdir -p $(juliet_install)/$(MODE)
	cp -r $(juliet_srcdir)/bin/. $(juliet_install)/$(MODE)/
	cp $(juliet_srcdir)/juliet-run.sh $(juliet_install)/$(MODE)/
	sed -i 's|INPUT_FILE="/tmp/in.txt"|INPUT_FILE="/tmp/in.txt"; touch "$$INPUT_FILE"|' \
		$(juliet_install)/$(MODE)/juliet-run.sh

unixbench: $(unixbench_srcdir)
	$(MAKE) -C $(unixbench_srcdir) clean
	$(MAKE) -C $(unixbench_srcdir) \
		OSNAME=freebsd \
		$(LLVM_CROSS_TOOLCHAIN) \
		CFLAGS="$(filter-out -falign-loops=%,$(LLVM_CROSS_CFLAGS_NOWARN)) $(CRYPDOM_OPT)" \
		LDFLAGS="$(LLVM_CROSS_LDFLAGS)" \
		RAWCFLAGS="$(LLVM_CROSS_RAWCFLAGS)" \
		RAWLDFLAGS="$(LLVM_CROSS_RAWLDFLAGS)"
	mkdir -p $(unixbench_install)/src $(unixbench_install)/$(MODE)
	cp $(unixbench_srcdir)/pgms/* $(unixbench_install)/$(MODE)/
	cp $(unixbench_srcdir)/testdir/sort.src $(unixbench_install)/$(MODE)/
	cp $(unixbench_srcdir)/src/* $(unixbench_install)/src/

coremark: $(coremark_srcdir)
	$(MAKE) -C $(coremark_srcdir) clean
	$(MAKE) -C $(coremark_srcdir) compile \
		PORT_DIR=freebsd NO_LIBRT=1 ITERATIONS=0 REBUILD=1 \
		$(LLVM_CROSS_TOOLCHAIN) \
		XCFLAGS="$(LLVM_CROSS_CFLAGS_NOWARN) $(CRYPDOM_OPT)" \
		LFLAGS_END="$(LLVM_CROSS_LDFLAGS)"
	mkdir -p $(coremark_install)/src $(coremark_install)/$(MODE)
	cp $(coremark_srcdir)/coremark.exe $(coremark_srcdir)/execute.sh $(coremark_install)/$(MODE)/
	cp $(coremark_srcdir)/*.c $(coremark_srcdir)/*.h $(coremark_install)/src/

lmbench: $(lmbench_srcdir)
	$(MAKE) -C $(lmbench_srcdir) clean
	$(MAKE) -C $(lmbench_srcdir) build \
		OS=riscv-FreeBSD \
		$(LLVM_CROSS_TOOLCHAIN) \
		CFLAGS="$(LLVM_CROSS_CFLAGS_NOWARN) $(CRYPDOM_OPT)" \
		LDFLAGS="$(LLVM_CROSS_LDFLAGS)"
	mkdir -p $(lmbench_install)/src $(lmbench_install)/$(MODE)
	cp $(lmbench_srcdir)/bin/riscv-FreeBSD/* $(lmbench_install)/$(MODE)/
	cp $(lmbench_srcdir)/src/*.c $(lmbench_srcdir)/src/*.h $(lmbench_install)/src/
