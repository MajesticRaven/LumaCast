#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

// stdin is the read end of a pipe whose sole writer belongs to LumaCast.
// Closing the writer, including on an application crash, cancels this tool.
int main(int argc, char **argv) {
    if (argc < 2 || argv[1][0] != '/') return 125;
    int events = kqueue();
    if (events < 0 || fcntl(events, F_SETFD, FD_CLOEXEC) < 0) return 125;

    struct sigaction action = {0};
    action.sa_handler = SIG_DFL;
    sigemptyset(&action.sa_mask);
    if (sigaction(SIGCHLD, &action, NULL) < 0) return 125;

    struct kevent watch[2];
    EV_SET(&watch[0], STDIN_FILENO, EVFILT_READ, EV_ADD, 0, 0, NULL);
    EV_SET(&watch[1], SIGCHLD, EVFILT_SIGNAL, EV_ADD, 0, 0, NULL);
    if (kevent(events, watch, 2, NULL, 0, NULL) < 0) return 125;

    posix_spawn_file_actions_t files;
    if (posix_spawn_file_actions_init(&files) != 0) return 125;
    int error = posix_spawn_file_actions_addopen(&files, STDIN_FILENO, "/dev/null", O_RDONLY, 0);
    pid_t child = -1;
    if (error == 0) error = posix_spawn(&child, argv[1], &files, NULL, &argv[1], environ);
    posix_spawn_file_actions_destroy(&files);
    if (error != 0) {
        fprintf(stderr, "Cannot launch media tool: %s\n", strerror(error));
        return 126;
    }

    int status = 0;
    for (;;) {
        pid_t done = waitpid(child, &status, WNOHANG);
        if (done == child) break;
        if (done < 0) {
            if (errno == EINTR) continue;
            return 125;
        }

        struct kevent event;
        int count = kevent(events, NULL, 0, &event, 1, NULL);
        if (count < 0 && errno == EINTR) continue;
        if (count < 0 || (event.flags & EV_ERROR) || event.filter == EVFILT_READ) {
            // We own this unreaped child. Its PID cannot be reused before waitpid.
            kill(child, SIGKILL);
            while (waitpid(child, &status, 0) < 0 && errno == EINTR) {}
            break;
        }
    }
    return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
}
