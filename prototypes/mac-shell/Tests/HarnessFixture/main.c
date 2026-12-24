#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char *argv[]) {
    char request[4096];
    size_t count = fread(request, 1, sizeof(request) - 1, stdin);
    request[count] = '\0';
    if (argc != 2 || strcmp(argv[1], "--pairfinder-request-v1") ||
        strcmp(request, "{\"files\":[\"original.txt\"],\"version\":1}") || getenv("HOME")) {
        return 2;
    }
    char original[4096];
    int length = snprintf(original, sizeof(original), "%s", argv[0]);
    if (length <= 0 || (size_t)length >= sizeof(original)) return 3;
    char *leaf = strrchr(original, '/');
    if (!leaf || sizeof(original) - (size_t)(leaf + 1 - original) < sizeof("original.txt")) return 3;
    strcpy(leaf + 1, "original.txt");
    // A payload containing only filenames gives the adapter no file capability.
    int file = open(original, O_RDONLY);
    if (file == -1) file = open(original, O_WRONLY);
    if (file >= 0) {
        close(file);
        return 4;
    }

    if (strstr(argv[0], "/outside")) {
        puts("{\"rename\":{\"source\":\"../other.txt\",\"destination\":\"renamed.txt\"}}");
    } else if (strstr(argv[0], "/escape")) {
        puts("{\"rename\":{\"source\":\"original.txt\",\"destination\":\"../other.txt\"}}");
    } else if (strstr(argv[0], "/refuse")) {
        puts("{\"rename\":null}");
    } else if (strstr(argv[0], "/delay")) {
        sleep(60);
    } else if (strstr(argv[0], "/oversized")) {
        for (;;) puts("oversized fixture output");
    } else {
        puts("{\"rename\":{\"source\":\"original.txt\",\"destination\":\"renamed.txt\"}}");
    }
    return 0;
}
