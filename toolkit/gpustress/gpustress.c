/*
 * gpustress - load every GPU and check that its answers are right.
 *
 * Uses OpenCL, which ships inside the GPU driver, so nothing else has to be
 * installed. Each GPU gets its own thread running three tests in a loop:
 *
 *   burn    arithmetic-only kernel (integer and floating point), tuned to keep
 *           the GPU busy. The first result is spot-checked against the CPU,
 *           every later result is compared with the first.
 *   matmul  single-precision matrix multiply, compared with its first result.
 *   memory  video memory is filled with a pattern in chunks; each loop one
 *           chunk is verified and rewritten with a new pattern.
 *
 * Exit status: 0 no errors, 1 wrong results detected, 2 a GPU or its driver
 * failed, 3 nothing to test or bad usage.
 *
 * Build:  cc -O2 -o gpustress gpustress.c -lOpenCL -lpthread
 */
#define CL_TARGET_OPENCL_VERSION 120
#define __USE_MINGW_ANSI_STDIO 1
#define _POSIX_C_SOURCE 200809L
#include <CL/cl.h>
#include <inttypes.h>
#include <math.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define VERSION "1.0"
#define MAX_DEV 32
#define MAX_CHUNKS 4096
#define CL_DEVICE_PCI_BUS_ID_NV 0x4008
#define CL_DEVICE_PCI_SLOT_ID_NV 0x4009

static const char *KSRC =
"#pragma OPENCL FP_CONTRACT OFF\n"
"static inline uint mix(uint x){x^=x>>16;x*=0x7feb352dU;x^=x>>15;x*=0x846ca68bU;x^=x>>16;return x;}\n"
"__kernel void mem_fill(__global uint *buf, uint seed){\n"
"  size_t i=get_global_id(0); buf[i]=mix((uint)i*0x9E3779B9U+seed);}\n"
"__kernel void mem_check(__global const uint *buf, uint seed, __global volatile int *errs){\n"
"  size_t i=get_global_id(0); if(buf[i]!=mix((uint)i*0x9E3779B9U+seed)) atomic_inc(&errs[0]);}\n"
"__kernel void burn(__global uint *out, uint rounds, uint seed){\n"
"  uint i=(uint)get_global_id(0); uint h=mix(i^seed);\n"
"  float a=(float)(h&0xffffU)*(1.0f/65536.0f);\n"
"  for(uint r=0;r<rounds;r++){\n"
"    h=mix(h+r);\n"
"    a=fma(a,1.6180339f,0.3141592f); a-=floor(a);\n"
"  }\n"
"  out[2*i]=h; out[2*i+1]=as_uint(a);}\n"
"__kernel void matmul(__global const float *A, __global const float *B, __global float *C, uint n){\n"
"  uint col=(uint)get_global_id(0), row=(uint)get_global_id(1); float s=0.0f;\n"
"  for(uint k=0;k<n;k++) s=fma(A[row*n+k],B[k*n+col],s);\n"
"  C[row*n+col]=s;}\n"
"__kernel void cmp(__global const uint *a, __global const uint *b, __global volatile int *errs, uint slot){\n"
"  size_t i=get_global_id(0); if(a[i]!=b[i]) atomic_inc(&errs[slot]);}\n";

static uint32_t mix(uint32_t x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}

enum { ST_INIT, ST_RUNNING, ST_DONE, ST_FAILED };
static const char *ST_NAME[] = {"starting", "running", "done", "failed"};

typedef struct {
    int index;
    cl_device_id dev;
    cl_device_type type;
    char name[128];
    char pci[16];
    cl_ulong global_mem, max_alloc;
    pthread_t th;
    pthread_mutex_t lock;
    /* guarded by lock */
    int state;
    char msg[200];
    uint64_t iters, err_mem, err_burn, err_mat, mem_bytes, mem_checked;
} gpu_t;

static gpu_t devs[MAX_DEV];
static int ndev;
static volatile sig_atomic_t stop_flag;
static int opt_mem_pct = 90, opt_inject, opt_seconds = 60, opt_interval = 5;
static const char *opt_status;
static struct timespec t0;

static double now(void) {
    struct timespec t;
    clock_gettime(CLOCK_MONOTONIC, &t);
    return (double)(t.tv_sec - t0.tv_sec) + (double)(t.tv_nsec - t0.tv_nsec) / 1e9;
}

static void on_signal(int s) { (void)s; stop_flag = 1; }

static void fail(gpu_t *d, const char *what, cl_int e) {
    pthread_mutex_lock(&d->lock);
    d->state = ST_FAILED;
    snprintf(d->msg, sizeof d->msg, "%s failed (OpenCL error %d)", what, (int)e);
    pthread_mutex_unlock(&d->lock);
    fprintf(stderr, "gpu%d: %s\n", d->index, d->msg);
}

#define CK(what) do { if (e != CL_SUCCESS) { fail(d, what, e); goto out; } } while (0)

/* Run one kernel over a 1-D or 2-D range and wait for it. */
static cl_int run(cl_command_queue q, cl_kernel k, size_t g0, size_t g1) {
    size_t g[2] = {g0, g1};
    cl_int e = clEnqueueNDRangeKernel(q, k, g1 ? 2 : 1, NULL, g, NULL, 0, NULL, NULL);
    if (e != CL_SUCCESS) return e;
    return clFinish(q);
}

static void *worker(void *arg) {
    gpu_t *d = arg;
    cl_int e;
    cl_context ctx = NULL;
    cl_command_queue q = NULL;
    cl_program prog = NULL;
    cl_kernel k_fill = NULL, k_check = NULL, k_burn = NULL, k_mat = NULL, k_cmp = NULL;
    cl_mem errs = NULL, out = NULL, ref = NULL, A = NULL, B = NULL, C = NULL, Cref = NULL;
    cl_mem *chunk = calloc(MAX_CHUNKS, sizeof *chunk);
    uint32_t *chunk_seed = calloc(MAX_CHUNKS, sizeof *chunk_seed);
    int nchunk = 0;
    int is_gpu = (d->type & CL_DEVICE_TYPE_GPU) != 0;
    size_t G = is_gpu ? (size_t)1 << 22 : (size_t)1 << 16; /* burn work items */
    cl_uint n = is_gpu ? 2048 : 256;                        /* matrix size */
    cl_uint rounds = 16, seed = 0x1234567U + (cl_uint)d->index;
    int mreps = 1;
    cl_int zero[4] = {0, 0, 0, 0}, got[4];
    uint32_t *host = NULL;
    float *fh = NULL;

    ctx = clCreateContext(NULL, 1, &d->dev, NULL, NULL, &e); CK("create context");
    q = clCreateCommandQueue(ctx, d->dev, 0, &e); CK("create queue");
    prog = clCreateProgramWithSource(ctx, 1, &KSRC, NULL, &e); CK("create program");
    e = clBuildProgram(prog, 1, &d->dev, "", NULL, NULL);
    if (e != CL_SUCCESS) {
        static char log[8192];
        clGetProgramBuildInfo(prog, d->dev, CL_PROGRAM_BUILD_LOG, sizeof log - 1, log, NULL);
        fprintf(stderr, "gpu%d: kernel build log:\n%s\n", d->index, log);
    }
    CK("build kernels");
    k_fill = clCreateKernel(prog, "mem_fill", &e); CK("kernel mem_fill");
    k_check = clCreateKernel(prog, "mem_check", &e); CK("kernel mem_check");
    k_burn = clCreateKernel(prog, "burn", &e); CK("kernel burn");
    k_mat = clCreateKernel(prog, "matmul", &e); CK("kernel matmul");
    k_cmp = clCreateKernel(prog, "cmp", &e); CK("kernel cmp");

    errs = clCreateBuffer(ctx, CL_MEM_READ_WRITE, sizeof zero, NULL, &e); CK("alloc counters");
    e = clEnqueueWriteBuffer(q, errs, CL_TRUE, 0, sizeof zero, zero, 0, NULL, NULL); CK("init counters");

    /* ---- burn: tune the round count to about 0.2 s, then take the reference */
    out = clCreateBuffer(ctx, CL_MEM_READ_WRITE, G * 8, NULL, &e); CK("alloc burn");
    ref = clCreateBuffer(ctx, CL_MEM_READ_WRITE, G * 8, NULL, &e); CK("alloc burn ref");
    clSetKernelArg(k_burn, 0, sizeof out, &out);
    clSetKernelArg(k_burn, 2, sizeof seed, &seed);
    for (int pass = 0; pass < 3; pass++) {
        clSetKernelArg(k_burn, 1, sizeof rounds, &rounds);
        double t = now();
        e = run(q, k_burn, G, 0); CK("burn (tuning)");
        t = now() - t;
        if (t < 1e-4) t = 1e-4;
        double want = rounds * 0.2 / t;
        if (want < 16) want = 16;
        if (want > 1 << 20) want = 1 << 20;
        if (fabs(want - rounds) < rounds * 0.25) break;
        rounds = (cl_uint)want;
    }
    clSetKernelArg(k_burn, 1, sizeof rounds, &rounds);
    clSetKernelArg(k_burn, 0, sizeof ref, &ref);
    e = run(q, k_burn, G, 0); CK("burn (reference)");
    clSetKernelArg(k_burn, 0, sizeof out, &out);
    host = malloc(G * 8);
    e = clEnqueueReadBuffer(q, ref, CL_TRUE, 0, G * 8, host, 0, NULL, NULL); CK("read burn reference");
    {   /* spot-check the integer half of the reference on the CPU */
        uint64_t bad = 0;
        for (uint32_t s = 0; s < 4096; s++) {
            uint32_t i = mix(s * 7919U + 13U) % (uint32_t)G, h = mix(i ^ seed);
            for (uint32_t r = 0; r < rounds; r++) h = mix(h + r);
            if (host[2 * i] != h) bad++;
        }
        if (bad) {
            pthread_mutex_lock(&d->lock);
            d->err_burn += bad;
            pthread_mutex_unlock(&d->lock);
            fprintf(stderr, "gpu%d: %" PRIu64 " of 4096 reference samples differ from the CPU\n", d->index, bad);
        }
    }
    if (opt_inject) { /* corrupt one reference word: the run must report it */
        uint32_t junk = ~host[10];
        e = clEnqueueWriteBuffer(q, ref, CL_TRUE, 40, 4, &junk, 0, NULL, NULL); CK("inject");
    }
    free(host); host = NULL;

    /* ---- matmul: inputs, reference, and how many repeats fit in about 0.2 s */
    fh = malloc((size_t)n * n * sizeof *fh);
    for (int m = 0; m < 2; m++) {
        for (size_t i = 0; i < (size_t)n * n; i++)
            fh[i] = (float)(mix((uint32_t)i + (uint32_t)m * 0x5bd1e995U) & 0xffffU) * (1.0f / 65536.0f);
        cl_mem b = clCreateBuffer(ctx, CL_MEM_READ_ONLY, (size_t)n * n * 4, NULL, &e); CK("alloc matrix");
        if (m == 0) A = b; else B = b;
        e = clEnqueueWriteBuffer(q, b, CL_TRUE, 0, (size_t)n * n * 4, fh, 0, NULL, NULL); CK("write matrix");
    }
    free(fh); fh = NULL;
    C = clCreateBuffer(ctx, CL_MEM_READ_WRITE, (size_t)n * n * 4, NULL, &e); CK("alloc matrix");
    Cref = clCreateBuffer(ctx, CL_MEM_READ_WRITE, (size_t)n * n * 4, NULL, &e); CK("alloc matrix");
    clSetKernelArg(k_mat, 0, sizeof A, &A);
    clSetKernelArg(k_mat, 1, sizeof B, &B);
    clSetKernelArg(k_mat, 2, sizeof Cref, &Cref);
    clSetKernelArg(k_mat, 3, sizeof n, &n);
    {
        double t = now();
        e = run(q, k_mat, n, n); CK("matmul (reference)");
        t = now() - t;
        if (t < 1e-4) t = 1e-4;
        mreps = (int)(0.2 / t);
        if (mreps < 1) mreps = 1;
        if (mreps > 64) mreps = 64;
    }
    clSetKernelArg(k_mat, 2, sizeof C, &C);

    /* ---- memory: fill chunks until the target is reached or the GPU is full */
    {
        cl_ulong target = d->global_mem / 100 * (cl_ulong)opt_mem_pct;
        cl_ulong used = (cl_ulong)G * 16 + (cl_ulong)n * n * 16;
        cl_ulong csize = d->max_alloc < ((cl_ulong)512 << 20) ? d->max_alloc : ((cl_ulong)512 << 20);
        if (csize > target / 8) csize = target / 8; /* small targets: still several chunks */
        csize &= ~(((cl_ulong)1 << 20) - 1);
        if (csize == 0) csize = (cl_ulong)1 << 20;
        clSetKernelArg(k_fill, 1, sizeof(cl_uint), &seed);
        while (!stop_flag && nchunk < MAX_CHUNKS && used + csize <= target) {
            cl_mem m = clCreateBuffer(ctx, CL_MEM_READ_WRITE, (size_t)csize, NULL, &e);
            if (e == CL_SUCCESS) {
                chunk_seed[nchunk] = mix((uint32_t)nchunk + seed);
                clSetKernelArg(k_fill, 0, sizeof m, &m);
                clSetKernelArg(k_fill, 1, sizeof(cl_uint), &chunk_seed[nchunk]);
                e = run(q, k_fill, (size_t)(csize / 4), 0);
            }
            if (e != CL_SUCCESS) {
                /* Out of video memory: give this chunk and one more back as headroom. */
                if (m) clReleaseMemObject(m);
                if (nchunk > 0) clReleaseMemObject(chunk[--nchunk]);
                clFinish(q);
                break;
            }
            chunk[nchunk++] = m;
            used += csize;
            pthread_mutex_lock(&d->lock);
            d->mem_bytes = (uint64_t)nchunk * csize;
            pthread_mutex_unlock(&d->lock);
        }
        if (opt_inject && nchunk > 0) chunk_seed[0] ^= 1;

        pthread_mutex_lock(&d->lock);
        d->state = ST_RUNNING;
        d->mem_bytes = (uint64_t)nchunk * csize;
        pthread_mutex_unlock(&d->lock);

        /* ---- main loop */
        clSetKernelArg(k_check, 2, sizeof errs, &errs);
        clSetKernelArg(k_cmp, 2, sizeof errs, &errs);
        for (uint64_t it = 0; !stop_flag; it++) {
            cl_uint slot = 1;
            e = run(q, k_burn, G, 0); CK("burn");
            clSetKernelArg(k_cmp, 0, sizeof out, &out);
            clSetKernelArg(k_cmp, 1, sizeof ref, &ref);
            clSetKernelArg(k_cmp, 3, sizeof slot, &slot);
            e = run(q, k_cmp, G * 2, 0); CK("burn compare");

            slot = 2;
            clSetKernelArg(k_cmp, 0, sizeof C, &C);
            clSetKernelArg(k_cmp, 1, sizeof Cref, &Cref);
            clSetKernelArg(k_cmp, 3, sizeof slot, &slot);
            for (int r = 0; r < mreps && !stop_flag; r++) {
                e = run(q, k_mat, n, n); CK("matmul");
                e = run(q, k_cmp, (size_t)n * n, 0); CK("matmul compare");
            }

            if (nchunk > 0) {
                int j = (int)(it % (uint64_t)nchunk);
                clSetKernelArg(k_check, 0, sizeof chunk[j], &chunk[j]);
                clSetKernelArg(k_check, 1, sizeof(cl_uint), &chunk_seed[j]);
                e = run(q, k_check, (size_t)(csize / 4), 0); CK("memory check");
                chunk_seed[j] = mix(chunk_seed[j] + (uint32_t)it + 1U);
                clSetKernelArg(k_fill, 0, sizeof chunk[j], &chunk[j]);
                clSetKernelArg(k_fill, 1, sizeof(cl_uint), &chunk_seed[j]);
                e = run(q, k_fill, (size_t)(csize / 4), 0); CK("memory fill");
            }

            e = clEnqueueReadBuffer(q, errs, CL_TRUE, 0, sizeof got, got, 0, NULL, NULL); CK("read counters");
            e = clEnqueueWriteBuffer(q, errs, CL_TRUE, 0, sizeof zero, zero, 0, NULL, NULL); CK("reset counters");
            pthread_mutex_lock(&d->lock);
            d->iters = it + 1;
            d->err_mem += (uint64_t)got[0];
            d->err_burn += (uint64_t)got[1];
            d->err_mat += (uint64_t)got[2];
            if (nchunk > 0) d->mem_checked += csize;
            pthread_mutex_unlock(&d->lock);
        }
    }
    pthread_mutex_lock(&d->lock);
    d->state = ST_DONE;
    pthread_mutex_unlock(&d->lock);

out:
    free(host);
    free(fh);
    for (int i = 0; i < nchunk; i++) clReleaseMemObject(chunk[i]);
    free(chunk);
    free(chunk_seed);
    if (errs) clReleaseMemObject(errs);
    if (out) clReleaseMemObject(out);
    if (ref) clReleaseMemObject(ref);
    if (A) clReleaseMemObject(A);
    if (B) clReleaseMemObject(B);
    if (C) clReleaseMemObject(C);
    if (Cref) clReleaseMemObject(Cref);
    if (k_fill) clReleaseKernel(k_fill);
    if (k_check) clReleaseKernel(k_check);
    if (k_burn) clReleaseKernel(k_burn);
    if (k_mat) clReleaseKernel(k_mat);
    if (k_cmp) clReleaseKernel(k_cmp);
    if (prog) clReleaseProgram(prog);
    if (q) clReleaseCommandQueue(q);
    if (ctx) clReleaseContext(ctx);
    return NULL;
}

static void json_str(FILE *f, const char *s) {
    fputc('"', f);
    for (; *s; s++) {
        if (*s == '"' || *s == '\\') fputc('\\', f);
        if ((unsigned char)*s >= 0x20) fputc(*s, f);
    }
    fputc('"', f);
}

/* Print one line per GPU and rewrite the status file. Returns the worst state seen. */
static void report(int final) {
    double t = now();
    FILE *f = NULL;
    char tmp[1024];
    if (opt_status) {
        snprintf(tmp, sizeof tmp, "%s.tmp", opt_status);
        f = fopen(tmp, "w");
    }
    if (f) fprintf(f, "{\"elapsed\": %.1f, \"final\": %s, \"devices\": [", t, final ? "true" : "false");
    for (int i = 0; i < ndev; i++) {
        gpu_t *d = &devs[i], s;
        pthread_mutex_lock(&d->lock);
        s = *d;
        pthread_mutex_unlock(&d->lock);
        uint64_t errors = s.err_mem + s.err_burn + s.err_mat;
        printf("[%6.0fs] gpu%d %-9s %6" PRIu64 " loops  mem %5.1f GB held, %7.1f GB verified  errors %" PRIu64
               " (mem %" PRIu64 ", burn %" PRIu64 ", matmul %" PRIu64 ")%s%s\n",
               t, s.index, ST_NAME[s.state], s.iters, (double)s.mem_bytes / 1073741824.0,
               (double)s.mem_checked / 1073741824.0, errors, s.err_mem, s.err_burn, s.err_mat,
               s.msg[0] ? "  " : "", s.msg);
        if (f) {
            fprintf(f, "%s{\"index\": %d, \"name\": ", i ? ", " : "", s.index);
            json_str(f, s.name);
            fprintf(f, ", \"pci\": \"%s\", \"state\": \"%s\", \"loops\": %" PRIu64 ", \"mem_held\": %" PRIu64
                       ", \"mem_verified\": %" PRIu64 ", \"errors\": %" PRIu64 ", \"err_mem\": %" PRIu64
                       ", \"err_burn\": %" PRIu64 ", \"err_matmul\": %" PRIu64 ", \"message\": ",
                    s.pci, ST_NAME[s.state], s.iters, s.mem_bytes, s.mem_checked, errors, s.err_mem, s.err_burn,
                    s.err_mat);
            json_str(f, s.msg);
            fputc('}', f);
        }
    }
    fflush(stdout);
    if (f) {
        fprintf(f, "]}\n");
        fclose(f);
        remove(opt_status);
        rename(tmp, opt_status);
    }
}

static void usage(void) {
    puts("gpustress " VERSION " - stress every GPU and verify its results\n"
         "\n"
         "  gpustress [options]\n"
         "    -t SECONDS    how long to run (default 60, 0 = until Ctrl-C)\n"
         "    -m PERCENT    share of video memory to fill and verify (default 90)\n"
         "    -d LIST       only these devices, e.g. -d 0,2 (see --list)\n"
         "    -i SECONDS    seconds between status lines (default 5)\n"
         "    --status FILE keep a JSON status file up to date\n"
         "    --any-device  also use OpenCL devices that are not GPUs\n"
         "    --inject      plant a fault in the reference data, to prove errors are caught\n"
         "    --list        list the devices and exit\n"
         "\n"
         "  Exit status: 0 no errors, 1 wrong results, 2 a GPU or driver failed, 3 nothing to test");
}

int main(int argc, char **argv) {
    int list = 0, any = 0;
    const char *only = NULL;
    for (int i = 1; i < argc; i++) {
        const char *a = argv[i];
        const char *v = i + 1 < argc ? argv[i + 1] : NULL;
        if (!strcmp(a, "-t") && v) { opt_seconds = atoi(v); i++; }
        else if (!strcmp(a, "-m") && v) { opt_mem_pct = atoi(v); i++; }
        else if (!strcmp(a, "-d") && v) { only = v; i++; }
        else if (!strcmp(a, "-i") && v) { opt_interval = atoi(v); i++; }
        else if (!strcmp(a, "--status") && v) { opt_status = v; i++; }
        else if (!strcmp(a, "--any-device")) any = 1;
        else if (!strcmp(a, "--inject")) opt_inject = 1;
        else if (!strcmp(a, "--list")) list = 1;
        else if (!strcmp(a, "-h") || !strcmp(a, "--help")) { usage(); return 0; }
        else { fprintf(stderr, "Unknown or incomplete option: %s\n\n", a); usage(); return 3; }
    }
    if (opt_mem_pct < 0) opt_mem_pct = 0;
    if (opt_mem_pct > 98) opt_mem_pct = 98;
    if (opt_interval < 1) opt_interval = 1;
    clock_gettime(CLOCK_MONOTONIC, &t0);

    cl_platform_id plats[16];
    cl_uint nplat = 0;
    if (clGetPlatformIDs(16, plats, &nplat) != CL_SUCCESS) nplat = 0;
    int seen = 0;
    for (cl_uint p = 0; p < nplat; p++) {
        cl_device_id ids[MAX_DEV];
        cl_uint n = 0;
        if (clGetDeviceIDs(plats[p], any ? CL_DEVICE_TYPE_ALL : CL_DEVICE_TYPE_GPU, MAX_DEV, ids, &n) != CL_SUCCESS)
            continue;
        for (cl_uint k = 0; k < n && ndev < MAX_DEV; k++, seen++) {
            if (only) { /* is this index in the -d list? */
                int hit = 0;
                for (const char *s = only; *s;) {
                    if (atoi(s) == seen) hit = 1;
                    while (*s && *s != ',') s++;
                    if (*s) s++;
                }
                if (!hit) continue;
            }
            gpu_t *d = &devs[ndev++];
            cl_uint bus = 0, slot = 0;
            d->index = seen;
            d->dev = ids[k];
            pthread_mutex_init(&d->lock, NULL);
            clGetDeviceInfo(ids[k], CL_DEVICE_NAME, sizeof d->name - 1, d->name, NULL);
            clGetDeviceInfo(ids[k], CL_DEVICE_TYPE, sizeof d->type, &d->type, NULL);
            clGetDeviceInfo(ids[k], CL_DEVICE_GLOBAL_MEM_SIZE, sizeof d->global_mem, &d->global_mem, NULL);
            clGetDeviceInfo(ids[k], CL_DEVICE_MAX_MEM_ALLOC_SIZE, sizeof d->max_alloc, &d->max_alloc, NULL);
            if (clGetDeviceInfo(ids[k], CL_DEVICE_PCI_BUS_ID_NV, sizeof bus, &bus, NULL) == CL_SUCCESS &&
                clGetDeviceInfo(ids[k], CL_DEVICE_PCI_SLOT_ID_NV, sizeof slot, &slot, NULL) == CL_SUCCESS)
                snprintf(d->pci, sizeof d->pci, "%02x:%02x", bus, slot);
        }
    }
    if (ndev == 0) {
        fprintf(stderr, "No OpenCL %s found. Is the GPU driver loaded?\n", any ? "device" : "GPU");
        return 3;
    }
    printf("gpustress " VERSION ": %d device%s, %d%% of video memory, ", ndev, ndev == 1 ? "" : "s", opt_mem_pct);
    if (opt_seconds > 0) printf("%d seconds\n", opt_seconds); else printf("until stopped\n");
    for (int i = 0; i < ndev; i++)
        printf("  gpu%d  %s  %.1f GB%s%s\n", devs[i].index, devs[i].name, (double)devs[i].global_mem / 1073741824.0,
               devs[i].pci[0] ? "  PCI " : "", devs[i].pci);
    fflush(stdout);
    if (list) return 0;

    signal(SIGINT, on_signal);
    signal(SIGTERM, on_signal);
    for (int i = 0; i < ndev; i++) pthread_create(&devs[i].th, NULL, worker, &devs[i]);

    double next = opt_interval;
    for (;;) {
        struct timespec nap = {0, 200 * 1000 * 1000};
        nanosleep(&nap, NULL);
        int alive = 0;
        for (int i = 0; i < ndev; i++) {
            pthread_mutex_lock(&devs[i].lock);
            if (devs[i].state == ST_INIT || devs[i].state == ST_RUNNING) alive++;
            pthread_mutex_unlock(&devs[i].lock);
        }
        double t = now();
        if (!alive || stop_flag || (opt_seconds > 0 && t >= opt_seconds)) break;
        if (t >= next) { report(0); next += opt_interval; }
    }
    stop_flag = 1;
    for (int i = 0; i < ndev; i++) pthread_join(devs[i].th, NULL);
    report(1);

    int failed = 0, wrong = 0;
    for (int i = 0; i < ndev; i++) {
        if (devs[i].state == ST_FAILED) failed++;
        if (devs[i].err_mem + devs[i].err_burn + devs[i].err_mat) wrong++;
    }
    if (failed) printf("RESULT: FAIL - %d GPU%s stopped responding or returned a driver error\n", failed, failed == 1 ? "" : "s");
    if (wrong) printf("RESULT: FAIL - %d GPU%s returned wrong results\n", wrong, wrong == 1 ? "" : "s");
    if (!failed && !wrong) printf("RESULT: PASS - no errors on %d GPU%s\n", ndev, ndev == 1 ? "" : "s");
    return failed ? 2 : wrong ? 1 : 0;
}
