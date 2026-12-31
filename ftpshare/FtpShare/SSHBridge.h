#ifndef SSHBridge_h
#define SSHBridge_h

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SSHConn SSHConn;

/// 进度回调：done / total（total 为 -1 表示未知）
typedef void (*SSHProgressFn)(void *ctx, long long done, long long total);

/// 建立连接并登录（密码认证），失败返回 NULL 且 err 填错误信息
SSHConn *ssh_open(const char *host, int port, const char *user, const char *pass,
                  int timeout_ms, char *err, int errlen);

void ssh_close(SSHConn *c);

/// 列出目录，返回 malloc 的 JSON 数组，需 ssh_free_string 释放
/// [{"name":"a.txt","dir":false,"size":123,"mtime":1700000000,"link":false}]
int ssh_list(SSHConn *c, const char *path, char **out_json, char *err, int errlen);

int ssh_mkdir(SSHConn *c, const char *path, char *err, int errlen);
int ssh_rmdir(SSHConn *c, const char *path, char *err, int errlen);
int ssh_unlink(SSHConn *c, const char *path, char *err, int errlen);
int ssh_rename(SSHConn *c, const char *from, const char *to, char *err, int errlen);

int ssh_download(SSHConn *c, const char *remote, const char *local,
                 SSHProgressFn cb, void *ctx, char *err, int errlen);

int ssh_upload(SSHConn *c, const char *local, const char *remote,
               SSHProgressFn cb, void *ctx, char *err, int errlen);

void ssh_free_string(char *s);

#ifdef __cplusplus
}
#endif

#endif
