#include <CoreFoundation/CoreFoundation.h>
#include <CoreGraphics/CoreGraphics.h>
#include <ImageIO/ImageIO.h>
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/file.h>
#include <sys/stat.h>
#include <unistd.h>
#include <uuid/uuid.h>

static int directory_identity(const char *path) {
    int folder = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC);
    if (folder == -1) return EXIT_FAILURE;
    struct stat info;
    struct attrlist attributes = { .bitmapcount = ATTR_BIT_MAP_COUNT, .volattr = ATTR_VOL_INFO | ATTR_VOL_UUID };
    struct { uint32_t length; uuid_t uuid; } volume;
    int valid = fstat(folder, &info) == 0 && S_ISDIR(info.st_mode) && info.st_birthtimespec.tv_sec > 0 &&
        fgetattrlist(folder, &attributes, &volume, sizeof(volume), 0) == 0 &&
        volume.length == sizeof(volume) && !uuid_is_null(volume.uuid);
    close(folder);
    if (!valid) return EXIT_FAILURE;
    char uuid[37];
    uuid_unparse_lower(volume.uuid, uuid);
    printf("v2:%s:%" PRIu64 ":%" PRId64 ":%ld\n", uuid, (uint64_t)info.st_ino,
           (int64_t)info.st_birthtimespec.tv_sec, info.st_birthtimespec.tv_nsec);
    return EXIT_SUCCESS;
}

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

static int pixel_dimension(CFDictionaryRef properties, CFStringRef key, int64_t *value) {
    CFTypeRef number = CFDictionaryGetValue(properties, key);
    return number != NULL && CFGetTypeID(number) == CFNumberGetTypeID() &&
        CFNumberGetValue((CFNumberRef)number, kCFNumberSInt64Type, value) && *value > 0;
}

// Read the declared size from the header so oversized images are refused before any pixels are decoded.
static int acceptable_dimensions(CGImageSourceRef source) {
    const int64_t limit = 100 * 1000 * 1000;
    const void *keys[] = { kCGImageSourceShouldCache };
    const void *values[] = { kCFBooleanFalse };
    CFDictionaryRef options = CFDictionaryCreate(NULL, keys, values, 1,
        &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    CFDictionaryRef properties = options == NULL ? NULL : CGImageSourceCopyPropertiesAtIndex(source, 0, options);
    int64_t width = 0;
    int64_t height = 0;
    const int known = properties != NULL && pixel_dimension(properties, kCGImagePropertyPixelWidth, &width) &&
        pixel_dimension(properties, kCGImagePropertyPixelHeight, &height);
    if (properties != NULL) CFRelease(properties);
    if (options != NULL) CFRelease(options);
    return known && width <= limit && height <= limit / width;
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
    if (source != NULL && CGImageSourceGetStatus(source) == kCGImageStatusComplete && CGImageSourceGetCount(source) > 0 &&
        acceptable_dimensions(source)) {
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
    if (argc == 3 && strcmp(argv[1], "--directory-identity") == 0) return directory_identity(argv[2]);
    if (argc == 2 && strcmp(argv[1], "--decode-codex-image") == 0) return decode_codex_image();
    if (argc == 4 && strcmp(argv[1], "--hold-transcript-writer") == 0) {
        return hold_transcript_writer(argv[2], argv[3]);
    }
    return EXIT_FAILURE;
}
