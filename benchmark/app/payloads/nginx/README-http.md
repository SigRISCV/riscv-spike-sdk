# Nginx single-client HTTP payload

Run from the application mode directory:

```sh
/bin/sh ./workload-http.sh 1000
```

The directory must contain `nginx`, `http-client` and `workload-http.sh`.
The old `workload.sh` is unchanged. This payload does not change shared case
definitions or install/build Nginx.

## Build and stage

From the SDK root, supply an existing **raw** Nginx build record:

```sh
python3 benchmark/app/scripts/build_http_client.py \
  --build-json build/app/stage-services-v2/app/nginx/raw/build.json \
  --output build/app/http-client/http-client \
  --stage-dir YOUR_STAGE/app/nginx/raw \
  --stage-dir YOUR_STAGE/app/nginx/sig
```

`--stage-dir` is repeatable and optional. It copies only `http-client` and
`workload-http.sh`, never Nginx or its build record. Both modes receive the
same raw ELF. The adjacent output `http-client.json` records the command,
source hash and ELF hash. The compiler is the SDK toolchain clang; target,
sysroot, ABI and linker flags come from the supplied raw build record.
Socket ABI boundaries use local `__raw` casts. Sig mode metadata, xsig ISA
and non-lp64d ABI flags are rejected.

## Work and measurement boundaries

- One persistent client process, sequential plain HTTP to 127.0.0.1:8080.
- Every request opens a new TCP connection and requests `Connection: close`.
- Before the 1000 workload requests, one successful readiness/warmup request
  is made by that same client. Connection-refused readiness attempts retry
  at most 30 times, with a one-second sleep; other failures abort.
- Each transaction has a five-second alarm covering connect/send/read to
  EOF. A stalled peer terminates the client; no failed workload request is
  retried. The response buffer is bounded at 8191 bytes.
- Every successful response must have HTTP/1.0 or HTTP/1.1 status 200, exactly
  one Content-Length of 1024, no Transfer-Encoding and exactly 1024 zero
  body bytes. Invalid responses fail the workload, including the probe.
- Server startup, file/config generation, readiness, requests, shutdown and
  cleanup remain inside the caller's end-to-end ROI. No per-request fetch,
  cmp or other subprocess is used.
- `/usr/bin/time -l` measures the server; the wrapper emits
  `APP_SERVER_RSS_KIB <value>` and `APP_OK nginx requests=1000 bytes=1024`.
  The client's diagnostic success line is separate.

## Validation so far

The raw client cross-compiles as a RISC-V FreeBSD 16 executable. Shell syntax
and Python compilation checks pass. A native build (only `__raw` erased and
the test port changed to an unused host port) passed 1000 requests plus the
probe, and rejected bad status, bad length, nonzero body, truncated body,
duplicate Content-Length and Transfer-Encoding. This is not a FreeBSD guest
execution result: image construction and raw/sig QEMU validation remain the
parent workflow's responsibility. No gem5 run was started here.
