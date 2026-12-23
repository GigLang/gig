/*
 * C-only Stage-0 bootstrap driver for the Gig compiler.
 *
 * Usage:
 *   cc -o bootstrap bootstrap.c
 *   ./bootstrap [options]
 *
 * Options:
 *   -o <path>          Output path for Stage-0 gig binary (default: zig-out/bin/gig)
 *   --build-dir <dir>  Directory for intermediate C files (default: build-bootstrap)
 *   --target <id>      Override host target (e.g. x86_64-linux, aarch64-linux, aarch64-macos)
 *   --with-gigc        Also compile the pure-Gig compiler (gigc) using Stage-0 gig
 *   -O0|-O1|-O2|-Os    Optimization flag for compiling gig0.c (default: -O1)
 *   -h, --help         Print this help message
 *
 * Environment variables:
 *   CC                 C compiler executable (default: cc)
 *   GIG_HOST_TARGET    Host target override (same as --target)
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
#else
    if (mkdir(path, 0755) != 0 && errno != EEXIST) {
#endif
#if defined(_WIN32)
        struct _stat st;
        if (_stat(path, &st) == 0 && (st.st_mode & _S_IFDIR) != 0) return;
#else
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

/* Probe whether a specific flag is accepted by `cc` when compiling trivial C99 code. */
static bool cc_supports_flag(const char *cc, const char *build_dir, const char *flag) {
    char probe_c[1024];
    char probe_o[1024];
    snprintf(probe_c, sizeof(probe_c), "%s%ccc_probe.c", build_dir, PATH_SEP);
    snprintf(probe_o, sizeof(probe_o), "%s%ccc_probe.o", build_dir, PATH_SEP);

    FILE *f = fopen(probe_c, "wb");
    if (!f) return false;
    fputs("int gig_cc_probe(void) { return 0; }\n", f);
    fclose(f);

#if defined(_WIN32)
    (void)flag;
    return false;
#else
    pid_t pid = fork();
    if (pid == -1) return false;
    if (pid == 0) {
        int devnull = open("/dev/null", O_WRONLY);
        if (devnull >= 0) {
            dup2(devnull, STDOUT_FILENO);
            dup2(devnull, STDERR_FILENO);
            close(devnull);
        }
        const char *argv[] = { cc, "-Werror", flag, "-c", probe_c, "-o", probe_o, NULL };
        execvp(argv[0], (char *const *)argv);
        _exit(127);
    }
    int status = 0;
    waitpid(pid, &status, 0);
    remove(probe_c);
    remove(probe_o);
    return WIFEXITED(status) && WEXITSTATUS(status) == 0;
#endif
}

static const char *detect_host_os(void) {
    const char *env = getenv("GIG_HOST_OS");
    if (env && env[0]) return env;
#if defined(_WIN32)
    return "windows";
#elif defined(__APPLE__)
    return "macos";
#elif defined(__linux__)
    return "linux";
#elif defined(__FreeBSD__)
    return "freebsd";
#elif defined(__NetBSD__)
    return "netbsd";
#elif defined(__OpenBSD__)
    return "openbsd";
#elif defined(__DragonFly__)
    return "dragonfly";
#else
    panic("unknown host OS; specify --target <arch-os> or GIG_HOST_TARGET");
    return "";
#endif
}

static const char *detect_host_arch(void) {
    const char *env = getenv("GIG_HOST_ARCH");
    if (env && env[0]) return env;
#if defined(__x86_64__) || defined(_M_X64)
    return "x86_64";
#elif defined(__aarch64__) || defined(_M_ARM64)
    return "aarch64";
#elif defined(__riscv) && (__riscv_xlen == 64)
    return "riscv64";
#else
    panic("unknown host architecture; specify --target <arch-os> or GIG_HOST_TARGET");
    return "";
#endif
}

static const char *get_c_compiler(void) {
    const char *cc = getenv("CC");
    return (cc != NULL && cc[0] != '\0') ? cc : "cc";
}

static void print_usage(const char *prog) {
    printf(
        "Usage: %s [options]\n"
        "\n"
        "Bootstraps the Stage-0 Gig compiler (`gig`) using only a C99 compiler.\n"
        "\n"
        "Options:\n"
        "  -o <path>          Output path for Stage-0 gig binary (default: zig-out/bin/gig)\n"
        "  --build-dir <dir>  Intermediate directory (default: build-bootstrap)\n"
        "  --target <id>      Host bootstrap target (e.g. x86_64-linux)\n"
        "  --with-gigc        Also build pure-Gig compiler (`gigc`) alongside `gig`\n"
        "  -O0|-O1|-O2|-Os    C compiler optimization level for gig0.c (default: -O1)\n"
        "  -h, --help         Show this help message\n",
        prog
    );
}

int main(int argc, char **argv) {
#if defined(_WIN32)
    const char *out_gig = "zig-out\\bin\\gig.exe";
#else
    const char *out_gig = "zig-out/bin/gig";
#endif
    const char *build_dir = "build-bootstrap";
    const char *target_override = getenv("GIG_HOST_TARGET");
    const char *opt_flag = getenv("GIG_BOOTSTRAP_OPT");
    if (!opt_flag || opt_flag[0] == '\0') opt_flag = "-O1";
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
        } else if (strcmp(argv[i], "--target") == 0) {
            if (i + 1 >= argc) panic("missing argument after --target");
            target_override = argv[++i];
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

    char host_target[128];
    if (target_override && target_override[0] != '\0') {
        snprintf(host_target, sizeof(host_target), "%s", target_override);
    } else {
        snprintf(host_target, sizeof(host_target), "%s-%s", detect_host_arch(), detect_host_os());
    }

    char gig0_gz[512];
    char crt_gz[512];
    snprintf(gig0_gz, sizeof(gig0_gz), "stage1%cgig0-%s.c.gz", PATH_SEP, host_target);
    snprintf(crt_gz, sizeof(crt_gz), "stage1%ccompiler_rt-%s.c.gz", PATH_SEP, host_target);

    if (!file_exists(gig0_gz) || !file_exists(crt_gz)) {
        fprintf(
            stderr,
            "bootstrap error: missing pre-generated C bootstrap archive for target '%s'\n"
            "  expected: %s and %s\n"
            "  (to generate for this target from a machine with Zig 0.17.1:\n"
            "   zig build update-stage0 -Dstage0-targets=%s)\n",
            host_target, gig0_gz, crt_gz, host_target
        );
        return 1;
    }

    const char *cc = get_c_compiler();
    make_dir_recursive(build_dir);
    make_parent_dirs(out_gig);

    char gunzip_bin[512];
    char gig0_c[512];
    char crt_c[512];
#if defined(_WIN32)
    snprintf(gunzip_bin, sizeof(gunzip_bin), "%s\\gig-gunzip.exe", build_dir);
#else
    snprintf(gunzip_bin, sizeof(gunzip_bin), "%s/gig-gunzip", build_dir);
#endif
    snprintf(gig0_c, sizeof(gig0_c), "%s%cgig0.c", build_dir, PATH_SEP);
    snprintf(crt_c, sizeof(crt_c), "%s%ccompiler_rt.c", build_dir, PATH_SEP);

    /* Step 1: Build standalone ISO C99 gzip decompressor */
    {
        const char *cmd[] = {
            cc, "-std=c99", "-O2", "-o", gunzip_bin, "stage1/gunzip.c", NULL
        };
        print_and_run(cmd);
    }

    /* Step 2: Decompress Stage-0 C translation and compiler_rt */
    {
        const char *cmd1[] = { gunzip_bin, gig0_gz, gig0_c, NULL };
        print_and_run(cmd1);
        const char *cmd2[] = { gunzip_bin, crt_gz, crt_c, NULL };
        print_and_run(cmd2);
    }

    /* Step 3: Compile Stage-0 gig binary with the system C compiler */
    {
        bool has_no_tree_sra = cc_supports_flag(cc, build_dir, "-fno-tree-sra");
        bool has_no_packed_warn = cc_supports_flag(cc, build_dir, "-Wno-address-of-packed-member");

        const char *cmd[32];
        int n = 0;
        cmd[n++] = cc;
        cmd[n++] = "-o";
        cmd[n++] = out_gig;
        cmd[n++] = gig0_c;
        cmd[n++] = crt_c;
        cmd[n++] = "-std=c99";
        cmd[n++] = opt_flag;
        cmd[n++] = "-fno-strict-aliasing";
        cmd[n++] = "-fno-stack-protector";
        cmd[n++] = "-Istage1";
        if (has_no_tree_sra) {
            /* Workaround for GCC 10.0-15.1 union scalar replacement miscompilation (PR119085). */
            cmd[n++] = "-fno-tree-sra";
        }
        if (has_no_packed_warn) {
            /* Suppress GCC false-positive packed-member warnings on aligned C-backend fields (PR94081). */
            cmd[n++] = "-Wno-address-of-packed-member";
        }
#if defined(__APPLE__)
        cmd[n++] = "-Wl,-stack_size,0x10000000";
        cmd[n++] = "-pthread";
        cmd[n++] = "-lm";
#elif defined(_WIN32)
        cmd[n++] = "-Wl,--stack,0x10000000";
        cmd[n++] = "-lntdll";
        cmd[n++] = "-lws2_32";
        cmd[n++] = "-lversion";
#else
        cmd[n++] = "-Wl,-z,stack-size=0x10000000";
        cmd[n++] = "-pthread";
        cmd[n++] = "-lm";
#endif
        cmd[n] = NULL;
        print_and_run(cmd);
    }

    /* Verify Stage-0 gig responds cleanly */
    {
        const char *cmd[] = { out_gig, "version", NULL };
        print_and_run(cmd);
    }

    /* Step 4 (optional): Use Stage-0 gig to build pure-Gig compiler (`gigc`) */
    if (with_gigc) {
        char out_gigc[1024];
        char emit_arg[1100];
        char gigc_cache[1024];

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
        snprintf(gigc_cache, sizeof(gigc_cache), "%s%cgigc-cache", build_dir, PATH_SEP);

        const char *cmd[] = {
            out_gig,
            "build-exe",
            "-Werror",
            "--stack", "48234496",
            "--cache-dir", gigc_cache,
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
