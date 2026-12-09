# CrypDom Full-Stack SDK Makefile
# Modes: MODE=raw (baseline) | MODE=crypdom (CrypDom protected)

MODE ?= raw
CRYPDOM_SPILL ?= ptr-only
CRYPDOM_PROTECT_DATA ?= rand-only
CRYPDOM_FID_MODE ?= role
CRYPDOM_OPT ?= -O2 -g
CRYPDOM_ENABLE_KERNEL ?= 1
CRYPDOM_ENABLE_OPENSBI ?= 1

RISCV ?= $(CURDIR)/toolchain
PATH := $(RISCV)/bin:$(PATH)

topdir := $(dir $(realpath $(lastword $(MAKEFILE_LIST))))
topdir := $(topdir:/=)
srcdir := $(topdir)/repo
confdir := $(topdir)/conf
wrkdir := $(CURDIR)/build
scriptdir := $(topdir)/scripts
benchdir := $(topdir)/benchmark
toolchain_dest := $(CURDIR)/toolchain
freebsd_rootfs := $(topdir)/rootfs/freebsd_sysroot

RAW_ISA := rv64imafdc_zifencei_zicsr
RAW_ABI := lp64d
CRYPDOM_ISA := rv64imafdc_zifencei_zicsr_xcrypdom0p1
CRYPDOM_ABI := lp64d

NPROC ?= $(shell nproc)
CMAKE ?= cmake

include $(topdir)/mk/toolchain.mk
include $(topdir)/mk/freebsd.mk
include $(topdir)/mk/simulators.mk
include $(topdir)/mk/benchmarks.mk
include $(topdir)/mk/spec2006.mk

.PHONY: help clean mrproper
help:
	@echo "CrypDom SDK targets:"
	@echo "  Toolchain : llvm, llvm-debug, gdb-native, gdb-cross"
	@echo "  Firmware  : fw_image (OpenSBI)"
	@echo "  OS        : buildworld, buildkernel, installworld, installkernel, distribution, freebsd-all, disk-image, bench-image"
	@echo "  Simulators: qemu, qemu-run, qemu-debug, gem5, gem5-run-freebsd, gem5-checkpoint, gem5-restore"
	@echo "  Benchmarks: crypdom-tests, ripebench, juliet, unixbench, coremark, lmbench"
	@echo "  Variables : MODE={raw|crypdom} CRYPDOM_SPILL={ptr-only|all} CRYPDOM_PROTECT_DATA={rand-only|all-64bit} CRYPDOM_FID_MODE={role|per-field|off}"

clean:
	rm -rf -- $(wrkdir)

mrproper:
	rm -rf -- $(wrkdir) $(toolchain_dest) $(topdir)/rootfs
