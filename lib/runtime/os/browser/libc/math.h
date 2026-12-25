// Of the C library that a program without one gets (`os/browser/libc.h`): what the runtime and `std`'s C use, and
// nothing else, so that a call of another function is an error where it is compiled.
#pragma once
#include <stdint.h>

typedef double double_t;
typedef float float_t;
#define INFINITY __builtin_inff()
#define NAN __builtin_nanf("")
#define isnan(x) __builtin_isnan(x)
#define isinf(x) __builtin_isinf(x)
#define isfinite(x) __builtin_isfinite(x)
double fmod(double a, double b);
float fmodf(float a, float b);
// An instruction each.
#define fabs(x) __builtin_fabs(x)
#define sqrt(x) __builtin_sqrt(x)
double floor(double x);
float floorf(float x);
double ceil(double x);
float ceilf(float x);
double trunc(double x);
float truncf(float x);
double rint(double x);
float rintf(float x);
double round(double x);
float roundf(float x);
double fma(double x, double y, double z);
float fmaf(float x, float y, float z);
