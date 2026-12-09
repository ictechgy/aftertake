#ifndef AFTERTAKE_CONVOLVER_BRIDGE_H
#define AFTERTAKE_CONVOLVER_BRIDGE_H

#include <stddef.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct at_convolver at_convolver_t;

at_convolver_t* at_convolver_create(size_t block_size, const float* ir, size_t ir_len);
void at_convolver_reset(at_convolver_t* conv);
void at_convolver_process(at_convolver_t* conv, const float* in, float* out, size_t len);
void at_convolver_destroy(at_convolver_t* conv);

#ifdef __cplusplus
}
#endif

#endif
