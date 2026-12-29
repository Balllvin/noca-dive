#include <sys/stat.h>

long long nd_shm_size(int fd) {
    struct stat st;
    if (fstat(fd, &st) != 0) {
        return -1;
    }
    return (long long)st.st_size;
}
