#ifndef CSSH2_H
#define CSSH2_H
#include <libssh2.h>
#include <libssh2_sftp.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <poll.h>
#include <errno.h>
#include <string.h>
#include <stdlib.h>
#include <signal.h>

// Многие функции libssh2 — макросы, которые Swift не импортирует. Здесь они обёрнуты в обычные функции.

static inline LIBSSH2_SESSION *nx_session_init(void) { return libssh2_session_init_ex(NULL, NULL, NULL, NULL); }
static inline LIBSSH2_CHANNEL *nx_channel_open_session(LIBSSH2_SESSION *s) {
    return libssh2_channel_open_ex(s, "session", 7, LIBSSH2_CHANNEL_WINDOW_DEFAULT, LIBSSH2_CHANNEL_PACKET_DEFAULT, NULL, 0);
}
static inline int nx_channel_exec(LIBSSH2_CHANNEL *c, const char *cmd) {
    return libssh2_channel_process_startup(c, "exec", 4, cmd, (unsigned int)strlen(cmd));
}
static inline int nx_channel_shell(LIBSSH2_CHANNEL *c) { return libssh2_channel_process_startup(c, "shell", 5, NULL, 0); }
static inline ssize_t nx_channel_read(LIBSSH2_CHANNEL *c, int stream, char *buf, size_t n) { return libssh2_channel_read_ex(c, stream, buf, n); }
static inline ssize_t nx_channel_write(LIBSSH2_CHANNEL *c, const char *buf, size_t n) { return libssh2_channel_write_ex(c, 0, buf, n); }
static inline int nx_pty(LIBSSH2_CHANNEL *c, const char *term, int w, int h, int pw, int ph) {
    return libssh2_channel_request_pty_ex(c, term, (unsigned int)strlen(term), NULL, 0, w, h, pw, ph);
}
static inline int nx_pty_size(LIBSSH2_CHANNEL *c, int w, int h, int pw, int ph) { return libssh2_channel_request_pty_size_ex(c, w, h, pw, ph); }
static inline int nx_channel_close(LIBSSH2_CHANNEL *c) { return libssh2_channel_close(c); }
static inline int nx_channel_send_eof(LIBSSH2_CHANNEL *c) { return libssh2_channel_send_eof(c); }

static inline int nx_auth_password(LIBSSH2_SESSION *s, const char *user, const char *pass) {
    return libssh2_userauth_password_ex(s, user, (unsigned int)strlen(user), pass, (unsigned int)strlen(pass), NULL);
}
static inline char *nx_auth_list(LIBSSH2_SESSION *s, const char *user) { return libssh2_userauth_list(s, user, (unsigned int)strlen(user)); }
static inline int nx_auth_pubkey_mem(LIBSSH2_SESSION *s, const char *user, const char *priv, size_t privlen, const char *pass) {
    return libssh2_userauth_publickey_frommemory(s, user, strlen(user), NULL, 0, priv, privlen, pass);
}
static void nx_kbd_cb(const char *name, int nl, const char *instr, int il, int np,
                      const LIBSSH2_USERAUTH_KBDINT_PROMPT *prompts, LIBSSH2_USERAUTH_KBDINT_RESPONSE *resp, void **abstract) {
    const char *pw = (const char *)*abstract;
    (void)name; (void)nl; (void)instr; (void)il; (void)prompts;
    for (int i = 0; i < np; i++) {
        resp[i].text = strdup(pw ? pw : "");
        resp[i].length = (unsigned int)strlen(pw ? pw : "");
    }
}
static inline int nx_auth_kbdint(LIBSSH2_SESSION *s, const char *user, const char *pw) {
    void **a = libssh2_session_abstract(s);
    *a = (void *)pw;
    return libssh2_userauth_keyboard_interactive_ex(s, user, (unsigned int)strlen(user), nx_kbd_cb);
}

// SFTP
static inline LIBSSH2_SFTP_HANDLE *nx_sftp_open(LIBSSH2_SFTP *s, const char *path, unsigned long flags, long mode) {
    return libssh2_sftp_open_ex(s, path, (unsigned int)strlen(path), flags, mode, LIBSSH2_SFTP_OPENFILE);
}
static inline LIBSSH2_SFTP_HANDLE *nx_sftp_opendir(LIBSSH2_SFTP *s, const char *path) {
    return libssh2_sftp_open_ex(s, path, (unsigned int)strlen(path), 0, 0, LIBSSH2_SFTP_OPENDIR);
}
static inline int nx_sftp_readdir(LIBSSH2_SFTP_HANDLE *h, char *buf, size_t n, LIBSSH2_SFTP_ATTRIBUTES *a) {
    return libssh2_sftp_readdir_ex(h, buf, n, NULL, 0, a);
}
static inline int nx_sftp_stat(LIBSSH2_SFTP *s, const char *path, LIBSSH2_SFTP_ATTRIBUTES *a, int link) {
    return libssh2_sftp_stat_ex(s, path, (unsigned int)strlen(path), link ? LIBSSH2_SFTP_LSTAT : LIBSSH2_SFTP_STAT, a);
}
static inline int nx_sftp_chmod(LIBSSH2_SFTP *s, const char *path, unsigned long mode) {
    LIBSSH2_SFTP_ATTRIBUTES a; memset(&a, 0, sizeof a);
    a.flags = LIBSSH2_SFTP_ATTR_PERMISSIONS; a.permissions = mode;
    return libssh2_sftp_stat_ex(s, path, (unsigned int)strlen(path), LIBSSH2_SFTP_SETSTAT, &a);
}
static inline int nx_sftp_mkdir(LIBSSH2_SFTP *s, const char *path, long mode) { return libssh2_sftp_mkdir_ex(s, path, (unsigned int)strlen(path), mode); }
static inline int nx_sftp_rmdir(LIBSSH2_SFTP *s, const char *path) { return libssh2_sftp_rmdir_ex(s, path, (unsigned int)strlen(path)); }
static inline int nx_sftp_unlink(LIBSSH2_SFTP *s, const char *path) { return libssh2_sftp_unlink_ex(s, path, (unsigned int)strlen(path)); }
/// Переименование с заменой цели (расширение posix-rename@openssh.com).
static inline int nx_sftp_posix_rename(LIBSSH2_SFTP *s, const char *from, const char *to) {
    return libssh2_sftp_posix_rename_ex(s, from, strlen(from), to, strlen(to));
}
static inline int nx_sftp_rename(LIBSSH2_SFTP *s, const char *from, const char *to) {
    return libssh2_sftp_rename_ex(s, from, (unsigned int)strlen(from), to, (unsigned int)strlen(to),
                                  LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC | LIBSSH2_SFTP_RENAME_NATIVE);
}
static inline int nx_sftp_realpath(LIBSSH2_SFTP *s, const char *path, char *out, unsigned int n) {
    return libssh2_sftp_symlink_ex(s, path, (unsigned int)strlen(path), out, n, LIBSSH2_SFTP_REALPATH);
}
static inline ssize_t nx_sftp_read(LIBSSH2_SFTP_HANDLE *h, char *b, size_t n) { return libssh2_sftp_read(h, b, n); }
static inline ssize_t nx_sftp_write(LIBSSH2_SFTP_HANDLE *h, const char *b, size_t n) { return libssh2_sftp_write(h, b, n); }
static inline int nx_sftp_close(LIBSSH2_SFTP_HANDLE *h) { return libssh2_sftp_close_handle(h); }

static inline int nx_set_blocking(int fd, int blocking) {
    int f = fcntl(fd, F_GETFL, 0);
    return fcntl(fd, F_SETFL, blocking ? (f & ~O_NONBLOCK) : (f | O_NONBLOCK));
}
static inline int nx_close_fd(int fd) { return close(fd); }
static inline int nx_connect_fd(int fd, const struct sockaddr *a, socklen_t l) { return connect(fd, a, l); }
static inline int nx_errno(void) { return errno; }
static inline void nx_ignore_sigpipe(void) { signal(SIGPIPE, SIG_IGN); }
static inline ssize_t nx_read_fd(int fd, void *b, size_t n) { return read(fd, b, n); }
static inline ssize_t nx_write_fd(int fd, const void *b, size_t n) { return write(fd, b, n); }
#endif
