#include <limits.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

extern const char *greet_message(void);

int main(void) {
    char exe[PATH_MAX];
    uint32_t size = sizeof(exe);
    if (_NSGetExecutablePath(exe, &size) != 0) {
        fprintf(stderr, "_NSGetExecutablePath failed\n");
        return 1;
    }
    char real_exe[PATH_MAX];
    const char *exe_out = realpath(exe, real_exe) ? real_exe : exe;

    printf("msg: %s\n", greet_message());
    printf("exe: %s\n", exe_out);
    printf("baked_data_path: %s\n", BAKED_DATA_PATH);
    printf("baked_data_exists: %s\n", access(BAKED_DATA_PATH, R_OK) == 0 ? "yes" : "no");

    uint32_t count = _dyld_image_count();
    for (uint32_t i = 0; i < count; i++) {
        const char *img = _dyld_get_image_name(i);
        if (img && (img[0] == '/' && (img[1] != 'u' && img[1] != 'S'))) {
            printf("loaded_image: %s\n", img);
        }
    }
    return 0;
}
