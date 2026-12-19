#include "PulseORT.h"

#include <dlfcn.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "onnxruntime_c_api.h"

struct PulseOrtSession {
    OrtSession *session;
};

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static void *gLib;
static const OrtApi *gApi;
static OrtEnv *gEnv;
static OrtMemoryInfo *gCpuInfo;
static const char *gVersion;

static void setError(char *err, size_t errLen, const char *msg) {
    if (err && errLen > 0) snprintf(err, errLen, "%s", msg ? msg : "unknown error");
}

/// Consumes `status`; returns 0 when it is NULL (success)
static int check(OrtStatus *status, char *err, size_t errLen) {
    if (!status) return 0;
    setError(err, errLen, gApi->GetErrorMessage(status));
    gApi->ReleaseStatus(status);
    return -1;
}

int pulse_ort_load(const char *dylibPath, char *err, size_t errLen) {
    pthread_mutex_lock(&gLock);
    int rc = 0;
    if (gApi) goto done;
    void *lib = dlopen(dylibPath, RTLD_NOW | RTLD_LOCAL);
    if (!lib) {
        setError(err, errLen, dlerror());
        rc = -1;
        goto done;
    }
    typedef const OrtApiBase *(*GetApiBase)(void);
    GetApiBase getBase = (GetApiBase)dlsym(lib, "OrtGetApiBase");
    const OrtApiBase *base = getBase ? getBase() : NULL;
    const OrtApi *api = base ? base->GetApi(ORT_API_VERSION) : NULL;
    if (!api) {
        if (err && errLen > 0) snprintf(err, errLen, "%s does not provide ONNX Runtime API version %d", dylibPath, ORT_API_VERSION);
        dlclose(lib);
        rc = -1;
        goto done;
    }
    gApi = api;
    OrtEnv *env = NULL;
    if (check(api->CreateEnv(ORT_LOGGING_LEVEL_ERROR, "pulse", &env), err, errLen) ||
        check(api->CreateCpuMemoryInfo(OrtArenaAllocator, OrtMemTypeDefault, &gCpuInfo), err, errLen)) {
        if (env) api->ReleaseEnv(env);
        gApi = NULL;
        dlclose(lib);
        rc = -1;
        goto done;
    }
    gLib = lib;
    gEnv = env;
    gVersion = base->GetVersionString();
done:
    pthread_mutex_unlock(&gLock);
    return rc;
}

const char *pulse_ort_version(void) { return gVersion; }

PulseOrtSession *pulse_ort_session_create(const char *modelPath, int intraOpThreads, char *err, size_t errLen) {
    if (!gApi) {
        setError(err, errLen, "ONNX Runtime is not loaded");
        return NULL;
    }
    OrtSessionOptions *opts = NULL;
    OrtSession *session = NULL;
    if (check(gApi->CreateSessionOptions(&opts), err, errLen)) return NULL;
    // Same settings as the web app's onnxruntime-node session (executionProviders: ['cpu'], graphOptimizationLevel: 'all')
    int failed = check(gApi->SetSessionGraphOptimizationLevel(opts, ORT_ENABLE_ALL), err, errLen) ||
                 (intraOpThreads > 0 && check(gApi->SetIntraOpNumThreads(opts, intraOpThreads), err, errLen)) ||
                 check(gApi->CreateSession(gEnv, modelPath, opts, &session), err, errLen);
    gApi->ReleaseSessionOptions(opts);
    if (failed) return NULL;
    PulseOrtSession *s = calloc(1, sizeof(PulseOrtSession));
    s->session = session;
    return s;
}

void pulse_ort_session_release(PulseOrtSession *s) {
    if (!s) return;
    if (s->session) gApi->ReleaseSession(s->session);
    free(s);
}

int pulse_ort_run(PulseOrtSession *s, const char *inputName, const float *input, const int64_t *shape, size_t rank,
                  const char *const *outputNames, size_t outputCount, float *const *outputs, const size_t *capacities,
                  size_t *counts, char *err, size_t errLen) {
    if (!s || !gApi) {
        setError(err, errLen, "no session");
        return -1;
    }
    size_t elements = 1;
    for (size_t i = 0; i < rank; i++) elements *= (size_t)shape[i];
    OrtValue *in = NULL;
    if (check(gApi->CreateTensorWithDataAsOrtValue(gCpuInfo, (void *)input, elements * sizeof(float), shape, rank,
                                                   ONNX_TENSOR_ELEMENT_DATA_TYPE_FLOAT, &in),
              err, errLen))
        return -1;
    OrtValue **outs = calloc(outputCount, sizeof(OrtValue *));
    const char *inNames[1] = {inputName};
    const OrtValue *ins[1] = {in};
    int rc = check(gApi->Run(s->session, NULL, inNames, ins, 1, outputNames, outputCount, outs), err, errLen);
    for (size_t o = 0; o < outputCount && rc == 0; o++) {
        float *data = NULL;
        OrtTensorTypeAndShapeInfo *info = NULL;
        size_t count = 0;
        rc = check(gApi->GetTensorTypeAndShape(outs[o], &info), err, errLen);
        if (rc == 0) rc = check(gApi->GetTensorShapeElementCount(info, &count), err, errLen);
        if (info) gApi->ReleaseTensorTypeAndShapeInfo(info);
        if (rc == 0) rc = check(gApi->GetTensorMutableData(outs[o], (void **)&data), err, errLen);
        if (rc == 0) {
            counts[o] = count;
            memcpy(outputs[o], data, (count < capacities[o] ? count : capacities[o]) * sizeof(float));
        }
    }
    for (size_t o = 0; o < outputCount; o++)
        if (outs[o]) gApi->ReleaseValue(outs[o]);
    free(outs);
    gApi->ReleaseValue(in);
    return rc;
}
