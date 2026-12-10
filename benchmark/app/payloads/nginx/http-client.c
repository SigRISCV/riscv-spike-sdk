#include <sys/types.h>
#include <sys/socket.h>
#include <netinet/in.h>
#include <errno.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <unistd.h>

static int request(void)
{
    static const char query[] =
        "GET /data.bin HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n";
    struct sockaddr_in address = {0};
    char response[8192];
    size_t used = 0;
    size_t sent = 0;
    int descriptor;
    int length_seen = 0;
    char *header_end;
    char *line;

    alarm(5);
    descriptor = socket(AF_INET, SOCK_STREAM, 0);
    if (descriptor < 0) {
        perror("socket");
        return -1;
    }
    address.sin_family = AF_INET;
    address.sin_port = htons(8080);
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    if (connect(descriptor, (__raw struct sockaddr *)&address, sizeof(address)) < 0) {
        int saved_errno = errno;
        close(descriptor);
        alarm(0);
        if (saved_errno == ECONNREFUSED)
            return 1;
        errno = saved_errno;
        perror("connect");
        return -1;
    }
    while (sent < sizeof(query) - 1) {
        ssize_t amount = send(descriptor, (__raw const void *)(query + sent),
                              sizeof(query) - 1 - sent, 0);
        if (amount <= 0) {
            perror("send");
            close(descriptor);
            return -1;
        }
        sent += (size_t)amount;
    }
    for (;;) {
        ssize_t amount;
        if (used == sizeof(response) - 1) {
            fprintf(stderr, "HTTP response exceeds limit\n");
            close(descriptor);
            return -1;
        }
        amount = recv(descriptor, (__raw void *)(response + used),
                      sizeof(response) - 1 - used, 0);
        if (amount < 0) {
            perror("recv");
            close(descriptor);
            return -1;
        }
        if (amount == 0)
            break;
        used += (size_t)amount;
    }
    close(descriptor);
    alarm(0);
    response[used] = '\0';
    header_end = strstr(response, "\r\n\r\n");
    if (!header_end ||
        (strncmp(response, "HTTP/1.1 200 ", 13) != 0 &&
         strncmp(response, "HTTP/1.0 200 ", 13) != 0))
        goto invalid;
    if (used - (size_t)(header_end + 4 - response) != 1024)
        goto invalid;
    for (size_t offset = (size_t)(header_end + 4 - response); offset < used; ++offset)
        if (response[offset] != 0)
            goto invalid;
    line = strstr(response, "\r\n") + 2;
    while (line < header_end) {
        char *end = strstr(line, "\r\n");
        if (!end || end > header_end)
            goto invalid;
        *end = '\0';
        if (strncasecmp(line, "Content-Length:", 15) == 0) {
            char *value = line + 15;
            while (*value == ' ' || *value == '\t')
                ++value;
            if (length_seen || strncmp(value, "1024", 4) != 0)
                goto invalid;
            value += 4;
            while (*value == ' ' || *value == '\t')
                ++value;
            if (*value)
                goto invalid;
            length_seen = 1;
        }
        if (strncasecmp(line, "Transfer-Encoding:", 18) == 0)
            goto invalid;
        line = end + 2;
    }
    if (length_seen)
        return 0;
invalid:
    fprintf(stderr, "Invalid HTTP status, length, framing or body\n");
    return -1;
}

int main(int argc, char **argv)
{
    unsigned long requests;
    char *end;
    int ready = 0;
    if (argc != 2 || !argv[1][0])
        return 2;
    for (const char *digit = argv[1]; *digit; ++digit)
        if (*digit < '0' || *digit > '9')
            return 2;
    errno = 0;
    requests = strtoul(argv[1], &end, 10);
    if (errno || *end || requests == 0 || requests > 1000000)
        return 2;
    signal(SIGPIPE, SIG_IGN);
    for (unsigned int attempt = 0; attempt < 30; ++attempt) {
        int result = request();
        if (result < 0)
            return 1;
        if (result == 0) {
            ready = 1;
            break;
        }
        sleep(1);
    }
    if (!ready) {
        fprintf(stderr, "Server readiness timeout\n");
        return 1;
    }
    for (unsigned long completed = 0; completed < requests; ++completed)
        if (request() != 0) {
            fprintf(stderr, "Request %lu failed\n", completed + 1);
            return 1;
        }
    printf("HTTP_CLIENT_OK requests=%lu bytes=1024 probes=1\n", requests);
    return 0;
}
