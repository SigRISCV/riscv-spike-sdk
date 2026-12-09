/*
 * CrypDom Early Performance Canary Benchmark (M10)
 * Exercises 4 representative micro-kernels:
 *   1. Pointer-chasing linked list traversal (heap pointer heavy -> LF.C/SF.C)
 *   2. Binary search tree insert + lookup (struct fields + pointers -> LF.C/SF.C/LF.D/SF.D)
 *   3. Recursive Tower of Hanoi (callee-saved frames -> CALLEESAVE/CALLEERESTORE)
 *   4. Dense integer array/matrix multiply-accumulate (compute + data loads)
 *
 * Prints a deterministic checksum so Baseline vs CrypDom output parity is verified.
 */
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

typedef struct ListNode {
    struct ListNode *next;
    uint64_t key;
    uint64_t val;
} ListNode;

typedef struct TreeNode {
    struct TreeNode *left;
    struct TreeNode *right;
    uint64_t key;
    uint64_t payload;
} TreeNode;

static uint64_t rng_state = 0x123456789abcdef1ULL;
static uint64_t xorshift64(void) {
    uint64_t x = rng_state;
    x ^= x << 13;
    x ^= x >> 7;
    x ^= x << 17;
    rng_state = x;
    return x;
}

__attribute__((noinline))
static uint64_t bench_linked_list(int n, int rounds) {
    ListNode *nodes = (ListNode *)calloc((size_t)n, sizeof(ListNode));
    if (!nodes) return 0;
    for (int i = 0; i < n; ++i) {
        nodes[i].key = (uint64_t)(i * 2654435761ULL);
        nodes[i].val = (uint64_t)(i ^ 0x5a5a);
        nodes[i].next = (i + 1 < n) ? &nodes[i + 1] : NULL;
    }
    /* Shuffle links in-place via Fisher-Yates order array */
    int *perm = (int *)malloc((size_t)n * sizeof(int));
    for (int i = 0; i < n; ++i) perm[i] = i;
    for (int i = n - 1; i > 0; --i) {
        int j = (int)(xorshift64() % (uint64_t)(i + 1));
        int tmp = perm[i];
        perm[i] = perm[j];
        perm[j] = tmp;
    }
    for (int i = 0; i < n - 1; ++i) {
        nodes[perm[i]].next = &nodes[perm[i + 1]];
    }
    nodes[perm[n - 1]].next = NULL;
    ListNode *head = &nodes[perm[0]];

    uint64_t sum = 0;
    for (int r = 0; r < rounds; ++r) {
        for (ListNode *p = head; p != NULL; p = p->next) {
            sum = (sum * 1315423911ULL) ^ (p->key + p->val);
            p->val += 1;
        }
    }
    free(perm);
    free(nodes);
    return sum;
}

__attribute__((noinline))
static TreeNode *bst_insert(TreeNode *root, TreeNode *node) {
    if (!root) return node;
    TreeNode *cur = root;
    while (1) {
        if (node->key < cur->key) {
            if (!cur->left) { cur->left = node; break; }
            cur = cur->left;
        } else {
            if (!cur->right) { cur->right = node; break; }
            cur = cur->right;
        }
    }
    return root;
}

__attribute__((noinline))
static uint64_t bst_lookup(TreeNode *root, uint64_t key) {
    TreeNode *cur = root;
    while (cur) {
        if (key == cur->key) return cur->payload;
        cur = (key < cur->key) ? cur->left : cur->right;
    }
    return 0;
}

__attribute__((noinline))
static uint64_t bench_bst(int n) {
    TreeNode *pool = (TreeNode *)calloc((size_t)n, sizeof(TreeNode));
    uint64_t *keys = (uint64_t *)malloc((size_t)n * sizeof(uint64_t));
    if (!pool || !keys) return 0;
    TreeNode *root = NULL;
    for (int i = 0; i < n; ++i) {
        uint64_t k = xorshift64();
        keys[i] = k;
        pool[i].key = k;
        pool[i].payload = k ^ 0xdeadbeefULL;
        root = bst_insert(root, &pool[i]);
    }
    uint64_t acc = 0;
    for (int r = 0; r < 4; ++r) {
        for (int i = 0; i < n; ++i) {
            acc ^= bst_lookup(root, keys[(i * 7 + r) % n]);
        }
    }
    free(keys);
    free(pool);
    return acc;
}

__attribute__((noinline))
static uint64_t hanoi(int n, int from, int to, int aux, uint64_t *moves) {
    if (n == 0) return 0;
    uint64_t s = hanoi(n - 1, from, aux, to, moves);
    *moves += 1;
    s += (uint64_t)((from << 4) | to) + *moves;
    s += hanoi(n - 1, aux, to, from, moves);
    return s;
}

__attribute__((noinline))
static uint64_t bench_matmul(int n) {
    uint64_t *a = (uint64_t *)malloc((size_t)(n * n) * sizeof(uint64_t));
    uint64_t *b = (uint64_t *)malloc((size_t)(n * n) * sizeof(uint64_t));
    uint64_t *c = (uint64_t *)calloc((size_t)(n * n), sizeof(uint64_t));
    for (int i = 0; i < n * n; ++i) {
        a[i] = (uint64_t)(i + 3);
        b[i] = (uint64_t)((i * 5) ^ 17);
    }
    for (int i = 0; i < n; ++i) {
        for (int k = 0; k < n; ++k) {
            uint64_t aik = a[i * n + k];
            for (int j = 0; j < n; ++j) {
                c[i * n + j] += aik * b[k * n + j];
            }
        }
    }
    uint64_t sum = 0;
    for (int i = 0; i < n * n; ++i) sum ^= c[i] + (uint64_t)i;
    free(a);
    free(b);
    free(c);
    return sum;
}

int main(void) {
    uint64_t c1 = bench_linked_list(512, 8);
    uint64_t c2 = bench_bst(512);
    uint64_t moves = 0;
    uint64_t c3 = hanoi(13, 1, 3, 2, &moves);
    uint64_t c4 = bench_matmul(32);
    uint64_t total = c1 ^ c2 ^ c3 ^ c4 ^ moves;
    printf("CANARY_RESULT list=%016llx bst=%016llx hanoi=%016llx matmul=%016llx total=%016llx\n",
           (unsigned long long)c1, (unsigned long long)c2,
           (unsigned long long)c3, (unsigned long long)c4,
           (unsigned long long)total);
    return 0;
}
