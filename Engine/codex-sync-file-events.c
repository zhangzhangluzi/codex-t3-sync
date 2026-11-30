#include <CoreServices/CoreServices.h>
#include <ImageIO/ImageIO.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>

static int thread_uuid(const char *value) {
    if (strlen(value) != 36) return 0;
    for (size_t i = 0; i < 36; ++i) {
        if (i == 8 || i == 13 || i == 18 || i == 23) {
            if (value[i] != '-') return 0;
        } else if (strchr("0123456789abcdef", value[i]) == NULL) {
            return 0;
        }
    }
    return 1;
}

static int owned_regular_file(int fd) {
    struct stat info;
    return fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_uid == getuid() && info.st_nlink == 1;
}

static int writer_busy(void) {
    if (errno != EWOULDBLOCK && errno != EAGAIN) return EXIT_FAILURE;
    puts("busy");
    return EXIT_SUCCESS;
}

static int hold_transcript_writer(const char *home, const char *thread) {
    if (!thread_uuid(thread)) return EXIT_FAILURE;
    int root = open(home, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (root == -1) return EXIT_FAILURE;
    if (mkdirat(root, "thread-writer-locks", 0700) == -1 && errno != EEXIST) return EXIT_FAILURE;
    int locks = openat(root, "thread-writer-locks", O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    close(root);
    if (locks == -1) return EXIT_FAILURE;

    // Codex holds the coordination lock while opening or removing the per-thread lease.
    int flags = O_RDWR | O_CREAT | O_NOFOLLOW | O_CLOEXEC;
    int coordination = openat(locks, ".coordination.lock", flags, 0600);
    if (coordination == -1 || !owned_regular_file(coordination)) return EXIT_FAILURE;
    if (flock(coordination, LOCK_EX | LOCK_NB) != 0) return writer_busy();
    char name[42];
    snprintf(name, sizeof(name), "%s.lock", thread);
    int lease = openat(locks, name, flags, 0600);
    if (lease == -1 || !owned_regular_file(lease)) return EXIT_FAILURE;
    if (flock(lease, LOCK_EX | LOCK_NB) != 0) return writer_busy();
    if (flock(coordination, LOCK_UN) != 0) return EXIT_FAILURE;

    puts("locked");
    fflush(stdout);
    char byte;
    ssize_t bytes;
    do {
        bytes = read(STDIN_FILENO, &byte, sizeof(byte));
    } while (bytes > 0 || (bytes == -1 && errno == EINTR));

    if (flock(coordination, LOCK_EX | LOCK_NB) == 0) {
        struct stat current;
        struct stat held;
        if (fstatat(locks, name, &current, AT_SYMLINK_NOFOLLOW) == 0 &&
            fstat(lease, &held) == 0 && current.st_dev == held.st_dev && current.st_ino == held.st_ino) {
            unlinkat(locks, name, 0);
        }
    }
    close(lease);
    close(coordination);
    close(locks);
    return bytes == 0 ? EXIT_SUCCESS : EXIT_FAILURE;
}

static void collect_removals(ConstFSEventStreamRef stream, void *context, size_t count,
                             void *paths, const FSEventStreamEventFlags flags[],
                             const FSEventStreamEventId ids[]) {
    (void)stream;
    const char *root = context;
    const size_t root_length = strlen(root);
    char **names = paths;
    int history_done = 0;

    for (size_t i = 0; i < count; ++i) {
        if ((flags[i] & kFSEventStreamEventFlagHistoryDone) != 0) history_done = 1;
        const FSEventStreamEventFlags dropped =
            kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped |
            kFSEventStreamEventFlagEventIdsWrapped;
        if ((flags[i] & dropped) != 0 ||
            (flags[i] & kFSEventStreamEventFlagMustScanSubDirs) != 0) {
            printf("gap\t%" PRIu64 "\n", ids[i]);
        }
        const FSEventStreamEventFlags removed_file =
            kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemIsFile;
        if ((flags[i] & removed_file) != removed_file ||
            strncmp(names[i], root, root_length) != 0 || names[i][root_length] != '/') {
            continue;
        }

        const char *relative = names[i] + root_length + 1;
        if (strncmp(relative, "sessions/", sizeof("sessions/") - 1) != 0 &&
            strncmp(relative, "archived_sessions/", sizeof("archived_sessions/") - 1) != 0) {
            continue;
        }

        const char *filename = strrchr(relative, '/') + 1;
        if (strncmp(filename, "rollout-", sizeof("rollout-") - 1) != 0 ||
            strspn(filename, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-.:+") != strlen(filename)) {
            continue;
        }

        printf("%" PRIu64 "\t%s\n", ids[i], filename);
    }
    if (history_done) puts("ready");
    fflush(stdout);
}

static void parent_pipe_ready(void *context) {
    (void)context;
    char byte;
    if (read(STDIN_FILENO, &byte, sizeof(byte)) == 0) {
        exit(EXIT_SUCCESS);
    }
}

static int decode_codex_image(void) {
    const size_t limit = 10 * 1024 * 1024;
    UInt8 *bytes = malloc(limit + 1);
    if (bytes == NULL) return EXIT_FAILURE;
    size_t count = 0;
    while (count <= limit) {
        const ssize_t length = read(STDIN_FILENO, bytes + count, limit + 1 - count);
        if (length == 0) break;
        if (length < 0) {
            if (errno == EINTR) continue;
            free(bytes);
            return EXIT_FAILURE;
        }
        count += (size_t)length;
    }
    if (count == 0 || count > limit) {
        free(bytes);
        return 2;
    }
    CFDataRef data = CFDataCreateWithBytesNoCopy(NULL, bytes, (CFIndex)count, kCFAllocatorNull);
    CGImageSourceRef source = data == NULL ? NULL : CGImageSourceCreateWithData(data, NULL);
    int valid = 0;
    if (source != NULL && CGImageSourceGetStatus(source) == kCGImageStatusComplete && CGImageSourceGetCount(source) > 0) {
        const int edge = 16;
        CFNumberRef max_edge = CFNumberCreate(NULL, kCFNumberIntType, &edge);
        const void *keys[] = { kCGImageSourceCreateThumbnailFromImageAlways, kCGImageSourceThumbnailMaxPixelSize,
                              kCGImageSourceShouldCacheImmediately };
        const void *values[] = { kCFBooleanTrue, max_edge, kCFBooleanTrue };
        CFDictionaryRef options = max_edge == NULL ? NULL : CFDictionaryCreate(NULL, keys, values, 3,
            &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
        CGImageRef image = options == NULL ? NULL : CGImageSourceCreateThumbnailAtIndex(source, 0, options);
        valid = image != NULL && CGImageGetWidth(image) > 0 && CGImageGetHeight(image) > 0 &&
            CGImageSourceGetStatusAtIndex(source, 0) == kCGImageStatusComplete;
        if (image != NULL) CGImageRelease(image);
        if (options != NULL) CFRelease(options);
        if (max_edge != NULL) CFRelease(max_edge);
    }
    if (source != NULL) CFRelease(source);
    if (data != NULL) CFRelease(data);
    free(bytes);
    return valid ? EXIT_SUCCESS : 2;
}

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "--decode-codex-image") == 0) return decode_codex_image();
    if (argc == 4 && strcmp(argv[1], "--hold-transcript-writer") == 0) {
        return hold_transcript_writer(argv[2], argv[3]);
    }
    if (argc == 2 && strcmp(argv[1], "--checkpoint") == 0) {
        printf("%" PRIu64 "\n", FSEventsGetCurrentEventId());
        return EXIT_SUCCESS;
    }

    if (argc != 3 || strspn(argv[2], "0123456789") != strlen(argv[2]) || argv[2][0] == '\0') {
        return EXIT_FAILURE;
    }
    errno = 0;
    const FSEventStreamEventId since = strtoull(argv[2], NULL, 10);
    if (errno != 0 || since == 0 || since == kFSEventStreamEventIdSinceNow) {
        return EXIT_FAILURE;
    }

    char *root = realpath(argv[1], NULL);
    if (root == NULL) return EXIT_FAILURE;
    CFStringRef path = CFStringCreateWithCString(NULL, root, kCFStringEncodingUTF8);
    if (path == NULL) return EXIT_FAILURE;
    const void *paths[] = { path };
    CFArrayRef roots = CFArrayCreate(NULL, paths, 1, &kCFTypeArrayCallBacks);
    if (roots == NULL) return EXIT_FAILURE;
    FSEventStreamContext context = { .version = 0, .info = root };
    FSEventStreamRef stream = FSEventStreamCreate(NULL, collect_removals, &context, roots, since, 0.25,
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer);
    CFRelease(roots);
    CFRelease(path);
    if (stream == NULL) return EXIT_FAILURE;

    dispatch_queue_t queue = dispatch_get_main_queue();
    FSEventStreamSetDispatchQueue(stream, queue);
    if (!FSEventStreamStart(stream)) return EXIT_FAILURE;

    dispatch_source_t parent = dispatch_source_create(DISPATCH_SOURCE_TYPE_READ, STDIN_FILENO, 0, queue);
    if (parent == NULL) return EXIT_FAILURE;
    dispatch_source_set_event_handler_f(parent, parent_pipe_ready);
    dispatch_activate(parent);
    dispatch_main();
}
