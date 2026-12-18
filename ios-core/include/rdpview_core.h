#ifndef RDPVIEW_CORE_H
#define RDPVIEW_CORE_H

#include <stdint.h>
#include <stddef.h>

int32_t rdpview_start(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    const char *domain,
    uint16_t remote_target_port,
    uint8_t desktop
);

uint32_t rdpview_frame(uint8_t *dst, size_t capacity);
void rdpview_click(uint16_t x, uint16_t y);
void rdpview_key(uint8_t code, uint8_t modifier, uint8_t extended);
uint8_t rdpview_text(const char *text);

uint8_t rdpview_deck_input(const char *input);
size_t rdpview_deck_frame(uint8_t *dst, size_t capacity);
void rdpview_set_target_port(uint16_t remote_target_port);
uint16_t rdpview_local_port(void);
char *rdpview_status(void);
void rdpview_free_string(char *ptr);
void rdpview_stop(void);

#endif
