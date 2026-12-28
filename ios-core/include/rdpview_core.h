#ifndef RDPVIEW_CORE_H
#define RDPVIEW_CORE_H

#include <stdint.h>

int32_t rdpview_start(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    const char *domain,
    void (*status_changed)(void)
);

// Progress is served on this port. Mosaic is always on 3200.
uint16_t rdpview_local_port(void);
char *rdpview_status(void);
void rdpview_free_string(char *ptr);
void rdpview_stop(void);

#endif
