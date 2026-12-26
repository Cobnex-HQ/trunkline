// Standalone scanner regression check. Pass an Annex B stream for timings.
#include "../../Engines/Client/TrunklineAnnexB.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>

static const uint8_t *reference(const uint8_t *p, const uint8_t *end) {
    while (p < end) {
        const uint8_t *q = memchr(p, 1, (size_t)(end - p));
        if (!q || (!q[-1] && !q[-2])) return q;
        p = q + 1;
    }
    return NULL;
}

static void check(const uint8_t *bytes, size_t size) {
    const uint8_t *end = bytes + size;
    for (const uint8_t *p = bytes + 2; p < end;) {
        const uint8_t *actual = TrunklineAnnexBOne(p, end);
        assert(actual == reference(p, end));
        if (!actual) return;
        p = actual + 1;
    }
}

static uint64_t measure(const uint8_t *bytes, size_t size, int optimized) {
    uint64_t hash = 0;
    const uint8_t *end = bytes + size;
    for (int pass = 0; pass < 6; pass++) {
        for (const uint8_t *p = bytes + 2; p < end;) {
            const uint8_t *q = optimized ? TrunklineAnnexBOne(p, end) : reference(p, end);
            if (!q) break;
            hash = hash * 33 + (uint64_t)(q - bytes);
            p = q + 1;
        }
    }
    return hash;
}

int main(int argc, char **argv) {
    srand(125);
    for (int trial = 0; trial < 100000; trial++) {
        size_t size = 3 + rand() % 1024, offset = trial % 32;
        uint8_t *storage = malloc(size + offset);
        assert(storage);
        uint8_t *input = storage + offset;
        for (size_t i = 0; i < size; i++) input[i] = rand() % (trial % 2 ? 4 : 256);
        check(input, size);
        free(storage);
    }
    puts("100000 randomized buffers matched");
    if (argc == 1) return 0;
    FILE *file = fopen(argv[1], "rb");
    if (!file || fseek(file, 0, SEEK_END)) return 1;
    long length = ftell(file);
    if (length < 3) return 1;
    rewind(file);
    size_t size = (size_t)length;
    uint8_t *bytes = malloc(size);
    if (!bytes || fread(bytes, 1, size, file) != size) return 1;
    fclose(file);
    check(bytes, size);
    uint64_t expected = measure(bytes, size, 0);
    for (int round = 0; round < 14; round++) {
        int optimized = (round + round / 2) % 2;
        clock_t start = clock();
        uint64_t result = measure(bytes, size, optimized);
        double ms = 1000.0 * (clock() - start) / CLOCKS_PER_SEC;
        assert(result == expected);
        if (round >= 2) printf("%s %.3f ms\n", optimized ? "current" : "previous", ms);
    }
    free(bytes);
    return 0;
}
