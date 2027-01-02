/*
 * C declarations for Linux console/system integration (PAM, logind D-Bus,
 * issue-file helpers). Translated at build time by b.addTranslateC; this file
 * contains declarations only and is never compiled as C source.
 */
#ifndef A_PLATFORM_LINUX_C_SYSTEM_H
#define A_PLATFORM_LINUX_C_SYSTEM_H

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <ctype.h>
#include <unistd.h>
#include <fcntl.h>
#include <errno.h>
#include <signal.h>
#include <time.h>
#include <termios.h>
#include <pwd.h>
#include <shadow.h>
#include <crypt.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <sys/socket.h>
#include <sys/un.h>
#include <poll.h>
#include <sys/epoll.h>

#include <security/pam_appl.h>
#include <keyutils.h>

#include <ifaddrs.h>
#include <net/if.h>
#include <netinet/in.h>
#include <arpa/inet.h>
#include <sys/utsname.h>
#include <utmpx.h>

#include <systemd/sd-bus.h>

#endif /* A_PLATFORM_LINUX_C_SYSTEM_H */
