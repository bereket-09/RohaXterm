#ifndef CFREERDPBRIDGE_H
#define CFREERDPBRIDGE_H
#include <stdint.h>
#include <stddef.h>

/// Small C facade over FreeRDP 3 for TermDeck. All callbacks fire on the RDP
/// worker thread; the certificate callback may block it (waiting for the user).

typedef struct TDRdp TDRdp;

enum {
    TD_STATE_CONNECTING = 0,
    TD_STATE_CONNECTED = 1,
    TD_STATE_DISCONNECTED = 2,   /* clean end (server logoff / user closed) */
    TD_STATE_ERROR = 3,          /* message holds the reason */
    TD_STATE_AUTH_FAILED = 4,    /* wrong credentials: ask again */
    TD_STATE_CERT_REJECTED = 5
};

typedef struct TDRdpConfig {
    const char *host;
    int port;
    const char *username;
    const char *password;
    const char *domain;
    int width;                 /* initial desktop size */
    int height;
    int dynamic_resize;        /* use the display control channel to resize */
    int redirect_drives;
    const char *drive_name;    /* e.g. "Mac" */
    const char *drive_path;    /* e.g. $HOME */
    int redirect_clipboard;
    int redirect_audio;
    const char *config_dir;    /* per-app FreeRDP config dir (known hosts etc) */
    const char *addin_path;    /* directory with channel plugins, or NULL */
} TDRdpConfig;

typedef struct TDRdpCallbacks {
    void *user;
    void (*state)(void *user, int state, const char *message);
    /* Dirty rectangle in desktop coordinates; read pixels via td_rdp_lock. */
    void (*frame)(void *user, int x, int y, int w, int h);
    void (*desktop_size)(void *user, int w, int h);
    /* Return 0 reject, 1 accept once, 2 accept and remember. `changed` != 0
       when the host presented a different certificate than the stored one. */
    int (*certificate)(void *user, const char *host, uint16_t port, const char *common_name,
                       const char *subject, const char *issuer, const char *fingerprint, int changed);
    void (*clipboard_text)(void *user, const char *utf8);
} TDRdpCallbacks;

TDRdp *td_rdp_new(const TDRdpConfig *cfg, const TDRdpCallbacks *cb);
/* Spawns the worker thread (connect + event loop). Returns 0 on success. */
int td_rdp_start(TDRdp *r);
/* Asks the worker to disconnect and joins it. Callbacks are silenced first. */
void td_rdp_stop(TDRdp *r);
void td_rdp_free(TDRdp *r);

/* Frame buffer access (BGRX32). Call lock/unlock around reading pixels. */
void td_rdp_lock(TDRdp *r);
void td_rdp_unlock(TDRdp *r);
const uint8_t *td_rdp_buffer(TDRdp *r, int *w, int *h, int *stride);

/* Input. mouse flags are RDP PTR_FLAGS_*; key uses a set-1 scancode. */
void td_rdp_mouse(TDRdp *r, uint16_t flags, int x, int y);
void td_rdp_xmouse(TDRdp *r, uint16_t flags, int x, int y);
void td_rdp_key(TDRdp *r, int scancode, int extended, int down);
void td_rdp_unicode_key(TDRdp *r, uint16_t unit, int down);
void td_rdp_sync_locks(TDRdp *r, uint32_t flags);
void td_rdp_resize(TDRdp *r, int w, int h);
/* Local clipboard changed (text, UTF-8) or NULL to clear. */
void td_rdp_set_clipboard(TDRdp *r, const char *utf8);

#endif
