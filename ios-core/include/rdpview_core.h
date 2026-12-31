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

int32_t rdpview_start_with_vpn(
    const char *host,
    uint16_t port,
    const char *username,
    const char *password,
    const char *domain,
    const char *vpn_gateway,
    const char *vpn_cookie,
    void (*status_changed)(void)
);

// Progress is served on this port. Mosaic is always on 3200.
uint16_t rdpview_local_port(void);
char *rdpview_status(void);
void rdpview_free_string(char *ptr);
void rdpview_stop(void);
void rdpview_stop_keep_vpn(void);
uint64_t rdpview_stop_for_logout(void);

// OpenConnect aggregate-auth v2 SSO & logout helpers. Return JSON strings freed via rdpview_free_string.
char *rdpview_vpn_sso_begin(const char *gateway_url);
char *rdpview_vpn_sso_finish(
    const char *gateway_url,
    const char *action_path,
    const char *opaque_xml,
    const char *sso_input_name,
    const char *sso_token,
    const char *group_select,
    const char *cookies_json
);
char *rdpview_vpn_confirm_logout(
    uint64_t session_id,
    const char *gateway_url,
    const char *cookie
);

#endif
