#include "SSHBridge.h"

#include <libssh2.h>
#include <libssh2_sftp.h>

#include <sys/types.h>
#include <sys/socket.h>
#include <sys/select.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <arpa/inet.h>
#include <netdb.h>
#include <unistd.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <errno.h>

struct SSHConn {
    int sock;
    LIBSSH2_SESSION *session;
    LIBSSH2_SFTP *sftp;
    pthread_mutex_t lock;
};

static pthread_once_t g_once = PTHREAD_ONCE_INIT;
static void ssh_global_init(void) { libssh2_init(0); }

static void seterr(char *err, int errlen, const char *msg) {
    if (err && errlen > 0) snprintf(err, errlen, "%s", msg ? msg : "未知错误");
}

static void last_error(LIBSSH2_SESSION *s, char *err, int errlen, const char *fallback) {
    char *msg = NULL;
    int len = 0;
    if (s && libssh2_session_last_error(s, &msg, &len, 0) == 0 && msg && len > 0) {
        seterr(err, errlen, msg);
    } else {
        seterr(err, errlen, fallback);
    }
}

// MARK: - 简单字符串缓冲

typedef struct {
    char *buf;
    size_t len;
    size_t cap;
} SB;

static void sb_init(SB *sb) {
    sb->cap = 512;
    sb->len = 0;
    sb->buf = (char *)malloc(sb->cap);
    if (sb->buf) sb->buf[0] = '\0';
}

static void sb_need(SB *sb, size_t extra) {
    if (!sb->buf) return;
    if (sb->len + extra + 1 <= sb->cap) return;
    size_t cap = sb->cap;
    while (cap < sb->len + extra + 1) cap *= 2;
    char *nb = (char *)realloc(sb->buf, cap);
    if (nb) { sb->buf = nb; sb->cap = cap; }
}

static void sb_raw(SB *sb, const char *s, size_t n) {
    sb_need(sb, n);
    if (!sb->buf) return;
    memcpy(sb->buf + sb->len, s, n);
    sb->len += n;
    sb->buf[sb->len] = '\0';
}

static void sb_str(SB *sb, const char *s) { sb_raw(sb, s, strlen(s)); }

static void sb_json(SB *sb, const char *s) {
    if (!s) { sb_str(sb, "\"\""); return; }
    sb_str(sb, "\"");
    for (const unsigned char *p = (const unsigned char *)s; *p; p++) {
        unsigned char ch = *p;
        if (ch == '"' || ch == '\\') {
            char t[3] = { '\\', (char)ch, 0 };
            sb_str(sb, t);
        } else if (ch == '\n') {
            sb_str(sb, "\\n");
        } else if (ch == '\r') {
            sb_str(sb, "\\r");
        } else if (ch == '\t') {
            sb_str(sb, "\\t");
        } else if (ch < 0x20) {
            char t[8];
            snprintf(t, sizeof t, "\\u%04x", ch);
            sb_str(sb, t);
        } else {
            sb_raw(sb, (const char *)p, 1);
        }
    }
    sb_str(sb, "\"");
}

// MARK: - 连接

static int tcp_connect(const char *host, int port, int timeout_ms, char *err, int errlen) {
    struct addrinfo hints, *res = NULL, *p;
    memset(&hints, 0, sizeof hints);
    hints.ai_family = AF_UNSPEC;
    hints.ai_socktype = SOCK_STREAM;
    char portstr[16];
    snprintf(portstr, sizeof portstr, "%d", port);

    int rc = getaddrinfo(host, portstr, &hints, &res);
    if (rc != 0) {
        seterr(err, errlen, gai_strerror(rc));
        return -1;
    }

    int fd = -1;
    for (p = res; p; p = p->ai_next) {
        fd = socket(p->ai_family, p->ai_socktype, p->ai_protocol);
        if (fd < 0) continue;
        int flags = fcntl(fd, F_GETFL, 0);
        fcntl(fd, F_SETFL, flags | O_NONBLOCK);
        int r = connect(fd, p->ai_addr, p->ai_addrlen);
        if (r < 0 && errno == EINPROGRESS) {
            fd_set wf;
            FD_ZERO(&wf);
            FD_SET(fd, &wf);
            struct timeval tv;
            tv.tv_sec = timeout_ms / 1000;
            tv.tv_usec = (timeout_ms % 1000) * 1000;
            r = select(fd + 1, NULL, &wf, NULL, &tv);
            if (r == 1) {
                int soerr = 0;
                socklen_t l = sizeof soerr;
                getsockopt(fd, SOL_SOCKET, SO_ERROR, &soerr, &l);
                r = (soerr == 0) ? 0 : -1;
            } else {
                r = -1;
            }
        }
        if (r == 0) {
            fcntl(fd, F_SETFL, flags);
            break;
        }
        close(fd);
        fd = -1;
    }
    freeaddrinfo(res);

    if (fd < 0) seterr(err, errlen, "无法连接主机（检查地址/端口/网络）");
    return fd;
}

SSHConn *ssh_open(const char *host, int port, const char *user, const char *pass,
                  int timeout_ms, char *err, int errlen) {
    pthread_once(&g_once, ssh_global_init);
    if (!host || !user) { seterr(err, errlen, "参数缺失"); return NULL; }
    if (timeout_ms <= 0) timeout_ms = 15000;

    int fd = tcp_connect(host, port, timeout_ms, err, errlen);
    if (fd < 0) return NULL;

    LIBSSH2_SESSION *s = libssh2_session_init();
    if (!s) {
        close(fd);
        seterr(err, errlen, "SSH 会话初始化失败");
        return NULL;
    }
    libssh2_session_set_blocking(s, 1);
    libssh2_session_set_timeout(s, timeout_ms);

    if (libssh2_session_handshake(s, fd) != 0) {
        last_error(s, err, errlen, "SSH 握手失败（服务器可能不支持该算法）");
        libssh2_session_free(s);
        close(fd);
        return NULL;
    }

    if (libssh2_userauth_password(s, user, pass ? pass : "") != 0) {
        last_error(s, err, errlen, "登录失败（用户名或密码错误）");
        libssh2_session_disconnect(s, "auth failed");
        libssh2_session_free(s);
        close(fd);
        return NULL;
    }

    LIBSSH2_SFTP *sftp = libssh2_sftp_init(s);
    if (!sftp) {
        last_error(s, err, errlen, "服务器未开启 SFTP 子系统");
        libssh2_session_disconnect(s, "no sftp");
        libssh2_session_free(s);
        close(fd);
        return NULL;
    }

    SSHConn *c = (SSHConn *)calloc(1, sizeof(SSHConn));
    if (!c) {
        libssh2_sftp_shutdown(sftp);
        libssh2_session_free(s);
        close(fd);
        seterr(err, errlen, "内存不足");
        return NULL;
    }
    c->sock = fd;
    c->session = s;
    c->sftp = sftp;
    pthread_mutex_init(&c->lock, NULL);
    return c;
}

void ssh_close(SSHConn *c) {
    if (!c) return;
    if (c->sftp) libssh2_sftp_shutdown(c->sftp);
    if (c->session) {
        libssh2_session_disconnect(c->session, "bye");
        libssh2_session_free(c->session);
    }
    if (c->sock >= 0) close(c->sock);
    pthread_mutex_destroy(&c->lock);
    free(c);
}

void ssh_free_string(char *s) { if (s) free(s); }

// MARK: - 列目录

static int do_list(SSHConn *c, const char *path, char **out_json, char *err, int errlen) {
    const char *p = (path && path[0]) ? path : ".";
    LIBSSH2_SFTP_HANDLE *h = libssh2_sftp_open_ex(c->sftp, p, (unsigned int)strlen(p), 0, 0,
                                                  LIBSSH2_SFTP_OPENDIR);
    if (!h) {
        last_error(c->session, err, errlen, "无法打开目录");
        return -1;
    }

    SB sb;
    sb_init(&sb);
    sb_str(&sb, "[");

    char name[4096];
    char longentry[4096];
    LIBSSH2_SFTP_ATTRIBUTES attrs;
    int first = 1;
    int count = 0;

    for (;;) {
        memset(&attrs, 0, sizeof attrs);
        int n = libssh2_sftp_readdir_ex(h, name, sizeof(name) - 1, longentry, sizeof(longentry) - 1, &attrs);
        if (n == 0) break;
        if (n < 0) {
            last_error(c->session, err, errlen, "读取目录失败");
            libssh2_sftp_closedir(h);
            if (sb.buf) free(sb.buf);
            return -1;
        }
        name[n < (int)sizeof(name) ? n : (int)sizeof(name) - 1] = '\0';
        if (strcmp(name, ".") == 0 || strcmp(name, "..") == 0) continue;

        int is_dir = 0, is_link = 0;
        unsigned long perms = 0;
        if (attrs.flags & LIBSSH2_SFTP_ATTR_PERMISSIONS) {
            perms = (unsigned long)attrs.permissions;
            is_dir = S_ISDIR(perms) ? 1 : 0;
            is_link = S_ISLNK(perms) ? 1 : 0;
        }
        long long size = 0;
        if (attrs.flags & LIBSSH2_SFTP_ATTR_SIZE) size = (long long)attrs.filesize;
        long long mtime = 0;
        if (attrs.flags & LIBSSH2_SFTP_ATTR_ACMODTIME) mtime = (long long)attrs.mtime;

        if (!first) sb_str(&sb, ",");
        first = 0;
        sb_str(&sb, "{\"name\":");
        sb_json(&sb, name);
        sb_str(&sb, ",\"dir\":");
        sb_str(&sb, is_dir ? "true" : "false");
        sb_str(&sb, ",\"link\":");
        sb_str(&sb, is_link ? "true" : "false");
        char num[64];
        snprintf(num, sizeof num, ",\"size\":%lld,\"mtime\":%lld,\"mode\":%lu}", size, mtime, perms);
        sb_str(&sb, num);
        count++;
    }
    libssh2_sftp_closedir(h);
    sb_str(&sb, "]");

    if (!sb.buf) {
        seterr(err, errlen, "内存不足");
        return -1;
    }
    *out_json = sb.buf;
    return 0;
}

int ssh_list(SSHConn *c, const char *path, char **out_json, char *err, int errlen) {
    if (!c || !out_json) { seterr(err, errlen, "未连接"); return -1; }
    *out_json = NULL;
    pthread_mutex_lock(&c->lock);
    int rc = do_list(c, path, out_json, err, errlen);
    pthread_mutex_unlock(&c->lock);
    return rc;
}

// MARK: - 目录/文件操作

int ssh_mkdir(SSHConn *c, const char *path, char *err, int errlen) {
    if (!c || !path) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);
    int rc = libssh2_sftp_mkdir(c->sftp, path, 0755);
    if (rc != 0) last_error(c->session, err, errlen, "新建目录失败");
    pthread_mutex_unlock(&c->lock);
    return rc == 0 ? 0 : -1;
}

int ssh_rmdir(SSHConn *c, const char *path, char *err, int errlen) {
    if (!c || !path) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);
    int rc = libssh2_sftp_rmdir(c->sftp, path);
    if (rc != 0) last_error(c->session, err, errlen, "删除目录失败（可能非空）");
    pthread_mutex_unlock(&c->lock);
    return rc == 0 ? 0 : -1;
}

int ssh_unlink(SSHConn *c, const char *path, char *err, int errlen) {
    if (!c || !path) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);
    int rc = libssh2_sftp_unlink(c->sftp, path);
    if (rc != 0) last_error(c->session, err, errlen, "删除文件失败");
    pthread_mutex_unlock(&c->lock);
    return rc == 0 ? 0 : -1;
}

int ssh_rename(SSHConn *c, const char *from, const char *to, char *err, int errlen) {
    if (!c || !from || !to) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);
    int rc = libssh2_sftp_rename_ex(c->sftp, from, (unsigned int)strlen(from),
                                     to, (unsigned int)strlen(to),
                                     LIBSSH2_SFTP_RENAME_OVERWRITE | LIBSSH2_SFTP_RENAME_ATOMIC);
    if (rc != 0) last_error(c->session, err, errlen, "重命名失败");
    pthread_mutex_unlock(&c->lock);
    return rc == 0 ? 0 : -1;
}

// MARK: - 传输

int ssh_download(SSHConn *c, const char *remote, const char *local,
                 SSHProgressFn cb, void *ctx, char *err, int errlen) {
    if (!c || !remote || !local) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);

    LIBSSH2_SFTP_ATTRIBUTES st;
    long long total = -1;
    if (libssh2_sftp_stat(c->sftp, remote, &st) == 0 && (st.flags & LIBSSH2_SFTP_ATTR_SIZE)) {
        total = (long long)st.filesize;
    }

    LIBSSH2_SFTP_HANDLE *h = libssh2_sftp_open_ex(c->sftp, remote, (unsigned int)strlen(remote),
                                                  LIBSSH2_FXF_READ, 0, LIBSSH2_SFTP_OPENFILE);
    if (!h) {
        last_error(c->session, err, errlen, "无法打开远端文件");
        pthread_mutex_unlock(&c->lock);
        return -1;
    }

    FILE *fp = fopen(local, "wb");
    if (!fp) {
        libssh2_sftp_close(h);
        pthread_mutex_unlock(&c->lock);
        seterr(err, errlen, strerror(errno));
        return -1;
    }

    static const size_t CHUNK = 128 * 1024;
    char *buf = (char *)malloc(CHUNK);
    long long done = 0;
    int rc = 0;
    if (!buf) {
        fclose(fp);
        libssh2_sftp_close(h);
        pthread_mutex_unlock(&c->lock);
        seterr(err, errlen, "内存不足");
        return -1;
    }

    for (;;) {
        ssize_t n = libssh2_sftp_read(h, buf, CHUNK);
        if (n == 0) break;
        if (n < 0) {
            last_error(c->session, err, errlen, "读取远端文件中断");
            rc = -1;
            break;
        }
        size_t wrote = fwrite(buf, 1, (size_t)n, fp);
        if (wrote != (size_t)n) {
            seterr(err, errlen, "写入本地文件失败（空间不足？）");
            rc = -1;
            break;
        }
        done += n;
        if (cb) cb(ctx, done, total);
    }

    free(buf);
    fclose(fp);
    libssh2_sftp_close(h);
    pthread_mutex_unlock(&c->lock);
    return rc;
}

int ssh_upload(SSHConn *c, const char *local, const char *remote,
               SSHProgressFn cb, void *ctx, char *err, int errlen) {
    if (!c || !remote || !local) { seterr(err, errlen, "参数缺失"); return -1; }
    pthread_mutex_lock(&c->lock);

    FILE *fp = fopen(local, "rb");
    if (!fp) {
        pthread_mutex_unlock(&c->lock);
        seterr(err, errlen, strerror(errno));
        return -1;
    }
    fseek(fp, 0, SEEK_END);
    long long total = (long long)ftell(fp);
    fseek(fp, 0, SEEK_SET);

    LIBSSH2_SFTP_HANDLE *h = libssh2_sftp_open_ex(c->sftp, remote, (unsigned int)strlen(remote),
                                                  LIBSSH2_FXF_WRITE | LIBSSH2_FXF_CREAT | LIBSSH2_FXF_TRUNC,
                                                  0644, LIBSSH2_SFTP_OPENFILE);
    if (!h) {
        fclose(fp);
        last_error(c->session, err, errlen, "无法创建远端文件（无权限？）");
        pthread_mutex_unlock(&c->lock);
        return -1;
    }

    static const size_t CHUNK = 128 * 1024;
    char *buf = (char *)malloc(CHUNK);
    long long done = 0;
    int rc = 0;
    if (!buf) {
        fclose(fp);
        libssh2_sftp_close(h);
        pthread_mutex_unlock(&c->lock);
        seterr(err, errlen, "内存不足");
        return -1;
    }

    for (;;) {
        size_t n = fread(buf, 1, CHUNK, fp);
        if (n == 0) break;
        size_t sent = 0;
        while (sent < n) {
            ssize_t w = libssh2_sftp_write(h, buf + sent, n - sent);
            if (w < 0) {
                last_error(c->session, err, errlen, "写入远端失败（磁盘满或无权限）");
                rc = -1;
                break;
            }
            sent += (size_t)w;
            done += w;
            if (cb) cb(ctx, done, total);
        }
        if (rc != 0) break;
    }

    free(buf);
    fclose(fp);
    libssh2_sftp_close(h);
    pthread_mutex_unlock(&c->lock);
    return rc;
}
