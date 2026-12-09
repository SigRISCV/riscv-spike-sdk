#include <stddef.h>
#include <string.h>
#include <unistd.h>

/* Minimal POSIX getopt() compiled with -mcrypdom so it reads CrypDom-encrypted
 * argv[] safely without dropping to EN=0 libc. */
static char *cd_opt_place = NULL;

__attribute__((weak))
int getopt(int nargc, char * const nargv[], const char *ostr) {
    const char *oli;
    if (optreset || !cd_opt_place || *cd_opt_place == '\0') {
        optreset = 0;
        if (optind >= nargc) {
            cd_opt_place = NULL;
            return -1;
        }
        cd_opt_place = nargv[optind];
        if (!cd_opt_place || cd_opt_place[0] != '-' || cd_opt_place[1] == '\0') {
            cd_opt_place = NULL;
            return -1;
        }
        cd_opt_place++;
        if (cd_opt_place[0] == '-' && cd_opt_place[1] == '\0') {
            optind++;
            cd_opt_place = NULL;
            return -1;
        }
    }
    optopt = (int)(unsigned char)*cd_opt_place++;
    if (optopt == ':' || (oli = strchr(ostr, optopt)) == NULL) {
        if (*cd_opt_place == '\0')
            optind++;
        return '?';
    }
    if (oli[1] != ':') {
        optarg = NULL;
        if (*cd_opt_place == '\0')
            optind++;
    } else {
        if (*cd_opt_place != '\0') {
            optarg = cd_opt_place;
        } else if (nargc <= ++optind) {
            cd_opt_place = NULL;
            return (*ostr == ':') ? ':' : '?';
        } else {
            optarg = nargv[optind];
        }
        cd_opt_place = NULL;
        optind++;
    }
    return optopt;
}
