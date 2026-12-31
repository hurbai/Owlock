#include <security/pam_appl.h>
#include <security/pam_modules.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/un.h>
#include <errno.h>
#include <pwd.h>
#include <stdio.h>
#include <string.h>
#include <unistd.h>

PAM_EXTERN int pam_sm_authenticate(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)flags;
    (void)argc;
    (void)argv;

    const char *username = NULL;
    if (pam_get_user(pamh, &username, NULL) != PAM_SUCCESS || username == NULL) {
        return PAM_IGNORE;
    }

    struct passwd *pw = getpwnam(username);
    if (pw == NULL) {
        return PAM_IGNORE;
    }

    char sock_path[104];
    snprintf(sock_path, sizeof(sock_path), "/tmp/owlock_sudo_%u.sock", (unsigned int)pw->pw_uid);

    int fd = socket(AF_UNIX, SOCK_STREAM, 0);
    if (fd < 0) {
        return PAM_IGNORE;
    }

    int no_sigpipe = 1;
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &no_sigpipe, sizeof(no_sigpipe));

    struct timeval tv;
    tv.tv_sec = 30;
    tv.tv_usec = 0;
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    struct sockaddr_un addr;
    memset(&addr, 0, sizeof(addr));
    addr.sun_family = AF_UNIX;
    strncpy(addr.sun_path, sock_path, sizeof(addr.sun_path) - 1);

    if (connect(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        close(fd);
        return PAM_IGNORE;
    }

    // 严格校验对端进程 UID 必须为当前发起 sudo 的目标用户，防止 /tmp 套接字抢占提权
    uid_t peer_uid = (uid_t)-1;
    gid_t peer_gid = (gid_t)-1;
    if (getpeereid(fd, &peer_uid, &peer_gid) != 0 || peer_uid != pw->pw_uid) {
        close(fd);
        return PAM_IGNORE;
    }

    const char *req = "SUDO\n";
    size_t req_len = strlen(req);
    ssize_t written = 0;
    while ((size_t)written < req_len) {
        ssize_t w = write(fd, req + written, req_len - (size_t)written);
        if (w < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return PAM_IGNORE;
        }
        written += w;
    }

    char buf[32];
    memset(buf, 0, sizeof(buf));
    ssize_t n = -1;
    do {
        n = read(fd, buf, sizeof(buf) - 1);
    } while (n < 0 && errno == EINTR);
    close(fd);

    if (n > 0 && strncmp(buf, "ALLOW", 5) == 0) {
        return PAM_SUCCESS;
    }

    return PAM_IGNORE;
}

PAM_EXTERN int pam_sm_setcred(pam_handle_t *pamh, int flags, int argc, const char **argv) {
    (void)pamh;
    (void)flags;
    (void)argc;
    (void)argv;
    return PAM_SUCCESS;
}
