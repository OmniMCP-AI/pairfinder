#include <copyfile.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Only the fixture wrapper loads this shim. Let the real first copy finish,
// then hold its return while the native UI sends cancellation to the worker.
static int paced_copy(int source, int destination, copyfile_state_t state, copyfile_flags_t flags) {
    int result = fcopyfile(source, destination, state, flags);
    const char *archive = getenv("PF31_ARCHIVE_DESTINATION");
    const char *gate = getenv("PF31_GATE");
    char path[PATH_MAX];
    struct stat staged;
    if (result != 0 || !archive || !gate || fcntl(destination, F_GETPATH, path) != 0 ||
        fstat(destination, &staged) != 0 || staged.st_size <= 0) {
        return result;
    }
    char stage_prefix[PATH_MAX];
    if (snprintf(stage_prefix, sizeof(stage_prefix), "%s/.pairfinder-archive-", archive) >=
        (int)sizeof(stage_prefix) || strncmp(path, stage_prefix, strlen(stage_prefix)) != 0) {
        return result;
    }
    if (strchr(path + strlen(stage_prefix), '/') == NULL ||
        strcmp(strchr(path + strlen(stage_prefix), '/'), "/files/transfer-fixture/first.bin") != 0) {
        return result;
    }

    char pending[PATH_MAX], ready[PATH_MAX], release[PATH_MAX];
    if (snprintf(pending, sizeof(pending), "%s/pending", gate) >= (int)sizeof(pending) ||
        snprintf(ready, sizeof(ready), "%s/ready", gate) >= (int)sizeof(ready) ||
        snprintf(release, sizeof(release), "%s/release", gate) >= (int)sizeof(release)) {
        errno = ENAMETOOLONG;
        return -1;
    }
    FILE *receipt = fopen(pending, "wx");
    if (!receipt) return -1;
    fprintf(receipt, "%d\n%s\n", getpid(), path);
    if (fclose(receipt) != 0 || rename(pending, ready) != 0) return -1;
    for (int ticks = 0; ticks < 600; ++ticks) {
        if (access(release, F_OK) == 0) return result;
        usleep(50000);
    }
    errno = ETIMEDOUT;
    return -1;
}

__attribute__((used, section("__DATA,__interpose")))
static const struct { const void *replacement; const void *original; } interpose_copy = {
    (const void *)paced_copy, (const void *)fcopyfile,
};
