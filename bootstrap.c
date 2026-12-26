/*
 * C-only parallel Stage-0 bootstrap driver for the self-hosted Gig compiler.
 *
 * Usage:
 *   cc -std=c99 -O2 -o bootstrap bootstrap.c
 *   ./bootstrap [options]
 *
 * Options:
 *   -o <path>          Output path for bootstrapped gig binary (default: zig-out/bin/gig)
 *   --build-dir <dir>  Directory for intermediate C/object files (default: build-bootstrap)
 *   -j <N>             Parallel worker count (default: detected CPU core count, up to 64)
 *   --with-gigc        Also self-compile live src/main.gig -> gigc using bootstrapped gig
 *   -O0|-O1|-O2|-Os    Optimization flag for compiling C11 shards (default: -O1)
 *   -h, --help         Print this help message
 *
 * Environment variables:
 *   CC                 C compiler executable (default: cc)
 *   GIG_BOOTSTRAP_OPT  Optimization flag override (e.g. -O2)
 */

#if !defined(_WIN32)
#define _POSIX_C_SOURCE 200809L
#endif

#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#if defined(_WIN32)
#include <direct.h>
#include <process.h>
#define PATH_SEP '\\'
#else
#include <fcntl.h>
#include <sys/wait.h>
#include <unistd.h>
#define PATH_SEP '/'
#endif

#define GIG0_SHARD_COUNT 64

static void panic(const char *msg) {
    fprintf(stderr, "bootstrap error: %s\n", msg);
    exit(1);
}

static bool file_exists(const char *path) {
    FILE *f = fopen(path, "rb");
    if (!f) return false;
    fclose(f);
    return true;
}

static void make_dir_single(const char *path) {
    if (path[0] == '\0') return;
#if defined(_WIN32)
    if (_mkdir(path) != 0 && errno != EEXIST) {
        struct _stat st;
        if (_stat(path, &st) == 0 && (st.st_mode & _S_IFDIR) != 0) return;
#else
    if (mkdir(path, 0755) != 0 && errno != EEXIST) {
        struct stat st;
        if (stat(path, &st) == 0 && S_ISDIR(st.st_mode)) return;
#endif
        fprintf(stderr, "bootstrap error: unable to create directory '%s': %s\n", path, strerror(errno));
        exit(1);
    }
}

static void make_dir_recursive(const char *path) {
    char buf[1024];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(buf)) panic("invalid directory path");
    memcpy(buf, path, len + 1);

    for (size_t i = 1; i < len; i++) {
        if (buf[i] == '/' || buf[i] == '\\') {
            char saved = buf[i];
            buf[i] = '\0';
            make_dir_single(buf);
            buf[i] = saved;
        }
    }
    make_dir_single(buf);
}

static void make_parent_dirs(const char *filepath) {
    char buf[1024];
    size_t len = strlen(filepath);
    if (len >= sizeof(buf)) panic("output path too long");
    memcpy(buf, filepath, len + 1);

    char *slash = strrchr(buf, '/');
    char *bslash = strrchr(buf, '\\');
    char *sep = slash;
    if (bslash && (!sep || bslash > sep)) sep = bslash;
    if (sep && sep != buf) {
        *sep = '\0';
        make_dir_recursive(buf);
    }
}

static int detect_cpu_jobs(void) {
#if defined(_WIN32)
    return 8;
#else
    long n = sysconf(_SC_NPROCESSORS_ONLN);
    if (n < 1) return 4;
    if (n > GIG0_SHARD_COUNT) return GIG0_SHARD_COUNT;
    return (int)n;
#endif
}

static int run_status(const char *const *argv) {
#if defined(_WIN32)
    intptr_t rc = _spawnvp(_P_WAIT, argv[0], (const char *const *)argv);
    return (int)rc;
#else
    pid_t pid = fork();
    if (pid == -1) panic("fork failed");
    if (pid == 0) {
        execvp(argv[0], (char *const *)argv);
        fprintf(stderr, "bootstrap error: failed to execute '%s': %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    int status = 0;
    if (waitpid(pid, &status, 0) < 0) panic("waitpid failed");
    if (!WIFEXITED(status)) return -1;
    return WEXITSTATUS(status);
#endif
}

static void print_and_run(const char *const *argv) {
    fprintf(stderr, "==> %s", argv[0]);
    for (const char *const *arg = argv + 1; *arg != NULL; arg++) {
        fprintf(stderr, " %s", *arg);
    }
    fprintf(stderr, "\n");
    int rc = run_status(argv);
    if (rc != 0) {
        fprintf(stderr, "bootstrap error: command '%s' failed with status %d\n", argv[0], rc);
        exit(1);
    }
}

static const char *get_c_compiler(void) {
    const char *cc = getenv("CC");
    return (cc != NULL && cc[0] != '\0') ? cc : "cc";
}

static void print_usage(const char *prog) {
    printf(
        "Usage: %s [options]\n"
        "\n"
        "Bootstraps the pure-Gig self-hosted compiler (`gig`) across parallel C11 shards.\n"
        "\n"
        "Options:\n"
        "  -o <path>          Output path for bootstrapped gig binary (default: zig-out/bin/gig)\n"
        "  --build-dir <dir>  Intermediate directory (default: build-bootstrap)\n"
        "  -j <N>             Parallel worker count (default: detected CPU cores, up to 64)\n"
        "  --target <id>      Accepted for CLI compatibility\n"
        "  --with-gigc        Also self-compile live src/main.gig -> gigc alongside gig\n"
        "  -O0|-O1|-O2|-Os    C compiler optimization level for shards (default: -O1)\n"
        "  -h, --help         Show this help message\n",
        prog
    );
}

#if !defined(_WIN32)
static pid_t spawn_async(const char *const *argv) {
    pid_t pid = fork();
    if (pid == -1) panic("fork failed");
    if (pid == 0) {
        execvp(argv[0], (char *const *)argv);
        fprintf(stderr, "bootstrap error: failed to execute '%s': %s\n", argv[0], strerror(errno));
        _exit(127);
    }
    return pid;
}

static void wait_wave(pid_t *pids, int count, const char *phase) {
    bool failed = false;
    for (int i = 0; i < count; i++) {
        int status = 0;
        if (waitpid(pids[i], &status, 0) < 0 || !WIFEXITED(status) || WEXITSTATUS(status) != 0) {
            failed = true;
        }
    }
    if (failed) {
        fprintf(stderr, "bootstrap error: parallel %s wave failed\n", phase);
        exit(1);
    }
}
#endif

int main(int argc, char **argv) {
#if defined(_WIN32)
    const char *out_gig = "zig-out\\bin\\gig.exe";
#else
    const char *out_gig = "zig-out/bin/gig";
#endif
    const char *build_dir = "build-bootstrap";
    const char *opt_flag = getenv("GIG_BOOTSTRAP_OPT");
    if (!opt_flag || opt_flag[0] == '\0') opt_flag = "-O1";
    int jobs = detect_cpu_jobs();
    bool with_gigc = false;

    for (int i = 1; i < argc; i++) {
        if (strcmp(argv[i], "-h") == 0 || strcmp(argv[i], "--help") == 0) {
            print_usage(argv[0]);
            return 0;
        } else if (strcmp(argv[i], "-o") == 0) {
            if (i + 1 >= argc) panic("missing argument after -o");
            out_gig = argv[++i];
        } else if (strcmp(argv[i], "--build-dir") == 0) {
            if (i + 1 >= argc) panic("missing argument after --build-dir");
            build_dir = argv[++i];
        } else if (strcmp(argv[i], "-j") == 0) {
            if (i + 1 >= argc) panic("missing argument after -j");
            jobs = atoi(argv[++i]);
            if (jobs < 1) jobs = 1;
            if (jobs > GIG0_SHARD_COUNT) jobs = GIG0_SHARD_COUNT;
        } else if (strncmp(argv[i], "-j", 2) == 0 && argv[i][2] != '\0') {
            jobs = atoi(argv[i] + 2);
            if (jobs < 1) jobs = 1;
            if (jobs > GIG0_SHARD_COUNT) jobs = GIG0_SHARD_COUNT;
        } else if (strcmp(argv[i], "--target") == 0) {
            if (i + 1 >= argc) panic("missing argument after --target");
            i++;
        } else if (strcmp(argv[i], "--with-gigc") == 0) {
            with_gigc = true;
        } else if (strcmp(argv[i], "-O0") == 0 || strcmp(argv[i], "-O1") == 0 ||
                   strcmp(argv[i], "-O2") == 0 || strcmp(argv[i], "-O3") == 0 ||
                   strcmp(argv[i], "-Os") == 0 || strcmp(argv[i], "-Oz") == 0) {
            opt_flag = argv[i];
        } else {
            fprintf(stderr, "bootstrap error: unknown option '%s' (try --help)\n", argv[i]);
            return 1;
        }
    }

    char hdr_gz[512];
    snprintf(hdr_gz, sizeof(hdr_gz), "stage1%cgig0_common.h.gz", PATH_SEP);
    if (!file_exists(hdr_gz)) {
        fprintf(stderr, "bootstrap error: missing bootstrap header '%s'\n", hdr_gz);
        return 1;
    }
    for (int s = 0; s < GIG0_SHARD_COUNT; s++) {
        char s_gz[512];
        snprintf(s_gz, sizeof(s_gz), "stage1%cgig0_s%02d.c.gz", PATH_SEP, s);
        if (!file_exists(s_gz)) {
            fprintf(stderr, "bootstrap error: missing bootstrap shard '%s'\n", s_gz);
            return 1;
        }
    }

    const char *cc = get_c_compiler();
    make_dir_recursive(build_dir);
    make_parent_dirs(out_gig);

    char gunzip_bin[512];
#if defined(_WIN32)
    snprintf(gunzip_bin, sizeof(gunzip_bin), "%s\\gig-gunzip.exe", build_dir);
#else
    snprintf(gunzip_bin, sizeof(gunzip_bin), "%s/gig-gunzip", build_dir);
#endif

    /* Step 1: Build standalone ISO C99 gzip decompressor */
    {
        const char *cmd[] = {
            cc, "-std=c99", "-O2", "-o", gunzip_bin, "stage1/gunzip.c", NULL
        };
        print_and_run(cmd);
    }

    /* Step 2: Decompress shared header + 64 C11 shards in parallel */
    fprintf(stderr, "==> Decompressing 65 pure-Gig C11 bootstrap files (-j%d)...\n", jobs);
    {
        char hdr_out[512];
        snprintf(hdr_out, sizeof(hdr_out), "%s%cgig0_common.h", build_dir, PATH_SEP);
        const char *hcmd[] = { gunzip_bin, hdr_gz, hdr_out, NULL };
        if (run_status(hcmd) != 0) panic("failed to decompress gig0_common.h.gz");

#if defined(_WIN32)
        for (int s = 0; s < GIG0_SHARD_COUNT; s++) {
            char in_p[512], out_p[512];
            snprintf(in_p, sizeof(in_p), "stage1\\gig0_s%02d.c.gz", s);
            snprintf(out_p, sizeof(out_p), "%s\\gig0_s%02d.c", build_dir, s);
            const char *scmd[] = { gunzip_bin, in_p, out_p, NULL };
            if (run_status(scmd) != 0) panic("failed to decompress shard");
        }
#else
        int next = 0;
        while (next < GIG0_SHARD_COUNT) {
            pid_t pids[GIG0_SHARD_COUNT];
            int count = 0;
            while (next < GIG0_SHARD_COUNT && count < jobs) {
                char in_p[512], out_p[512];
                snprintf(in_p, sizeof(in_p), "stage1/gig0_s%02d.c.gz", next);
                snprintf(out_p, sizeof(out_p), "%s/gig0_s%02d.c", build_dir, next);
                const char *scmd[] = { gunzip_bin, in_p, out_p, NULL };
                pids[count++] = spawn_async(scmd);
                next++;
            }
            wait_wave(pids, count, "gunzip");
        }
#endif
    }

    /* Step 3: Compile all 64 C11 shards in parallel across `jobs` CPU cores */
    fprintf(stderr, "==> Compiling 64 C11 shards in parallel (%s %s -j%d)...\n", cc, opt_flag, jobs);
    char inc_arg[540];
    snprintf(inc_arg, sizeof(inc_arg), "-I%s", build_dir);

    char obj_paths[GIG0_SHARD_COUNT][512];
    for (int s = 0; s < GIG0_SHARD_COUNT; s++) {
        snprintf(obj_paths[s], sizeof(obj_paths[s]), "%s%cgig0_s%02d.o", build_dir, PATH_SEP, s);
    }

#if defined(_WIN32)
    for (int s = 0; s < GIG0_SHARD_COUNT; s++) {
        char c_p[512];
        snprintf(c_p, sizeof(c_p), "%s\\gig0_s%02d.c", build_dir, s);
        const char *ccmd[] = {
            cc, "-std=c11", opt_flag, "-fno-strict-aliasing", inc_arg,
            "-Wno-unused-label", "-Wno-unused-variable", "-Wno-unused-parameter",
            "-Wno-unused-function", "-Wno-sign-compare", "-Wno-main",
            "-c", c_p, "-o", obj_paths[s], NULL
        };
        if (run_status(ccmd) != 0) panic("failed to compile C11 shard");
    }
#else
    {
        int next = 0;
        while (next < GIG0_SHARD_COUNT) {
            pid_t pids[GIG0_SHARD_COUNT];
            int count = 0;
            while (next < GIG0_SHARD_COUNT && count < jobs) {
                char c_p[512];
                snprintf(c_p, sizeof(c_p), "%s/gig0_s%02d.c", build_dir, next);
                const char *ccmd[] = {
                    cc, "-std=c11", opt_flag, "-fno-strict-aliasing", inc_arg,
                    "-Wall", "-Wextra",
                    "-Wno-unused-label", "-Wno-unused-variable", "-Wno-unused-but-set-variable",
                    "-Wno-unused-parameter", "-Wno-unused-function", "-Wno-type-limits",
                    "-Wno-sign-compare", "-Wno-missing-braces", "-Wno-missing-field-initializers",
                    "-Wno-main",
                    "-c", c_p, "-o", obj_paths[next], NULL
                };
                pids[count++] = spawn_async(ccmd);
                next++;
            }
            wait_wave(pids, count, "cc -c");
        }
    }
#endif

    /* Step 4: Link bootstrapped `gig` executable */
    {
        const char *link_cmd[GIG0_SHARD_COUNT + 16];
        int n = 0;
        link_cmd[n++] = cc;
        for (int s = 0; s < GIG0_SHARD_COUNT; s++) {
            link_cmd[n++] = obj_paths[s];
        }
        link_cmd[n++] = "-o";
        link_cmd[n++] = out_gig;
#if defined(__APPLE__)
        link_cmd[n++] = "-Wl,-stack_size,0x4000000";
        link_cmd[n++] = "-pthread";
        link_cmd[n++] = "-lm";
#elif defined(_WIN32)
        link_cmd[n++] = "-Wl,--stack,0x4000000";
        link_cmd[n++] = "-lntdll";
        link_cmd[n++] = "-lws2_32";
        link_cmd[n++] = "-lversion";
#else
        link_cmd[n++] = "-Wl,-z,stack-size=0x4000000";
        link_cmd[n++] = "-pthread";
        link_cmd[n++] = "-lm";
#endif
        link_cmd[n] = NULL;
        print_and_run(link_cmd);
    }

    /* Verify bootstrapped gig responds cleanly */
    {
        const char *cmd[] = { out_gig, "version", NULL };
        print_and_run(cmd);
    }

    /* Step 5 (optional): Use bootstrapped gig to self-compile live src/main.gig -> gigc */
    if (with_gigc) {
        char out_gigc[1024];
        char emit_arg[1100];

        const char *slash = strrchr(out_gig, '/');
        const char *bslash = strrchr(out_gig, '\\');
        const char *sep = slash;
        if (bslash && (!sep || bslash > sep)) sep = bslash;

        if (sep) {
            size_t dir_len = (size_t)(sep - out_gig);
#if defined(_WIN32)
            snprintf(out_gigc, sizeof(out_gigc), "%.*s\\gigc.exe", (int)dir_len, out_gig);
#else
            snprintf(out_gigc, sizeof(out_gigc), "%.*s/gigc", (int)dir_len, out_gig);
#endif
        } else {
#if defined(_WIN32)
            snprintf(out_gigc, sizeof(out_gigc), "gigc.exe");
#else
            snprintf(out_gigc, sizeof(out_gigc), "./gigc");
#endif
        }

        snprintf(emit_arg, sizeof(emit_arg), "-femit-bin=%s", out_gigc);
        const char *cmd[] = {
            out_gig,
            "build-exe",
            "-O", "ReleaseFast",
            "--zig-lib-dir", "lib",
            emit_arg,
            "src/main.gig",
            NULL
        };
        print_and_run(cmd);

        const char *ver_cmd[] = { out_gigc, "version", NULL };
        print_and_run(ver_cmd);
    }

    return 0;
}
