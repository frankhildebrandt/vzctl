#include "CHTTPTransport.h"
#include <curl/curl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

struct vz_http_task {
    CURLM *multi;
    atomic_bool cancelled;
};

static pthread_once_t curl_once = PTHREAD_ONCE_INIT;
static CURLcode init_result;
static void initialize_curl(void) { init_result = curl_global_init(CURL_GLOBAL_DEFAULT); }

vz_http_task *vz_http_create(void) {
    pthread_once(&curl_once, initialize_curl);
    if (init_result != CURLE_OK) return NULL;
    vz_http_task *task = calloc(1, sizeof(*task));
    if (!task) return NULL;
    atomic_init(&task->cancelled, false);
    task->multi = curl_multi_init();
    if (!task->multi) {
        free(task);
        return NULL;
    }
    return task;
}

void vz_http_cancel(vz_http_task *task) {
    atomic_store(&task->cancelled, true);
    curl_multi_wakeup(task->multi);
}

bool vz_http_cancelled(vz_http_task *task) {
    return atomic_load(&task->cancelled);
}

void vz_http_destroy(vz_http_task *task) {
    curl_multi_cleanup(task->multi);
    free(task);
}

bool vz_http_is_transient(int code) {
    switch ((CURLcode)code) {
        case CURLE_COULDNT_CONNECT:
        case CURLE_OPERATION_TIMEDOUT:
        case CURLE_PARTIAL_FILE:
        case CURLE_GOT_NOTHING:
        case CURLE_SEND_ERROR:
        case CURLE_RECV_ERROR:
            return true;
        default:
            return false;
    }
}

struct sink {
    CURL *easy;
    vz_http_headers headers;
    vz_http_bytes bytes;
    void *context;
    size_t header_size;
    bool ready;
};

static size_t receive_header(char *data, size_t size, size_t n, void *userdata) {
    struct sink *sink = userdata;
    size_t count = size * n;
    if (count > 65536 - sink->header_size) return 0;
    sink->header_size += count;
    if (!sink->ready && ((count == 2 && memcmp(data, "\r\n", 2) == 0) ||
                         (count == 1 && data[0] == '\n'))) {
        long status = 0;
        char *type = NULL;
        curl_easy_getinfo(sink->easy, CURLINFO_RESPONSE_CODE, &status);
        curl_easy_getinfo(sink->easy, CURLINFO_CONTENT_TYPE, &type);
        if (status >= 200) {
            sink->ready = true;
            if (!sink->headers(sink->context, (int)status, type)) return 0;
        }
    }
    return count;
}

static size_t receive_bytes(char *data, size_t size, size_t n, void *userdata) {
    struct sink *sink = userdata;
    size_t count = size * n;
    return sink->bytes(sink->context, (const uint8_t *)data, count) ? count : 0;
}

static bool append(struct curl_slist **list, const char *value) {
    if (!value) return true;
    struct curl_slist *result = curl_slist_append(*list, value);
    if (!result) return false;
    *list = result;
    return true;
}

static CURLcode transfer(vz_http_task *task, struct sink *sink, bool streaming) {
    uint64_t started = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    for (;;) {
        if (vz_http_cancelled(task)) return CURLE_ABORTED_BY_CALLBACK;
        int running;
        if (curl_multi_perform(task->multi, &running) != CURLM_OK) return CURLE_RECV_ERROR;
        if (!running) break;
        // An established event stream may stay silent. A peer that accepted
        // the connection but never sent HTTP headers must still time out.
        if (streaming && !sink->ready &&
            clock_gettime_nsec_np(CLOCK_MONOTONIC) - started >= 10000000000ULL) {
            return CURLE_OPERATION_TIMEDOUT;
        }
        int wait_ms = streaming && !sink->ready ? 1000 : 30000;
        if (curl_multi_poll(task->multi, NULL, 0, wait_ms, NULL) != CURLM_OK)
            return CURLE_RECV_ERROR;
    }
    int remaining;
    CURLMsg *message;
    while ((message = curl_multi_info_read(task->multi, &remaining)) != NULL) {
        if (message->msg == CURLMSG_DONE) return message->data.result;
    }
    return CURLE_RECV_ERROR;
}

int vz_http_run(vz_http_task *task, const char *method, const char *url,
                const char *socket_path, const char *auth_header,
                const char *content_header, const uint8_t *body, size_t body_size,
                bool has_body, bool streaming, vz_http_headers headers,
                vz_http_bytes bytes, void *context) {
    CURL *easy = curl_easy_init();
    if (!easy) return CURLE_FAILED_INIT;
    struct sink sink = { .easy = easy, .headers = headers, .bytes = bytes, .context = context };
    struct curl_slist *fields = NULL;
    CURLcode result = CURLE_OUT_OF_MEMORY;
    if (!append(&fields, auth_header) || !append(&fields, content_header) ||
        !append(&fields, "Expect:") || !append(&fields, "Connection: close") ||
        (streaming && !append(&fields, "Accept: text/event-stream"))) goto cleanup;

#define SET(option, value) do { result = curl_easy_setopt(easy, option, value); \
    if (result != CURLE_OK) goto cleanup; } while (0)
    SET(CURLOPT_URL, url);
    SET(CURLOPT_UNIX_SOCKET_PATH, socket_path);
    SET(CURLOPT_PROTOCOLS_STR, "http");
    SET(CURLOPT_PROXY, "");
    SET(CURLOPT_FOLLOWLOCATION, 0L);
    SET(CURLOPT_PATH_AS_IS, 1L);
    SET(CURLOPT_HTTP_VERSION, (long)CURL_HTTP_VERSION_1_1);
    SET(CURLOPT_NOSIGNAL, 1L);
    SET(CURLOPT_CONNECTTIMEOUT_MS, 5000L);
    SET(CURLOPT_TIMEOUT, streaming ? 0L : 300L);
    SET(CURLOPT_HTTPHEADER, fields);
    if (has_body) {
        SET(CURLOPT_POSTFIELDSIZE_LARGE, (curl_off_t)body_size);
        SET(CURLOPT_POSTFIELDS, body_size ? (const char *)body : "");
    }
    if (strcmp(method, "HEAD") == 0) SET(CURLOPT_NOBODY, 1L);
    SET(CURLOPT_CUSTOMREQUEST, method);
    SET(CURLOPT_HEADERFUNCTION, receive_header);
    SET(CURLOPT_HEADERDATA, &sink);
    SET(CURLOPT_WRITEFUNCTION, receive_bytes);
    SET(CURLOPT_WRITEDATA, &sink);
#undef SET
    result = CURLE_FAILED_INIT;
    if (curl_multi_add_handle(task->multi, easy) == CURLM_OK) {
        result = transfer(task, &sink, streaming);
        curl_multi_remove_handle(task->multi, easy);
    }
cleanup:
    curl_easy_cleanup(easy);
    curl_slist_free_all(fields);
    return (int)result;
}
