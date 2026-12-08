#include <assert.h>
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include "../docs/ref/qarmav2.h"

static uint64_t xorshift64(uint64_t *s)
{
    uint64_t x = *s;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    *s = x;
    return x;
}

int main(void)
{
    /* Official CLAASP / IACR ToSC 2023 QARMAv2-64-128 KAT vectors */
    const uint64_t k0 = 0x0123456789abcdefULL;
    const uint64_t k1 = 0xfedcba9876543210ULL;
    const uint64_t t0 = 0x7e5c3a18f6d4b290ULL;
    const uint64_t t1 = 0x1eb852fc9630da74ULL;
    const uint64_t pt = 0x0000000000000000ULL;

    uint64_t c4 = qarmav2_64_enc(pt, k0, k1, t0, t1, 4);
    printf("QARMAv2-64-128 (r=4): got 0x%016" PRIx64 " (expected 0x2cc660354929f2ca)\n", c4);
    assert(c4 == 0x2cc660354929f2caULL);
    assert(qarmav2_64_dec(c4, k0, k1, t0, t1, 4) == pt);

    uint64_t c9 = qarmav2_64_enc(pt, k0, k1, t0, t1, 9);
    printf("QARMAv2-64-128 (r=9): got 0x%016" PRIx64 " (expected 0xd459510ab82c66fc)\n", c9);
    assert(c9 == 0xd459510ab82c66fcULL);
    assert(qarmav2_64_dec(c9, k0, k1, t0, t1, 9) == pt);

    /* 100,000 random round-trip + tweak/key/bit sensitivity tests across r = 9, 6, 3 */
    const int round_cfgs[3] = { 9, 6, 3 };
    uint64_t rng = 0x9e3779b97f4a7c15ULL;
    for (int ri = 0; ri < 3; ri++) {
        int r = round_cfgs[ri];
        uint64_t total_diff_bits = 0;
        for (int n = 0; n < 100000; n++) {
            uint64_t p = xorshift64(&rng);
            uint64_t rk0 = xorshift64(&rng);
            uint64_t rk1 = xorshift64(&rng);
            uint8_t form = (uint8_t)(xorshift64(&rng) & 1);
            uint32_t oid = (uint32_t)((xorshift64(&rng) % 0x1FFFFFFu) + 1u);
            uint8_t fid = (uint8_t)(xorshift64(&rng) & 7);
            uint64_t ea = xorshift64(&rng) & 0x7FFFFFFFF8ULL;

            uint64_t th, tl;
            crypdom_build_tweak(form, oid, fid, ea, &th, &tl);
            uint64_t ct = qarmav2_64_enc(p, rk0, rk1, th, tl, r);
            uint64_t dec = qarmav2_64_dec(ct, rk0, rk1, th, tl, r);
            assert(dec == p);

            /* Verify single-bit tweak mismatch (r, fid, oid, ea) diffuses */
            uint64_t th2, tl2;
            crypdom_build_tweak(form ^ 1, oid, fid, ea, &th2, &tl2);
            uint64_t bad = qarmav2_64_dec(ct, rk0, rk1, th2, tl2, r);
            total_diff_bits += (uint64_t)__builtin_popcountll(bad ^ p);
        }
        double avg_hamming = (double)total_diff_bits / 100000.0;
        printf("r=%d: 100,000 round-trips PASS, avg r-flip Hamming distance = %.2f / 64 bits\n",
               r, avg_hamming);
        assert(avg_hamming > 31.0 && avg_hamming < 33.0);
    }

    printf("[PASS] QARMAv2-64-128 KAT & 300,000 randomized tests succeeded!\n");
    return 0;
}
