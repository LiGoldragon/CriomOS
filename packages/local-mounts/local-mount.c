#define _GNU_SOURCE
#include <dirent.h>
#include <err.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <linux/openat2.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/fsuid.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <sys/syscall.h>
#include <unistd.h>

struct destination {
    const char *home;
    const char *path;
    const char *state;
};

struct declaration {
    struct destination destination;
    const char *source;
    const char *user;
    const char *access;
};

static int open_directory(int parent, const char *path, uint64_t resolution)
{
    struct open_how how = {
        .flags = O_PATH | O_DIRECTORY | O_CLOEXEC,
        .resolve = RESOLVE_NO_SYMLINKS | resolution,
    };
    return syscall(SYS_openat2, parent, path, &how, sizeof(how));
}

static int directory_beneath(int parent, const char *path)
{
    return open_directory(parent, path, RESOLVE_BENEATH);
}

static const char *home_relative(const char *home, const char *path)
{
    size_t length = strlen(home);
    if (length < 2 || home[0] != '/' || home[length - 1] == '/' ||
        strncmp(home, path, length) || path[length] != '/' || !path[length + 1])
        errx(EXIT_FAILURE, "Not a path in the account's Home: %s", path);
    return path + length + 1;
}

static struct statx identity(int directory)
{
    struct statx status;
    const unsigned int mask = STATX_INO | STATX_MNT_ID_UNIQUE;
    if (statx(directory, "", AT_EMPTY_PATH, mask, &status) < 0)
        err(EXIT_FAILURE, "Inspecting directory handle");
    if ((status.stx_mask & mask) != mask)
        errx(EXIT_FAILURE, "The kernel did not report a unique mount identity");
    return status;
}

static bool same_inode(struct statx first, struct statx second)
{
    return first.stx_ino == second.stx_ino &&
           first.stx_dev_major == second.stx_dev_major &&
           first.stx_dev_minor == second.stx_dev_minor;
}

static bool empty_directory(int directory)
{
    int readable = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (readable < 0)
        err(EXIT_FAILURE, "Opening destination for inspection");
    DIR *entries = fdopendir(readable);
    if (!entries)
        err(EXIT_FAILURE, "Inspecting destination");
    bool empty = true;
    struct dirent *entry;
    errno = 0;
    while ((entry = readdir(entries))) {
        if (strcmp(entry->d_name, ".") && strcmp(entry->d_name, "..")) {
            empty = false;
            break;
        }
    }
    if (errno)
        err(EXIT_FAILURE, "Reading destination");
    if (closedir(entries) < 0)
        err(EXIT_FAILURE, "Closing destination");
    return empty;
}

static int open_or_create(int parent, const char *name, const struct passwd *account)
{
    int fd = directory_beneath(parent, name);
    if (fd >= 0 || errno != ENOENT)
        return fd;

    /* Create as the actual account, never chown a name in a writable parent. */
    gid_t group = getegid();
    uid_t user = geteuid();
    setfsgid(account->pw_gid);
    setfsuid(account->pw_uid);
    if ((uid_t)setfsuid((uid_t)-1) != account->pw_uid ||
        (gid_t)setfsgid((gid_t)-1) != account->pw_gid)
        errx(EXIT_FAILURE, "Cannot create the destination as %s", account->pw_name);
    int result = mkdirat(parent, name, 0700);
    int saved = errno;
    setfsuid(user);
    setfsgid(group);
    if (result < 0 && saved != EEXIST) {
        errno = saved;
        err(EXIT_FAILURE, "Creating destination directory as %s", account->pw_name);
    }
    return directory_beneath(parent, name);
}

static void set_access(int mount, const char *access)
{
    struct mount_attr attributes = {0};
    if (!strcmp(access, "ReadOnly"))
        attributes.attr_set = MOUNT_ATTR_RDONLY;
    else if (!strcmp(access, "ReadWrite"))
        attributes.attr_clr = MOUNT_ATTR_RDONLY;
    else
        errx(EXIT_FAILURE, "Unknown mount access: %s", access);

    if (mount_setattr(mount, "", AT_EMPTY_PATH, &attributes, sizeof(attributes)) < 0)
        err(EXIT_FAILURE, "Setting bind access to %s", access);
}

static int detach(int mount)
{
    char handle[64];
    snprintf(handle, sizeof(handle), "/proc/self/fd/%d", mount);
    return umount2(handle, MNT_DETACH);
}

static void remember_mount(const char *state, uint64_t mount)
{
    FILE *record = fopen(state, "w");
    if (!record)
        err(EXIT_FAILURE, "Opening unit mount record");
    if (fprintf(record, "%" PRIu64 "\n", mount) < 0 || fclose(record) == EOF)
        err(EXIT_FAILURE, "Writing unit mount record");
}

static void attach(const struct declaration *declaration)
{
    const struct destination *destination = &declaration->destination;
    const char *source_path = home_relative(destination->home, declaration->source);
    char *target_path = strdup(home_relative(destination->home, destination->path));
    if (!target_path)
        err(EXIT_FAILURE, "Copying destination");
    char *name = strrchr(target_path, '/');
    const char *parent_path = ".";
    if (name) {
        *name++ = '\0';
        parent_path = target_path;
    } else {
        name = target_path;
    }

    const struct passwd *account = getpwnam(declaration->user);
    if (!account || strcmp(account->pw_dir, destination->home))
        errx(EXIT_FAILURE, "Account %s does not have the declared Home", declaration->user);

    int home = open_directory(AT_FDCWD, destination->home, 0);
    if (home < 0)
        err(EXIT_FAILURE, "Opening Home %s", destination->home);
    int source = directory_beneath(home, source_path);
    if (source < 0)
        err(EXIT_FAILURE, "Opening source %s", declaration->source);
    int parent = directory_beneath(home, parent_path);
    if (parent < 0)
        err(EXIT_FAILURE, "Opening destination parent for %s", destination->path);
    int target = open_or_create(parent, name, account);
    if (target < 0)
        err(EXIT_FAILURE, "Opening destination %s", destination->path);

    struct statx target_identity = identity(target);
    struct statx source_identity = identity(source);
    if (identity(parent).stx_mnt_id != target_identity.stx_mnt_id) {
        if (!same_inode(source_identity, target_identity))
            errx(EXIT_FAILURE, "A different mount occupies %s", destination->path);
        set_access(target, declaration->access);
        remember_mount(destination->state, target_identity.stx_mnt_id);
        printf("Adopted %s on %s\n", declaration->source, destination->path);
        return;
    }

    int mount = open_tree(source, "", AT_EMPTY_PATH | OPEN_TREE_CLONE | OPEN_TREE_CLOEXEC);
    if (mount < 0)
        err(EXIT_FAILURE, "Cloning bind source %s", declaration->source);
    set_access(mount, declaration->access);
    uint64_t mount_id = identity(mount).stx_mnt_id;
    remember_mount(destination->state, mount_id);

    if (!empty_directory(target))
        errx(EXIT_FAILURE, "Destination is not empty: %s", destination->path);
    if (move_mount(mount, "", target, "", MOVE_MOUNT_F_EMPTY_PATH | MOVE_MOUNT_T_EMPTY_PATH) < 0)
        err(EXIT_FAILURE, "Attaching bind to %s", destination->path);

    /* A concurrent rename must not leave our detached tree on a moved path. */
    int visible_home = open_directory(AT_FDCWD, destination->home, 0);
    int visible = visible_home < 0 ? -1
        : directory_beneath(visible_home, home_relative(destination->home, destination->path));
    if (visible < 0 || identity(visible).stx_mnt_id != mount_id) {
        if (detach(mount) < 0)
            err(EXIT_FAILURE, "Detaching bind after destination changed: %s", destination->path);
        errx(EXIT_FAILURE, "Destination changed during bind: %s", destination->path);
    }
    printf("Mounted %s on %s\n", declaration->source, destination->path);
}

static void stop(const struct destination *destination)
{
    FILE *record = fopen(destination->state, "r");
    if (!record) {
        if (errno == ENOENT)
            return;
        err(EXIT_FAILURE, "Opening unit mount record");
    }
    uint64_t mount;
    if (fscanf(record, "%" SCNu64, &mount) != 1)
        errx(EXIT_FAILURE, "Invalid unit mount record");
    fclose(record);

    const char *relative = home_relative(destination->home, destination->path);
    int home = open_directory(AT_FDCWD, destination->home, 0);
    int target = home < 0 ? -1 : directory_beneath(home, relative);
    if (target < 0 && errno == ENOENT)
        return;
    if (target < 0)
        err(EXIT_FAILURE, "Opening destination at stop: %s", destination->path);
    if (identity(target).stx_mnt_id != mount) {
        warnx("Not detaching %s: the unit's mount is no longer there", destination->path);
        return;
    }
    if (detach(target) < 0)
        err(EXIT_FAILURE, "Detaching bind from %s", destination->path);
}

int main(int argc, char *argv[])
{
    if (argc == 8 && !strcmp(argv[1], "attach"))
        attach(&(struct declaration) {
            .destination = { .home = argv[2], .path = argv[3], .state = argv[4] },
            .source = argv[5], .user = argv[6], .access = argv[7],
        });
    else if (argc == 5 && !strcmp(argv[1], "detach"))
        stop(&(struct destination) { .home = argv[2], .path = argv[3], .state = argv[4] });
    else
        errx(EXIT_FAILURE, "Expected attach HOME DESTINATION STATE SOURCE USER ACCESS or detach HOME DESTINATION STATE");
}
