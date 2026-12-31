/*
 * Preserve the login argv[0] through the executable boundary. A shebang
 * interpreter would otherwise lose the leading '-' supplied by sshd.
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    char *entry = realpath("/proc/self/exe", NULL);
    if (!entry) {
        perror("resolve login shell");
        return EXIT_FAILURE;
    }
    char *slash = strrchr(entry, '/');
    if (!slash)
        return EXIT_FAILURE;
    *slash = '\0';

    const char sibling[] = "/.work-memory-dispatch";
    char *dispatch = malloc(strlen(entry) + sizeof sibling);
    char **args = calloc((size_t)argc + 2, sizeof *args);
    if (!dispatch || !args) {
        perror("prepare login shell");
        return EXIT_FAILURE;
    }
    strcpy(dispatch, entry);
    strcat(dispatch, sibling);
    args[0] = dispatch;
    for (int i = 0; i < argc; ++i)
        args[i + 1] = argv[i];
    execv(dispatch, args);
    perror("execute login shell");
    return EXIT_FAILURE;
}
