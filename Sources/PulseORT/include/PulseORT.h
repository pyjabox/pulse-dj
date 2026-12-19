#pragma once

// ONNX Runtime (CPU) loaded at run time with dlopen: no link-time dependency on the dylib.
// Built against the vendored C API header (Vendor/onnxruntime/include, ORT 1.31.1, ORT_API_VERSION 31).

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct PulseOrtSession PulseOrtSession;

/// Loads libonnxruntime from `dylibPath` once per process (later calls must pass the same library).
/// Returns 0 on success, otherwise writes a message into `err`.
int pulse_ort_load(const char *dylibPath, char *err, size_t errLen);

/// The loaded runtime's version string ("1.31.1"), or NULL
const char *pulse_ort_version(void);

/// CPU session with full graph optimisation and `intraOpThreads` threads (0 = ONNX Runtime's default)
PulseOrtSession *pulse_ort_session_create(const char *modelPath, int intraOpThreads, char *err, size_t errLen);

void pulse_ort_session_release(PulseOrtSession *session);

/// Runs a model with one float32 input and float32 outputs. Each output `i` is copied into `outputs[i]`
/// (at most `capacities[i]` values); `counts[i]` receives its element count. Thread-safe per session.
/// Returns 0 on success.
int pulse_ort_run(PulseOrtSession *session, const char *inputName, const float *input, const int64_t *shape, size_t rank,
                  const char *const *outputNames, size_t outputCount, float *const *outputs, const size_t *capacities,
                  size_t *counts, char *err, size_t errLen);

#ifdef __cplusplus
}
#endif
