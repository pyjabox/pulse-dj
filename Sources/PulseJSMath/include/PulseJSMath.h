#pragma once

// Math functions with the exact results of Node.js / V8 (fdlibm), for the analysis port.

#ifdef __cplusplus
extern "C" {
#endif

double pulse_js_cos(double x);
double pulse_js_sin(double x);
double pulse_js_exp(double x);
double pulse_js_log(double x);
double pulse_js_log1p(double x);
double pulse_js_log2(double x);
double pulse_js_log10(double x);

#ifdef __cplusplus
}
#endif
