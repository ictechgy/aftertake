#include "include/convolver_bridge.h"
#include "FFTConvolver.h"

struct at_convolver {
    fftconvolver::FFTConvolver impl;
};

at_convolver_t* at_convolver_create(size_t block_size, const float* ir, size_t ir_len) {
    if (!ir || block_size == 0 || ir_len == 0) {
        return nullptr;
    }
    auto* conv = new at_convolver();
    if (!conv->impl.init(block_size, ir, ir_len)) {
        delete conv;
        return nullptr;
    }
    return conv;
}

void at_convolver_reset(at_convolver_t* conv) {
    if (conv) {
        conv->impl.clearState();
    }
}

void at_convolver_process(at_convolver_t* conv, const float* in, float* out, size_t len) {
    if (conv && in && out && len > 0) {
        conv->impl.process(in, out, len);
    }
}

void at_convolver_destroy(at_convolver_t* conv) {
    delete conv;
}
