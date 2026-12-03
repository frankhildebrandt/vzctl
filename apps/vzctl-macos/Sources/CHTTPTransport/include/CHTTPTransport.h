#ifndef VZ_HTTP_TRANSPORT_H
#define VZ_HTTP_TRANSPORT_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct vz_http_task vz_http_task;
typedef bool (*vz_http_headers)(void *context, int status, const char *content_type);
typedef bool (*vz_http_bytes)(void *context, const uint8_t *bytes, size_t count);

// Each task runs exactly one transfer. Cancel can be called from any thread,
// including before run. Destroy after run and after the last cancel call.
vz_http_task *vz_http_create(void);
void vz_http_cancel(vz_http_task *task);
bool vz_http_cancelled(vz_http_task *task);
void vz_http_destroy(vz_http_task *task);
bool vz_http_is_transient(int code);

// A synchronous HTTP/1.1 transfer. Returns zero on success or a CURLcode.
// All strings, body bytes and callback context are borrowed for this call.
int vz_http_run(vz_http_task *task, const char *method, const char *url,
                const char *socket_path, const char *auth_header,
                const char *content_header, const uint8_t *body, size_t body_size,
                bool has_body, bool streaming, vz_http_headers headers,
                vz_http_bytes bytes, void *context);

#endif
