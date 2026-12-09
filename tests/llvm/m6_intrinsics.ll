; CrypDom LLVM IR intrinsics lowering test
target triple = "riscv64-unknown-freebsd16.0"

declare i64 @llvm.riscv.crypdom.lf.d(ptr, i64 immarg)
declare ptr @llvm.riscv.crypdom.lf.c(ptr, i64 immarg)
declare void @llvm.riscv.crypdom.sf.d(i64, ptr, i64 immarg)
declare void @llvm.riscv.crypdom.sf.c(ptr, ptr, i64 immarg)
declare ptr @llvm.riscv.crypdom.setoid(ptr)
declare ptr @llvm.riscv.crypdom.rstoid(ptr)

define i64 @test_crypdom_intrinsics(ptr %base, ptr %slot, i64 %val) {
entry:
  %p1 = call ptr @llvm.riscv.crypdom.setoid(ptr %base)
  %p1_off = getelementptr i8, ptr %p1, i64 16
  call void @llvm.riscv.crypdom.sf.d(i64 %val, ptr %p1_off, i64 0)
  %p2 = call ptr @llvm.riscv.crypdom.setoid(ptr %slot)
  call void @llvm.riscv.crypdom.sf.c(ptr %p1, ptr %p2, i64 2)
  %loaded_p = call ptr @llvm.riscv.crypdom.lf.c(ptr %p2, i64 2)
  %loaded_p_off = getelementptr i8, ptr %loaded_p, i64 16
  %loaded_v = call i64 @llvm.riscv.crypdom.lf.d(ptr %loaded_p_off, i64 0)
  %raw_p = call ptr @llvm.riscv.crypdom.rstoid(ptr %loaded_p)
  %addr_i = ptrtoint ptr %raw_p to i64
  %res = xor i64 %loaded_v, %addr_i
  ret i64 %res
}
