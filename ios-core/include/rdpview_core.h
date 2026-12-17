#ifndef RDPVIEW_CORE_H
#define RDPVIEW_CORE_H

#include <stdint.h>

int32_t rdpview_start(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    const char *domain,
    uint16_t remote_target_port
);

void rdpview_set_target_port(uint16_t remote_target_port);
uint16_t rdpview_local_port(void);
char *rdpview_status(void);
void rdpview_free_string(char *ptr);
void rdpview_stop(void);

#endif
