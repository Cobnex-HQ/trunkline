#include "TerminalPTY.h"

#import "MacDesktopEngine.h"

#import "../Features/Desktop/TabletDisplay.h"

#include <opus.h>
static inline OpusEncoder *TrunklineOpusEncoder(void) {
    int err;
    OpusEncoder *encoder = opus_encoder_create(48000, 2, OPUS_APPLICATION_RESTRICTED_LOWDELAY, &err);
    if (encoder && opus_encoder_ctl(encoder, OPUS_SET_BITRATE(128000)) != OPUS_OK) {
        opus_encoder_destroy(encoder);
        return NULL;
    }
    return encoder;
}
