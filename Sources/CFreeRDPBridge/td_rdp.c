#include "CFreeRDPBridge.h"

#include <pthread.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>

#include <winpr/string.h>
#include <winpr/synch.h>
#include <winpr/crypto.h>

#include <freerdp/freerdp.h>
#include <freerdp/client.h>
#include <freerdp/client/cmdline.h>
#include <freerdp/client/channels.h>
#include <freerdp/client/cliprdr.h>
#include <freerdp/client/disp.h>
#include <freerdp/channels/channels.h>
#include <freerdp/channels/cliprdr.h>
#include <freerdp/channels/disp.h>
#include <freerdp/gdi/gdi.h>
#include <freerdp/event.h>
#include <freerdp/input.h>
#include <freerdp/error.h>
#include <freerdp/codec/color.h>
#include <freerdp/settings.h>

#define TD_CF_TEXT 1
#define TD_CF_UNICODETEXT 13

typedef struct TDContext {
    rdpClientContext common;   /* must be first */
    struct TDRdp *owner;
} TDContext;

struct TDRdp {
    TDRdpCallbacks cb;
    char *host, *username, *password, *domain, *drive_name, *drive_path, *config_dir, *addin_path;
    int port, width, height, dynamic_resize, redirect_drives, redirect_clipboard, redirect_audio;

    rdpContext *ctx;
    pthread_t thread;
    int thread_started;
    volatile int stop;
    volatile int silenced;
    volatile int connected;
    int auth_attempts;
    volatile int reported;       /* a terminal state was already delivered */

    /* Mirror of the GDI frame buffer, owned by us (safe to read from the UI thread). */
    pthread_mutex_t lock;
    uint8_t *mirror;
    int mw, mh, mstride;

    DispClientContext *disp;
    CliprdrClientContext *cliprdr;
    int clip_ready;
    char *clip_text;             /* local text offered to the server */
    pthread_mutex_t clip_lock;
};

static struct TDRdp *owner_of(rdpContext *c) { return ((TDContext *)c)->owner; }

static void emit_state(struct TDRdp *r, int state, const char *msg)
{
    if (r->silenced || !r->cb.state) return;
    if (state >= TD_STATE_DISCONNECTED) {
        if (r->reported) return;
        r->reported = 1;
    }
    r->cb.state(r->cb.user, state, msg);
}

/* ---------- frame mirror ---------- */

static void mirror_sync(struct TDRdp *r, rdpGdi *gdi, int x, int y, int w, int h)
{
    pthread_mutex_lock(&r->lock);
    int gw = gdi->width, gh = gdi->height;
    int full = 0;
    if (!r->mirror || r->mw != gw || r->mh != gh) {
        free(r->mirror);
        r->mw = gw; r->mh = gh; r->mstride = gw * 4;
        r->mirror = calloc((size_t)r->mstride, (size_t)gh);
        full = 1;
    }
    if (r->mirror && gdi->primary_buffer) {
        if (full) { x = 0; y = 0; w = gw; h = gh; }
        if (x < 0) { w += x; x = 0; }
        if (y < 0) { h += y; y = 0; }
        if (x + w > gw) w = gw - x;
        if (y + h > gh) h = gh - y;
        for (int row = y; row < y + h && w > 0; row++) {
            memcpy(r->mirror + (size_t)row * r->mstride + (size_t)x * 4,
                   gdi->primary_buffer + (size_t)row * gdi->stride + (size_t)x * 4, (size_t)w * 4);
        }
    }
    pthread_mutex_unlock(&r->lock);
    if (full && r->cb.desktop_size && !r->silenced) r->cb.desktop_size(r->cb.user, gw, gh);
    if (w > 0 && h > 0 && r->cb.frame && !r->silenced) r->cb.frame(r->cb.user, x, y, w, h);
}

static BOOL td_begin_paint(rdpContext *context)
{
    rdpGdi *gdi = context->gdi;
    if (gdi && gdi->primary && gdi->primary->hdc && gdi->primary->hdc->hwnd) {
        gdi->primary->hdc->hwnd->invalid->null = TRUE;
        gdi->primary->hdc->hwnd->ninvalid = 0;
    }
    return TRUE;
}

static BOOL td_end_paint(rdpContext *context)
{
    rdpGdi *gdi = context->gdi;
    struct TDRdp *r = owner_of(context);
    if (!gdi || !gdi->primary || !gdi->primary->hdc || !gdi->primary->hdc->hwnd) return TRUE;
    HGDI_WND hwnd = gdi->primary->hdc->hwnd;
    if (hwnd->invalid->null) return TRUE;
    mirror_sync(r, gdi, hwnd->invalid->x, hwnd->invalid->y, hwnd->invalid->w, hwnd->invalid->h);
    hwnd->invalid->null = TRUE;
    hwnd->ninvalid = 0;
    return TRUE;
}

static BOOL td_desktop_resize(rdpContext *context)
{
    rdpSettings *s = context->settings;
    UINT32 w = freerdp_settings_get_uint32(s, FreeRDP_DesktopWidth);
    UINT32 h = freerdp_settings_get_uint32(s, FreeRDP_DesktopHeight);
    if (!gdi_resize(context->gdi, w, h)) return FALSE;
    struct TDRdp *r = owner_of(context);
    mirror_sync(r, context->gdi, 0, 0, (int)w, (int)h);
    return TRUE;
}

/* ---------- clipboard (text only) ---------- */

static UINT cb_send_caps_and_formats(struct TDRdp *r)
{
    CliprdrClientContext *c = r->cliprdr;
    CLIPRDR_GENERAL_CAPABILITY_SET gen;
    memset(&gen, 0, sizeof gen);
    gen.capabilitySetType = CB_CAPSTYPE_GENERAL;
    gen.capabilitySetLength = CB_CAPSTYPE_GENERAL_LEN;
    gen.version = CB_CAPS_VERSION_2;
    gen.generalFlags = CB_USE_LONG_FORMAT_NAMES;
    CLIPRDR_CAPABILITIES caps;
    memset(&caps, 0, sizeof caps);
    caps.cCapabilitiesSets = 1;
    caps.capabilitySets = (CLIPRDR_CAPABILITY_SET *)&gen;
    UINT rc = c->ClientCapabilities ? c->ClientCapabilities(c, &caps) : 0;
    if (rc != 0) return rc;

    CLIPRDR_FORMAT fmt;
    fmt.formatId = TD_CF_UNICODETEXT;
    fmt.formatName = NULL;
    CLIPRDR_FORMAT_LIST list;
    memset(&list, 0, sizeof list);
    pthread_mutex_lock(&r->clip_lock);
    int have = r->clip_text != NULL;
    pthread_mutex_unlock(&r->clip_lock);
    list.numFormats = have ? 1 : 0;
    list.formats = have ? &fmt : NULL;
    list.common.msgType = CB_FORMAT_LIST;
    return c->ClientFormatList ? c->ClientFormatList(c, &list) : 0;
}

static UINT cb_monitor_ready(CliprdrClientContext *c, const CLIPRDR_MONITOR_READY *m)
{
    (void)m;
    struct TDRdp *r = owner_of(c->rdpcontext);
    r->clip_ready = 1;
    return cb_send_caps_and_formats(r);
}

static UINT cb_server_caps(CliprdrClientContext *c, const CLIPRDR_CAPABILITIES *caps)
{
    (void)c; (void)caps;
    return CHANNEL_RC_OK;
}

static UINT cb_server_format_list(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST *list)
{
    CLIPRDR_FORMAT_LIST_RESPONSE resp;
    memset(&resp, 0, sizeof resp);
    resp.common.msgType = CB_FORMAT_LIST_RESPONSE;
    resp.common.msgFlags = CB_RESPONSE_OK;
    UINT rc = c->ClientFormatListResponse ? c->ClientFormatListResponse(c, &resp) : 0;
    if (rc != 0) return rc;

    UINT32 want = 0;
    for (UINT32 i = 0; i < list->numFormats; i++) {
        if (list->formats[i].formatId == TD_CF_UNICODETEXT) { want = TD_CF_UNICODETEXT; break; }
        if (list->formats[i].formatId == TD_CF_TEXT && !want) want = TD_CF_TEXT;
    }
    if (!want) return CHANNEL_RC_OK;
    CLIPRDR_FORMAT_DATA_REQUEST req;
    memset(&req, 0, sizeof req);
    req.common.msgType = CB_FORMAT_DATA_REQUEST;
    req.requestedFormatId = want;
    c->lastRequestedFormatId = want;
    return c->ClientFormatDataRequest ? c->ClientFormatDataRequest(c, &req) : 0;
}

static UINT cb_server_list_response(CliprdrClientContext *c, const CLIPRDR_FORMAT_LIST_RESPONSE *r)
{
    (void)c; (void)r;
    return CHANNEL_RC_OK;
}

static UINT cb_server_data_request(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_REQUEST *req)
{
    struct TDRdp *r = owner_of(c->rdpcontext);
    CLIPRDR_FORMAT_DATA_RESPONSE resp;
    memset(&resp, 0, sizeof resp);
    resp.common.msgType = CB_FORMAT_DATA_RESPONSE;
    BYTE *data = NULL;
    size_t bytes = 0;

    pthread_mutex_lock(&r->clip_lock);
    const char *txt = r->clip_text;
    if (txt && req->requestedFormatId == TD_CF_UNICODETEXT) {
        /* LF -> CRLF */
        size_t n = strlen(txt), extra = 0;
        for (size_t i = 0; i < n; i++) if (txt[i] == '\n' && (i == 0 || txt[i - 1] != '\r')) extra++;
        char *crlf = malloc(n + extra + 1);
        if (crlf) {
            size_t o = 0;
            for (size_t i = 0; i < n; i++) {
                if (txt[i] == '\n' && (i == 0 || txt[i - 1] != '\r')) crlf[o++] = '\r';
                crlf[o++] = txt[i];
            }
            crlf[o] = 0;
            size_t chars = 0;
            WCHAR *w = ConvertUtf8ToWCharAlloc(crlf, &chars);
            free(crlf);
            if (w) { data = (BYTE *)w; bytes = (chars + 1) * sizeof(WCHAR); }
        }
    }
    pthread_mutex_unlock(&r->clip_lock);

    if (data) {
        resp.common.msgFlags = CB_RESPONSE_OK;
        resp.common.dataLen = (UINT32)bytes;
        resp.requestedFormatData = data;
    } else {
        resp.common.msgFlags = CB_RESPONSE_FAIL;
    }
    UINT rc = c->ClientFormatDataResponse ? c->ClientFormatDataResponse(c, &resp) : 0;
    free(data);
    return rc;
}

static UINT cb_server_data_response(CliprdrClientContext *c, const CLIPRDR_FORMAT_DATA_RESPONSE *resp)
{
    struct TDRdp *r = owner_of(c->rdpcontext);
    if (!(resp->common.msgFlags & CB_RESPONSE_OK) || !resp->requestedFormatData || resp->common.dataLen == 0)
        return CHANNEL_RC_OK;
    char *utf8 = NULL;
    if (c->lastRequestedFormatId == TD_CF_UNICODETEXT) {
        size_t chars = resp->common.dataLen / sizeof(WCHAR);
        utf8 = ConvertWCharNToUtf8Alloc((const WCHAR *)resp->requestedFormatData, chars, NULL);
    } else {
        size_t n = resp->common.dataLen;
        utf8 = calloc(n + 1, 1);
        if (utf8) memcpy(utf8, resp->requestedFormatData, n);
    }
    if (utf8) {
        /* CRLF -> LF */
        char *o = utf8;
        for (const char *p = utf8; *p; p++) { if (p[0] == '\r' && p[1] == '\n') continue; *o++ = *p; }
        *o = 0;
        if (!r->silenced && r->cb.clipboard_text) r->cb.clipboard_text(r->cb.user, utf8);
        free(utf8);
    }
    return CHANNEL_RC_OK;
}

/* ---------- channels ---------- */

static void on_channel_connected(void *ctx, const ChannelConnectedEventArgs *e)
{
    rdpContext *context = (rdpContext *)ctx;
    struct TDRdp *r = owner_of(context);
    if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        r->disp = (DispClientContext *)e->pInterface;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        CliprdrClientContext *c = (CliprdrClientContext *)e->pInterface;
        r->cliprdr = c;
        c->custom = r;
        c->rdpcontext = context;
        c->MonitorReady = cb_monitor_ready;
        c->ServerCapabilities = cb_server_caps;
        c->ServerFormatList = cb_server_format_list;
        c->ServerFormatListResponse = cb_server_list_response;
        c->ServerFormatDataRequest = cb_server_data_request;
        c->ServerFormatDataResponse = cb_server_data_response;
    } else {
        freerdp_client_OnChannelConnectedEventHandler(ctx, e);
    }
}

static void on_channel_disconnected(void *ctx, const ChannelDisconnectedEventArgs *e)
{
    rdpContext *context = (rdpContext *)ctx;
    struct TDRdp *r = owner_of(context);
    if (strcmp(e->name, DISP_DVC_CHANNEL_NAME) == 0) {
        r->disp = NULL;
    } else if (strcmp(e->name, CLIPRDR_SVC_CHANNEL_NAME) == 0) {
        r->cliprdr = NULL;
        r->clip_ready = 0;
    } else {
        freerdp_client_OnChannelDisconnectedEventHandler(ctx, e);
    }
}

/* ---------- connect callbacks ---------- */

static BOOL td_pre_connect(freerdp *instance)
{
    rdpContext *context = instance->context;
    rdpSettings *settings = context->settings;
    PubSub_SubscribeChannelConnected(context->pubSub, on_channel_connected);
    PubSub_SubscribeChannelDisconnected(context->pubSub, on_channel_disconnected);
    if (!freerdp_client_load_addins(context->channels, settings)) return FALSE;
    return TRUE;
}

static BOOL td_post_connect(freerdp *instance)
{
    rdpContext *context = instance->context;
    if (!gdi_init(instance, PIXEL_FORMAT_BGRX32)) return FALSE;
    rdpUpdate *update = context->update;
    update->BeginPaint = td_begin_paint;
    update->EndPaint = td_end_paint;
    update->DesktopResize = td_desktop_resize;
    struct TDRdp *r = owner_of(context);
    r->connected = 1;
    mirror_sync(r, context->gdi, 0, 0, context->gdi->width, context->gdi->height);
    return TRUE;
}

static void td_post_disconnect(freerdp *instance)
{
    gdi_free(instance);
}

static BOOL td_authenticate(freerdp *instance, char **username, char **password, char **domain, rdp_auth_reason reason)
{
    (void)username; (void)password; (void)domain; (void)reason;
    struct TDRdp *r = owner_of(instance->context);
    /* Use the credentials from settings once; a second request means they were rejected. */
    return (r->auth_attempts++ == 0) ? TRUE : FALSE;
}

static char *fp_display(const char *fp, DWORD flags)
{
    if (!fp) return strdup("");
    if (!(flags & VERIFY_CERT_FLAG_FP_IS_PEM)) return strdup(fp);
    return strdup(fp);   /* PEM: Swift side hashes it */
}

static DWORD td_verify_cert(freerdp *instance, const char *host, UINT16 port, const char *common_name,
                            const char *subject, const char *issuer, const char *fingerprint, DWORD flags)
{
    struct TDRdp *r = owner_of(instance->context);
    if (!r->cb.certificate || r->silenced) return 0;
    char *fp = fp_display(fingerprint, flags);
    int a = r->cb.certificate(r->cb.user, host, port, common_name, subject, issuer, fp, (flags & VERIFY_CERT_FLAG_CHANGED) ? 1 : 0);
    free(fp);
    return a == 2 ? 1 : (a == 1 ? 2 : 0);   /* ours: 2 always -> store(1); 1 once -> session(2) */
}

static DWORD td_verify_changed(freerdp *instance, const char *host, UINT16 port, const char *common_name,
                               const char *subject, const char *issuer, const char *new_fp,
                               const char *old_subject, const char *old_issuer, const char *old_fp, DWORD flags)
{
    (void)old_subject; (void)old_issuer; (void)old_fp;
    return td_verify_cert(instance, host, port, common_name, subject, issuer, new_fp, flags | VERIFY_CERT_FLAG_CHANGED);
}

static BOOL td_client_new(freerdp *instance, rdpContext *context)
{
    (void)context;
    instance->PreConnect = td_pre_connect;
    instance->PostConnect = td_post_connect;
    instance->PostDisconnect = td_post_disconnect;
    instance->AuthenticateEx = td_authenticate;
    instance->VerifyCertificateEx = td_verify_cert;
    instance->VerifyChangedCertificateEx = td_verify_changed;
    return TRUE;
}
static void td_client_free(freerdp *instance, rdpContext *context) { (void)instance; (void)context; }
static int td_client_start(rdpContext *context) { (void)context; return 0; }
static int td_client_stop(rdpContext *context) { (void)context; return 0; }

/* ---------- lifecycle ---------- */

static char *dup_or_empty(const char *s) { return strdup(s ? s : ""); }

TDRdp *td_rdp_new(const TDRdpConfig *cfg, const TDRdpCallbacks *cb)
{
    struct TDRdp *r = calloc(1, sizeof *r);
    if (!r) return NULL;
    r->cb = *cb;
    r->host = dup_or_empty(cfg->host);
    r->username = dup_or_empty(cfg->username);
    r->password = dup_or_empty(cfg->password);
    r->domain = dup_or_empty(cfg->domain);
    r->drive_name = dup_or_empty(cfg->drive_name);
    r->drive_path = dup_or_empty(cfg->drive_path);
    r->config_dir = dup_or_empty(cfg->config_dir);
    r->addin_path = cfg->addin_path ? strdup(cfg->addin_path) : NULL;
    r->port = cfg->port; r->width = cfg->width; r->height = cfg->height;
    r->dynamic_resize = cfg->dynamic_resize;
    r->redirect_drives = cfg->redirect_drives;
    r->redirect_clipboard = cfg->redirect_clipboard;
    r->redirect_audio = cfg->redirect_audio;
    pthread_mutex_init(&r->lock, NULL);
    pthread_mutex_init(&r->clip_lock, NULL);

    RDP_CLIENT_ENTRY_POINTS ep;
    memset(&ep, 0, sizeof ep);
    ep.Size = sizeof ep;
    ep.Version = RDP_CLIENT_INTERFACE_VERSION;
    ep.ContextSize = sizeof(TDContext);
    ep.ClientNew = td_client_new;
    ep.ClientFree = td_client_free;
    ep.ClientStart = td_client_start;
    ep.ClientStop = td_client_stop;
    r->ctx = freerdp_client_context_new(&ep);
    if (!r->ctx) { td_rdp_free(r); return NULL; }
    ((TDContext *)r->ctx)->owner = r;
    return r;
}

static void *worker(void *arg)
{
    struct TDRdp *r = arg;
    rdpContext *context = r->ctx;
    freerdp *instance = context->instance;
    rdpSettings *settings = context->settings;

    emit_state(r, TD_STATE_CONNECTING, NULL);

    char a_host[600], a_user[400], a_dom[300], a_size[64], a_drive[1200];
    char *argv[32];
    int n = 0;
    argv[n++] = "termdeck";
    snprintf(a_host, sizeof a_host, "/v:%s:%d", r->host, r->port); argv[n++] = a_host;
    snprintf(a_user, sizeof a_user, "/u:%s", r->username); argv[n++] = a_user;
    if (r->domain[0]) { snprintf(a_dom, sizeof a_dom, "/d:%s", r->domain); argv[n++] = a_dom; }
    snprintf(a_size, sizeof a_size, "/size:%dx%d", r->width, r->height); argv[n++] = a_size;
    argv[n++] = "/bpp:32";
    argv[n++] = "/gfx";
    argv[n++] = "+fonts";
    argv[n++] = "-wallpaper";
    argv[n++] = "/network:auto";
    argv[n++] = "/log-level:ERROR";
    if (r->dynamic_resize) argv[n++] = "/dynamic-resolution";
    if (r->redirect_clipboard) argv[n++] = "+clipboard";
    if (r->redirect_drives && r->drive_path[0]) {
        snprintf(a_drive, sizeof a_drive, "/drive:%s,%s", r->drive_name[0] ? r->drive_name : "Mac", r->drive_path);
        argv[n++] = a_drive;
    }
    argv[n++] = r->redirect_audio ? "/sound:sys:mac" : "/audio-mode:2";
    argv[n] = NULL;

    int pst = freerdp_client_settings_parse_command_line(settings, n, argv, FALSE);
    if (pst != 0) {
        char m[160];
        snprintf(m, sizeof m, "Invalid connection settings (code %d)", pst);
        emit_state(r, TD_STATE_ERROR, m);
        return NULL;
    }
    /* Never auto-accept certificates; the verify callbacks ask the user. */
    if (r->config_dir[0]) freerdp_settings_set_string(settings, FreeRDP_ConfigPath, r->config_dir);
    freerdp_settings_set_bool(settings, FreeRDP_IgnoreCertificate, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_AutoAcceptCertificate, FALSE);
    freerdp_settings_set_bool(settings, FreeRDP_SoftwareGdi, TRUE);
    freerdp_settings_set_string(settings, FreeRDP_Password, r->password);
    memset(r->password, 0, strlen(r->password));

    if (!freerdp_connect(instance)) {
        UINT32 err = freerdp_get_last_error(context);
        const char *name = freerdp_get_last_error_string(err);
        char m[400];
        snprintf(m, sizeof m, "%s", (err != FREERDP_ERROR_SUCCESS && name) ? name : "Could not connect to the server");
        if (r->stop) { emit_state(r, TD_STATE_DISCONNECTED, NULL); }
        else if (err == FREERDP_ERROR_AUTHENTICATION_FAILED || err == FREERDP_ERROR_CONNECT_LOGON_FAILURE
                 || err == FREERDP_ERROR_CONNECT_WRONG_PASSWORD || err == FREERDP_ERROR_CONNECT_ACCESS_DENIED
                 || err == FREERDP_ERROR_CONNECT_PASSWORD_EXPIRED || err == FREERDP_ERROR_CONNECT_PASSWORD_MUST_CHANGE
                 || err == FREERDP_ERROR_CONNECT_PASSWORD_CERTAINLY_EXPIRED)
            emit_state(r, TD_STATE_AUTH_FAILED, m);
        else if (err == FREERDP_ERROR_CONNECT_CANCELLED || (r->silenced))
            emit_state(r, TD_STATE_DISCONNECTED, NULL);
        else
            emit_state(r, TD_STATE_ERROR, m);
        return NULL;
    }

    emit_state(r, TD_STATE_CONNECTED, NULL);

    while (!r->stop && !freerdp_shall_disconnect_context(context)) {
        HANDLE handles[64];
        DWORD count = freerdp_get_event_handles(context, handles, 64);
        if (count == 0) break;
        DWORD st = WaitForMultipleObjects(count, handles, FALSE, 100);
        if (st == WAIT_FAILED) break;
        if (!freerdp_check_event_handles(context)) break;
    }

    UINT32 err = freerdp_get_last_error(context);
    int user_stop = r->stop;
    freerdp_disconnect(instance);
    r->connected = 0;
    if (user_stop) emit_state(r, TD_STATE_DISCONNECTED, NULL);
    else if (err == FREERDP_ERROR_SUCCESS || err == FREERDP_ERROR_NONE) emit_state(r, TD_STATE_DISCONNECTED, "The session was closed by the server");
    else emit_state(r, TD_STATE_DISCONNECTED, freerdp_get_last_error_string(err));
    return NULL;
}

int td_rdp_start(TDRdp *r)
{
    if (pthread_create(&r->thread, NULL, worker, r) != 0) return -1;
    r->thread_started = 1;
    return 0;
}

void td_rdp_stop(TDRdp *r)
{
    if (!r) return;
    r->silenced = 1;
    r->stop = 1;
    if (r->ctx) freerdp_abort_connect_context(r->ctx);
    if (r->thread_started) { pthread_join(r->thread, NULL); r->thread_started = 0; }
}

void td_rdp_free(TDRdp *r)
{
    if (!r) return;
    if (r->thread_started) td_rdp_stop(r);
    if (r->ctx) freerdp_client_context_free(r->ctx);
    free(r->host); free(r->username); free(r->password); free(r->domain);
    free(r->drive_name); free(r->drive_path); free(r->config_dir); free(r->addin_path);
    free(r->mirror); free(r->clip_text);
    pthread_mutex_destroy(&r->lock);
    pthread_mutex_destroy(&r->clip_lock);
    free(r);
}

/* ---------- buffer / input ---------- */

void td_rdp_lock(TDRdp *r) { pthread_mutex_lock(&r->lock); }
void td_rdp_unlock(TDRdp *r) { pthread_mutex_unlock(&r->lock); }
const uint8_t *td_rdp_buffer(TDRdp *r, int *w, int *h, int *stride)
{
    *w = r->mw; *h = r->mh; *stride = r->mstride;
    return r->mirror;
}

static rdpInput *input_of(struct TDRdp *r) { return (r->connected && r->ctx) ? r->ctx->input : NULL; }

void td_rdp_mouse(TDRdp *r, uint16_t flags, int x, int y)
{
    rdpInput *in = input_of(r);
    if (in) freerdp_input_send_mouse_event(in, flags, (UINT16)(x < 0 ? 0 : x), (UINT16)(y < 0 ? 0 : y));
}
void td_rdp_xmouse(TDRdp *r, uint16_t flags, int x, int y)
{
    rdpInput *in = input_of(r);
    if (in) freerdp_input_send_extended_mouse_event(in, flags, (UINT16)x, (UINT16)y);
}
void td_rdp_key(TDRdp *r, int scancode, int extended, int down)
{
    rdpInput *in = input_of(r);
    if (!in) return;
    UINT16 flags = (UINT16)((down ? KBD_FLAGS_DOWN : KBD_FLAGS_RELEASE) | (extended ? KBD_FLAGS_EXTENDED : 0));
    freerdp_input_send_keyboard_event(in, flags, (UINT8)scancode);
}
void td_rdp_unicode_key(TDRdp *r, uint16_t unit, int down)
{
    rdpInput *in = input_of(r);
    if (in) freerdp_input_send_unicode_keyboard_event(in, down ? 0 : KBD_FLAGS_RELEASE, unit);
}
void td_rdp_sync_locks(TDRdp *r, uint32_t flags)
{
    rdpInput *in = input_of(r);
    if (in) freerdp_input_send_synchronize_event(in, flags);
}

void td_rdp_resize(TDRdp *r, int w, int h)
{
    if (!r->connected || !r->disp || !r->disp->SendMonitorLayout) return;
    if (w < 200) w = 200;
    if (h < 200) h = 200;
    if (w > 8192) w = 8192;
    if (h > 8192) h = 8192;
    w &= ~1;
    DISPLAY_CONTROL_MONITOR_LAYOUT m;
    memset(&m, 0, sizeof m);
    m.Flags = DISPLAY_CONTROL_MONITOR_PRIMARY;
    m.Width = (UINT32)w; m.Height = (UINT32)h;
    m.PhysicalWidth = (UINT32)(w * 254 / 960); m.PhysicalHeight = (UINT32)(h * 254 / 960);
    m.Orientation = 0;
    m.DesktopScaleFactor = 100;
    m.DeviceScaleFactor = 100;
    r->disp->SendMonitorLayout(r->disp, 1, &m);
}

void td_rdp_set_clipboard(TDRdp *r, const char *utf8)
{
    pthread_mutex_lock(&r->clip_lock);
    free(r->clip_text);
    r->clip_text = utf8 ? strdup(utf8) : NULL;
    pthread_mutex_unlock(&r->clip_lock);
    CliprdrClientContext *c = r->cliprdr;
    if (!c || !r->clip_ready || !utf8) return;
    CLIPRDR_FORMAT fmt;
    fmt.formatId = TD_CF_UNICODETEXT;
    fmt.formatName = NULL;
    CLIPRDR_FORMAT_LIST list;
    memset(&list, 0, sizeof list);
    list.common.msgType = CB_FORMAT_LIST;
    list.numFormats = 1;
    list.formats = &fmt;
    if (c->ClientFormatList) c->ClientFormatList(c, &list);
}
