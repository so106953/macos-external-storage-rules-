#include <limits.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/types.h>
#include <unistd.h>

int main(void) {
    const char *home = getenv("HOME");
    if (!home || home[0] == '\0') {
        struct passwd *pw = getpwuid(getuid());
        if (pw && pw->pw_dir && pw->pw_dir[0] != '\0') {
            home = pw->pw_dir;
        }
    }
    if (!home || home[0] == '\0') {
        return 1;
    }

    char script_path[PATH_MAX];
    int n = snprintf(
        script_path,
        sizeof(script_path),
        "%s/Library/Application Support/ExternalDiskStartup/storage-sync-router.sh",
        home
    );
    if (n <= 0 || (size_t)n >= sizeof(script_path)) {
        return 1;
    }

    char *const argv[] = {"/bin/bash", script_path, NULL};
    execv("/bin/bash", argv);
    return 127;
}
