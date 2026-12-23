#ifndef ABELIA_CLINUXSYS_H
#define ABELIA_CLINUXSYS_H

#if defined(__linux__)
#include <sys/epoll.h>
#include <sys/eventfd.h>
#include <sys/syscall.h>
#include <sys/timerfd.h>
#include <unistd.h>

static inline int abelia_is_main_thread(void) {
    return (pid_t)syscall(SYS_gettid) == getpid();
}
#endif

#endif
