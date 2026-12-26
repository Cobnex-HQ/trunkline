// Compile with clang -std=c11 -pthread -fsanitize=thread to check the
// production SDL/Opus ring with different producer and consumer chunk sizes.
#include "../../Apps/iOS/Features/Desktop/Engine/TrunklinePlayback.h"
#include <assert.h>
#include <pthread.h>
#include <stdio.h>

enum { packets = 100000, bytes = 960 };
static TLPCM q;

static void *produce(void *unused) {
    (void)unused;
    unsigned char packet[bytes];
    for (unsigned i = 0; i < packets; ++i) {
        for (unsigned j = 0; j < bytes; ++j) packet[j] = (unsigned char)(i * bytes + j);
        while (!TLWrite(&q, packet, sizeof packet)) {}
    }
    return NULL;
}

int main(void) {
    pthread_t thread;
    TLReset(&q, bytes * 8);
    assert(pthread_create(&thread, NULL, produce, NULL) == 0);
    unsigned char callback[1024];
    unsigned consumed = 0;
    while (consumed < packets * bytes) {
        unsigned actual = TLRead(&q, callback, sizeof callback);
        for (unsigned j = 0; j < actual; ++j)
            assert(callback[j] == (unsigned char)(consumed + j));
        for (unsigned j = actual; j < sizeof callback; ++j) assert(callback[j] == 0);
        consumed += actual;
    }
    assert(pthread_join(thread, NULL) == 0);
    assert(consumed == packets * bytes);
    printf("Verified %u bytes of PCM and callback silence padding\n", consumed);
}
