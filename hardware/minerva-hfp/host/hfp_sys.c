/*
 * Minimal strict-C99 POSIX / macOS serial & poll shim for minerva-hfp.
 * Provides only the syscalls missing from Kernite's built-in runtime:
 *   - raw serial port open with macOS IOSSIOSPEED (921600 / 1500000 bps)
 *   - poll(2) multiplexing over serial + stdin/PCM pipes
 *   - raw fd read/write, monotonic clock, and SIGINT flag
 */

#ifdef __APPLE__
#ifndef _DARWIN_C_SOURCE
#define _DARWIN_C_SOURCE 1
#endif
#else
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE 1
#endif
#ifndef _POSIX_C_SOURCE
#define _POSIX_C_SOURCE 200809L
#endif
#endif

#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <termios.h>
#include <time.h>
#include <unistd.h>

#ifdef __APPLE__
#include <IOKit/serial/ioss.h>
#endif

typedef struct {
    uint8_t *data;
    uint32_t len;
    uint32_t cap;
} DynBuf_uint8_t;

static volatile sig_atomic_t g_interrupted = 0;

static void on_sigint(int sig)
{
    (void)sig;
    g_interrupted = 1;
}

static void ensure_cap(DynBuf_uint8_t *restrict b, uint32_t need)
{
    if (need <= b->cap) {
        return;
    }
    uint32_t nc = b->cap ? b->cap : 64u;
    while (nc < need) {
        if (nc > 2147483647u) {
            abort();
        }
        nc *= 2u;
    }
    uint8_t *nd = (uint8_t *)realloc(b->data, (size_t)nc);
    if (!nd) {
        abort();
    }
    b->data = nd;
    b->cap = nc;
}

static const char *buf_to_cstr(const DynBuf_uint8_t *restrict s, char *stack_buf,
                               size_t stack_sz, char **heap_out)
{
    *heap_out = NULL;
    if ((size_t)s->len + 1u <= stack_sz) {
        if (s->len > 0u) {
            memcpy(stack_buf, s->data, (size_t)s->len);
        }
        stack_buf[s->len] = '\0';
        return stack_buf;
    }
    char *hb = (char *)malloc((size_t)s->len + 1u);
    if (!hb) {
        abort();
    }
    memcpy(hb, s->data, (size_t)s->len);
    hb[s->len] = '\0';
    *heap_out = hb;
    return hb;
}

static speed_t std_baud_code(uint32_t baud)
{
    switch (baud) {
    case 9600u:   return B9600;
    case 19200u:  return B19200;
    case 38400u:  return B38400;
    case 57600u:  return B57600;
    case 115200u: return B115200;
    case 230400u: return B230400;
#ifdef B460800
    case 460800u: return B460800;
#endif
#ifdef B921600
    case 921600u: return B921600;
#endif
    default:      return B115200;
    }
}

int32_t hfp_sys_serial_open(const DynBuf_uint8_t *restrict dev, uint32_t baud)
{
    char sbuf[512];
    char *hbuf = NULL;
    const char *path = buf_to_cstr(dev, sbuf, sizeof(sbuf), &hbuf);

    int fd = open(path, O_RDWR | O_NOCTTY | O_NONBLOCK);
    free(hbuf);
    if (fd < 0) {
        return -1;
    }

    struct termios tio;
    if (tcgetattr(fd, &tio) != 0) {
        close(fd);
        return -1;
    }

    cfmakeraw(&tio);
    tio.c_cflag |= (tcflag_t)(CLOCAL | CREAD | CS8);
    tio.c_cflag &= (tcflag_t)(~(PARENB | CSTOPB | HUPCL));
#ifdef CRTSCTS
    tio.c_cflag &= (tcflag_t)(~CRTSCTS);
#endif
    tio.c_cc[VMIN] = 0;
    tio.c_cc[VTIME] = 0;

    speed_t base_spd = std_baud_code(baud);
    (void)cfsetispeed(&tio, base_spd);
    (void)cfsetospeed(&tio, base_spd);

    if (tcsetattr(fd, TCSANOW, &tio) != 0) {
        close(fd);
        return -1;
    }

#ifdef __APPLE__
    speed_t custom_spd = (speed_t)baud;
    if (ioctl(fd, IOSSIOSPEED, &custom_spd) != 0) {
        close(fd);
        return -1;
    }
    unsigned long latency_us = 1000ul;
    (void)ioctl(fd, IOSSDATALAT, &latency_us);
#endif

    /* Keep DTR & RTS both low so Espressif auto-reset transistor stays idle. */
    int mctl = TIOCM_DTR | TIOCM_RTS;
    (void)ioctl(fd, TIOCMBIC, &mctl);

    return (int32_t)fd;
}

void hfp_sys_serial_close(int32_t fd)
{
    if (fd >= 0) {
        close((int)fd);
    }
}

int32_t hfp_sys_serial_write(int32_t fd, const DynBuf_uint8_t *restrict buf)
{
    if (fd < 0) {
        return -1;
    }
    uint32_t off = 0u;
    while (off < buf->len) {
        ssize_t n = write((int)fd, buf->data + off, (size_t)(buf->len - off));
        if (n > 0) {
            off += (uint32_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        if (n < 0 && (errno == EAGAIN || errno == EWOULDBLOCK)) {
            struct pollfd pfd;
            pfd.fd = (int)fd;
            pfd.events = POLLOUT;
            pfd.revents = 0;
            int pr = poll(&pfd, 1, 200);
            if (pr <= 0) {
                return -1;
            }
            continue;
        }
        return -1;
    }
    return (int32_t)off;
}

int32_t hfp_sys_serial_read(int32_t fd, DynBuf_uint8_t *restrict buf,
                            uint32_t max_bytes, uint32_t timeout_ms)
{
    buf->len = 0u;
    if (fd < 0 || max_bytes == 0u) {
        return -1;
    }
    struct pollfd pfd;
    pfd.fd = (int)fd;
    pfd.events = POLLIN;
    pfd.revents = 0;

    int pr = poll(&pfd, 1, (int)timeout_ms);
    if (pr == 0) {
        return 0;
    }
    if (pr < 0) {
        return (errno == EINTR) ? 0 : -1;
    }
    if ((pfd.revents & (POLLERR | POLLHUP | POLLNVAL)) != 0 && (pfd.revents & POLLIN) == 0) {
        return -1;
    }

    ensure_cap(buf, max_bytes);
    ssize_t n = read((int)fd, buf->data, (size_t)max_bytes);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return 0;
        }
        return -1;
    }
    buf->len = (uint32_t)n;
    return (int32_t)n;
}

/* Returns bitmask: bit 0=fd1 readable, bit 1=fd2 readable, bit 2=fd1 err, bit 3=fd2 err. */
uint32_t hfp_sys_poll2(int32_t fd1, int32_t fd2, uint32_t timeout_ms)
{
    struct pollfd pfds[2];
    nfds_t nfds = 0;
    int idx1 = -1;
    int idx2 = -1;

    if (fd1 >= 0) {
        idx1 = (int)nfds;
        pfds[nfds].fd = (int)fd1;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;
    }
    if (fd2 >= 0) {
        idx2 = (int)nfds;
        pfds[nfds].fd = (int)fd2;
        pfds[nfds].events = POLLIN;
        pfds[nfds].revents = 0;
        nfds++;
    }
    if (nfds == 0) {
        return 0u;
    }

    int pr = poll(pfds, nfds, (int)timeout_ms);
    if (pr <= 0) {
        return 0u;
    }

    uint32_t mask = 0u;
    if (idx1 >= 0) {
        if ((pfds[idx1].revents & POLLIN) != 0) mask |= 1u;
        if ((pfds[idx1].revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) mask |= 4u;
    }
    if (idx2 >= 0) {
        if ((pfds[idx2].revents & POLLIN) != 0) mask |= 2u;
        if ((pfds[idx2].revents & (POLLERR | POLLHUP | POLLNVAL)) != 0) mask |= 8u;
    }
    return mask;
}

int32_t hfp_sys_open_ro(const DynBuf_uint8_t *restrict path)
{
    char sbuf[512];
    char *hbuf = NULL;
    const char *cp = buf_to_cstr(path, sbuf, sizeof(sbuf), &hbuf);
    int fd = open(cp, O_RDONLY);
    free(hbuf);
    return (int32_t)fd;
}

int32_t hfp_sys_open_wo(const DynBuf_uint8_t *restrict path)
{
    char sbuf[512];
    char *hbuf = NULL;
    const char *cp = buf_to_cstr(path, sbuf, sizeof(sbuf), &hbuf);
    int fd = open(cp, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    free(hbuf);
    return (int32_t)fd;
}

int32_t hfp_sys_fd_read(int32_t fd, DynBuf_uint8_t *restrict buf, uint32_t max_bytes)
{
    buf->len = 0u;
    if (fd < 0 || max_bytes == 0u) {
        return -1;
    }
    ensure_cap(buf, max_bytes);
    ssize_t n = read((int)fd, buf->data, (size_t)max_bytes);
    if (n < 0) {
        if (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
            return -2;
        }
        return -1;
    }
    buf->len = (uint32_t)n;
    return (int32_t)n;
}

int32_t hfp_sys_fd_write(int32_t fd, const DynBuf_uint8_t *restrict buf)
{
    if (fd < 0) {
        return -1;
    }
    uint32_t off = 0u;
    while (off < buf->len) {
        ssize_t n = write((int)fd, buf->data + off, (size_t)(buf->len - off));
        if (n > 0) {
            off += (uint32_t)n;
            continue;
        }
        if (n < 0 && errno == EINTR) {
            continue;
        }
        return -1;
    }
    return (int32_t)off;
}

void hfp_sys_fd_close(int32_t fd)
{
    if (fd >= 0) {
        close((int)fd);
    }
}

void hfp_sys_set_nonblock(int32_t fd, bool on)
{
    if (fd < 0) {
        return;
    }
    int flags = fcntl((int)fd, F_GETFL, 0);
    if (flags < 0) {
        return;
    }
    if (on) {
        (void)fcntl((int)fd, F_SETFL, flags | O_NONBLOCK);
    } else {
        (void)fcntl((int)fd, F_SETFL, flags & ~O_NONBLOCK);
    }
}

int32_t hfp_sys_stdin_fd(void)
{
    return (int32_t)STDIN_FILENO;
}

int32_t hfp_sys_stdout_fd(void)
{
    return (int32_t)STDOUT_FILENO;
}

void hfp_sys_stdout_write(const DynBuf_uint8_t *restrict buf)
{
    (void)hfp_sys_fd_write(STDOUT_FILENO, buf);
}

void hfp_sys_stderr_write(const DynBuf_uint8_t *restrict buf)
{
    (void)hfp_sys_fd_write(STDERR_FILENO, buf);
}

uint64_t hfp_sys_mono_ms(void)
{
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) {
        return 0u;
    }
    return (uint64_t)ts.tv_sec * 1000u + (uint64_t)(ts.tv_nsec / 1000000L);
}

void hfp_sys_sleep_ms(uint32_t ms)
{
    struct timespec req;
    req.tv_sec = (time_t)(ms / 1000u);
    req.tv_nsec = (long)((ms % 1000u) * 1000000u);
    (void)nanosleep(&req, NULL);
}

void hfp_sys_install_sigint(void)
{
    struct sigaction sa;
    memset(&sa, 0, sizeof(sa));
    sa.sa_handler = on_sigint;
    sigemptyset(&sa.sa_mask);
    (void)sigaction(SIGINT, &sa, NULL);
    (void)sigaction(SIGTERM, &sa, NULL);
}

bool hfp_sys_interrupted(void)
{
    return g_interrupted != 0;
}
