// Поддельный llama-server для проверок NEXUS (инструмент разработчика, в приложение не входит).
// Принимает те же аргументы, что llama-server, слушает порт, отвечает на /health, /v1/models и
// /v1/chat/completions (с проверкой ключа из --api-key-file) и ведёт журнал в stderr.
// Поведение настраивается окружением:
//   FAKE_LLAMA_LOAD_SECONDS  сколько секунд /health отвечает 503 «Loading model»
//   FAKE_LLAMA_FAIL=1        завершиться с ошибкой CUDA сразу после запуска
//   FAKE_LLAMA_IGNORE_TERM=1 игнорировать SIGTERM (для проверки принудительного завершения)
// Сборка: cc -O1 -o fake-llama-server scripts/fake-llama-server.c
#include <arpa/inet.h>
#include <netinet/in.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

static void reply(int fd, int code, const char *status, const char *body) {
    char head[256];
    int n = snprintf(head, sizeof head, "HTTP/1.1 %d %s\r\nContent-Type: application/json\r\nContent-Length: %zu\r\nConnection: close\r\n\r\n", code, status, strlen(body));
    write(fd, head, n);
    write(fd, body, strlen(body));
}

static char g_key[256] = "";
static const char *g_model = NULL;
static int g_ctx = 4096, g_metrics = 0, g_active = 0;
static time_t g_ready_at = 0;
static long g_prompt_tokens = 0, g_pred_tokens = 0;
static double g_prompt_seconds = 0, g_pred_seconds = 0;
static pthread_mutex_t g_mu = PTHREAD_MUTEX_INITIALIZER;

static void *handle_conn(void *arg) {
    int c = (int)(intptr_t)arg;
        if (c < 0) return NULL;
        char buf[65536];
        int n = (int)read(c, buf, sizeof buf - 1);
        if (n <= 0) { close(c); return NULL; }
        buf[n] = 0;
        // Клиент может прислать заголовки и тело отдельными пакетами: дочитываем по Content-Length.
        {
            char *he = strstr(buf, "\r\n\r\n");
            char *cl = strcasestr(buf, "content-length:");
            if (he && cl) {
                int want = atoi(cl + 15), have = n - (int)(he + 4 - buf);
                while (have < want && n < (int)sizeof buf - 1) {
                    int m = (int)read(c, buf + n, sizeof buf - 1 - n);
                    if (m <= 0) break;
                    n += m; have += m; buf[n] = 0;
                }
            }
        }
        char method[8] = "", path[128] = "";
        sscanf(buf, "%7s %127s", method, path);
        // Заголовок Authorization.
        int authed = g_key[0] == 0;
        char *h = buf;
        while ((h = strcasestr(h, "authorization:")) != NULL) {
            h += 14;
            while (*h == ' ') h++;
            if (!strncasecmp(h, "bearer ", 7)) { h += 7; size_t kl = strlen(g_key); if (kl && !strncmp(h, g_key, kl) && (h[kl] == '\r' || h[kl] == '\n' || h[kl] == 0)) authed = 1; }
            break;
        }
        if (!strcmp(path, "/health")) {
            if (time(NULL) < g_ready_at) reply(c, 503, "Service Unavailable", "{\"error\":{\"code\":503,\"message\":\"Loading model\",\"type\":\"unavailable_error\"}}");
            else reply(c, 200, "OK", "{\"status\":\"ok\"}");
        } else if (!authed) {
            reply(c, 401, "Unauthorized", "{\"error\":{\"code\":401,\"message\":\"Invalid API Key\",\"type\":\"authentication_error\"}}");
        } else if (!strcmp(path, "/props")) {
            char out[4096];
            const char *ct = getenv("FAKE_CHAT_TEMPLATE");
            if (ct && *ct) snprintf(out, sizeof out, "{\"model_path\":\"%s\",\"total_slots\":2,\"build_info\":\"b9999-fake\",\"chat_template\":\"%s\",\"default_generation_settings\":{\"n_ctx\":%d}}", g_model, ct, g_ctx);
            else snprintf(out, sizeof out, "{\"model_path\":\"%s\",\"total_slots\":2,\"build_info\":\"b9999-fake\",\"default_generation_settings\":{\"n_ctx\":%d}}", g_model, g_ctx);
            reply(c, 200, "OK", out);
        } else if (!strcmp(path, "/slots")) {
            char out[1024];
            pthread_mutex_lock(&g_mu); int act = g_active; pthread_mutex_unlock(&g_mu);
            snprintf(out, sizeof out, "[{\"id\":0,\"n_ctx\":%d,\"is_processing\":%s,\"n_past\":%d},{\"id\":1,\"n_ctx\":%d,\"is_processing\":false}]", g_ctx, act > 0 ? "true" : "false", act > 0 ? 40 : 0, g_ctx);
            reply(c, 200, "OK", out);
        } else if (!strcmp(path, "/metrics")) {
            if (!g_metrics) { reply(c, 501, "Not Implemented", "{\"error\":{\"code\":501,\"message\":\"This server does not support metrics endpoint. Start it with `--metrics`\",\"type\":\"not_supported_error\"}}"); }
            else {
                char out[3072];
                pthread_mutex_lock(&g_mu);
                snprintf(out, sizeof out,
                    "# HELP llamacpp:prompt_tokens_total Number of prompt tokens processed.\n# TYPE llamacpp:prompt_tokens_total counter\nllamacpp:prompt_tokens_total %ld\n"
                    "llamacpp:prompt_seconds_total %.3f\nllamacpp:tokens_predicted_total %ld\nllamacpp:tokens_predicted_seconds_total %.3f\nllamacpp:n_decode_total %ld\n"
                    "# TYPE llamacpp:prompt_tokens_seconds gauge\nllamacpp:prompt_tokens_seconds %.3f\nllamacpp:predicted_tokens_seconds %.3f\n"
                    "llamacpp:requests_processing %d\nllamacpp:requests_deferred %d\nllamacpp:kv_cache_usage_ratio %.4f\nllamacpp:kv_cache_tokens %d\n",
                    g_prompt_tokens, g_prompt_seconds, g_pred_tokens, g_pred_seconds, g_pred_tokens,
                    g_prompt_seconds > 0 ? g_prompt_tokens / g_prompt_seconds : 0.0, g_pred_seconds > 0 ? g_pred_tokens / g_pred_seconds : 0.0,
                    g_active, g_active > 1 ? g_active - 1 : 0, g_active > 0 ? 40.0 / g_ctx : 0.0, g_active > 0 ? 40 : 0);
                pthread_mutex_unlock(&g_mu);
                const char *hd = "HTTP/1.1 200 OK\r\nContent-Type: text/plain; version=0.0.4\r\nConnection: close\r\n\r\n";
                write(c, hd, strlen(hd)); write(c, out, strlen(out));
            }
        } else if (!strcmp(path, "/v1/models")) {
            reply(c, 200, "OK", "{\"object\":\"list\",\"data\":[{\"id\":\"gpt-oss-20b\",\"object\":\"model\"}]}");
        } else if (!strcmp(path, "/v1/chat/completions") && !strcmp(method, "POST") && strstr(buf, "\"stream\":true")) {
            // Потоковый ответ (SSE). Поведение задаётся текстом запроса: [[long]] — длинный поток, [[cut]] — обрыв соединения,
            // [[empty]] — ответ без текста, [[err400]] — отказ из-за параметров.
            if (time(NULL) < g_ready_at) { reply(c, 503, "Service Unavailable", "{\"error\":{\"code\":503,\"message\":\"Loading model\"}}"); }
            else if (strstr(buf, "[[err400]]")) { reply(c, 400, "Bad Request", "{\"error\":{\"code\":400,\"message\":\"unsupported parameter: top_p\",\"type\":\"invalid_request_error\"}}"); }
            else {
                pthread_mutex_lock(&g_mu); g_active++; pthread_mutex_unlock(&g_mu);
                if (strstr(buf, "[[ttft]]")) usleep(400000);
                const char *hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n";
                write(c, hdr, strlen(hdr));
                int total = strstr(buf, "[[long]]") ? 300 : 6;
                int empty = strstr(buf, "[[empty]]") != NULL, cut = strstr(buf, "[[cut]]") != NULL;
                char chunk[512];
                snprintf(chunk, sizeof chunk, "data: {\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":null}}]}\n\n");
                write(c, chunk, strlen(chunk));
                int sent = 0;
                for (int i = 0; i < total && !empty; i++) {
                    if (i == 1) { snprintf(chunk, sizeof chunk, "data: {\"choices\":[{\"index\":0,\"delta\":{\"reasoning_content\":\"думаю \"}}]}\n\n"); write(c, chunk, strlen(chunk)); }
                    snprintf(chunk, sizeof chunk, "data: {\"choices\":[{\"index\":0,\"delta\":{\"content\":\"слово%d \"}}]}\n\n", i);
                    if (write(c, chunk, strlen(chunk)) < 0) break;
                    sent++;
                    if (cut && i == 2) { close(c); c = -1; pthread_mutex_lock(&g_mu); g_active--; g_pred_tokens += sent; g_pred_seconds += sent * 0.02; pthread_mutex_unlock(&g_mu); break; }
                    usleep(strstr(buf, "[[long]]") ? 30000 : 20000);
                }
                if (c >= 0) {
                    pthread_mutex_lock(&g_mu); g_active--; g_prompt_tokens += 12; g_prompt_seconds += 0.24; g_pred_tokens += sent; g_pred_seconds += sent * 0.02; pthread_mutex_unlock(&g_mu);
                    snprintf(chunk, sizeof chunk, "data: {\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":12,\"completion_tokens\":%d,\"total_tokens\":%d},"
                        "\"timings\":{\"prompt_n\":12,\"prompt_ms\":240.0,\"prompt_per_second\":50.0,\"predicted_n\":%d,\"predicted_ms\":%d,\"predicted_per_second\":50.0}}\n\ndata: [DONE]\n\n",
                        sent, sent + 12, sent, sent * 20);
                    write(c, chunk, strlen(chunk));
                }
            }
            if (c < 0) { fprintf(stderr, "request: %s %s (cut)\n", method, path); return NULL; }
        } else if (!strcmp(path, "/v1/chat/completions") && !strcmp(method, "POST")) {
            if (time(NULL) < g_ready_at) { reply(c, 503, "Service Unavailable", "{\"error\":{\"code\":503,\"message\":\"Loading model\"}}"); }
            else {
                int max_tokens = 16;
                char *m = strstr(buf, "\"max_tokens\":");
                if (m) max_tokens = atoi(m + 13);
                int produced = max_tokens < 24 ? max_tokens : 24;
                int prompt_n = n / 4;
                usleep(150000);
                char out[2048];
                snprintf(out, sizeof out,
                    "{\"choices\":[{\"finish_reason\":\"%s\",\"index\":0,\"message\":{\"role\":\"assistant\",\"content\":\"fake answer\",\"reasoning_content\":\"fake reasoning\"}}],"
                    "\"usage\":{\"completion_tokens\":%d,\"prompt_tokens\":%d,\"total_tokens\":%d},"
                    "\"timings\":{\"prompt_n\":%d,\"prompt_ms\":%.1f,\"prompt_per_second\":50.0,\"predicted_n\":%d,\"predicted_ms\":%.1f,\"predicted_per_second\":10.0}}",
                    max_tokens <= 24 ? "length" : "stop", produced, prompt_n, produced + prompt_n, prompt_n, prompt_n / 50.0 * 1000, produced, produced / 10.0 * 1000);
                reply(c, 200, "OK", out);
            }
        } else reply(c, 404, "Not Found", "{\"error\":{\"message\":\"not found\"}}");
        fprintf(stderr, "request: %s %s\n", method, path);
        close(c);
    return NULL;
}

int main(int argc, char **argv) {
    const char *host = "127.0.0.1", *model = NULL, *keyfile = NULL;
    int metrics = 0;
    int port = 8080, ctx = 4096, ngl = 0, nb = 2048, nub = 512, nth = 4;
    const char *ctk = "f16", *ctv = "f16";
    char key[256] = "";
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "-m") && i + 1 < argc) model = argv[++i];
        else if (!strcmp(argv[i], "--host") && i + 1 < argc) host = argv[++i];
        else if (!strcmp(argv[i], "--port") && i + 1 < argc) port = atoi(argv[++i]);
        else if (!strcmp(argv[i], "--metrics")) metrics = 1;
        else if (!strcmp(argv[i], "-c") && i + 1 < argc) ctx = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-ngl") && i + 1 < argc) ngl = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-b") && i + 1 < argc) nb = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-ub") && i + 1 < argc) nub = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-t") && i + 1 < argc) nth = atoi(argv[++i]);
        else if (!strcmp(argv[i], "-ctk") && i + 1 < argc) ctk = argv[++i];
        else if (!strcmp(argv[i], "-ctv") && i + 1 < argc) ctv = argv[++i];
        else if (!strcmp(argv[i], "--api-key-file") && i + 1 < argc) keyfile = argv[++i];
        else if (!strcmp(argv[i], "--version")) { printf("version: 1 (fake)\nbuilt with fake CUDA backend\n"); return 0; }
        else if (argv[i][0] == '-' && i + 1 < argc && argv[i + 1][0] != '-') i++;
    }
    fprintf(stderr, "main: build info: fake llama-server\nmain: model = %s, host = %s, port = %d\n", model ? model : "(none)", host, port);
    if (!model || access(model, R_OK) != 0) { fprintf(stderr, "error: failed to load model '%s'\n", model ? model : ""); return 1; }
    if (keyfile) {
        FILE *f = fopen(keyfile, "r");
        if (!f) { fprintf(stderr, "error: failed to open api key file\n"); return 1; }
        if (fgets(key, sizeof key, f)) key[strcspn(key, "\r\n")] = 0;
        fclose(f);
    }
    // Стартовые строки в формате llama.cpp: распределение слоёв и буферы зависят от -ngl (поддельные размеры, но настоящая структура строк).
    {
        int total = 25, off = ngl < 0 ? total : (ngl > total ? total : ngl);
        double gpu_w = off * 350.0, cpu_w = (total - off) * 450.0 + 120.0, kv = ctx / 1024.0 * 24.0;
        fprintf(stderr, "ggml_cuda_init: found 1 CUDA devices:\n  Device 0: NVIDIA GeForce RTX 3050 Ti Laptop GPU, compute capability 8.6, VMM: yes\n");
        fprintf(stderr, "print_info: n_layer          = 24\nload_tensors: loading model tensors, this can take a while... (mmap = true)\n");
        fprintf(stderr, "load_tensors: offloading %d repeating layers to GPU\nload_tensors: offloaded %d/%d layers to GPU\n", off > 24 ? 24 : off, off, total);
        fprintf(stderr, "load_tensors:   CPU_Mapped model buffer size = %9.2f MiB\n", cpu_w);
        if (off > 0) fprintf(stderr, "load_tensors:        CUDA0 model buffer size = %9.2f MiB\n", gpu_w);
        fprintf(stderr, "llama_context: n_ctx         = %d\nllama_context: n_ctx_per_seq = %d\nllama_context: n_batch       = %d\nllama_context: n_ubatch      = %d\nllama_context: flash_attn    = auto\n", ctx, ctx, nb, nub);
        fprintf(stderr, "llama_kv_cache: size = %8.2f MiB (%6d cells, %3d layers,  1/1 seqs), K (%s): %8.2f MiB, V (%s): %8.2f MiB\n", kv, ctx, 12, ctk, kv / 2, ctv, kv / 2);
        if (off > 0) fprintf(stderr, "llama_kv_cache:      CUDA0 KV buffer size = %8.2f MiB\n", kv * off / total);
        fprintf(stderr, "llama_kv_cache:        CPU KV buffer size = %8.2f MiB\n", kv * (total - off) / total);
        if (off > 0) fprintf(stderr, "llama_context:      CUDA0 compute buffer size = %8.2f MiB\nllama_context:  CUDA_Host compute buffer size = %8.2f MiB\n", 98.5, 12.25);
        else fprintf(stderr, "llama_context:        CPU compute buffer size = %8.2f MiB\n", 110.0);
        fprintf(stderr, "system_info: n_threads = %d (n_threads_batch = %d) / 12 | CUDA : ARCHS = 860 | CPU : SSE3 = 1 |\n", nth, nth);
        fprintf(stderr, "llama_context: warn: this is a test fixture, API key file is /secret/path\n");
    }
    if (getenv("FAKE_LLAMA_FAIL")) { usleep(300000); fprintf(stderr, "CUDA error: out of memory\nllama_model_load: error loading model\n"); return 1; }
    if (getenv("FAKE_LLAMA_IGNORE_TERM")) signal(SIGTERM, SIG_IGN);
    signal(SIGPIPE, SIG_IGN);

    int s = socket(AF_INET, SOCK_STREAM, 0), one = 1;
    setsockopt(s, SOL_SOCKET, SO_REUSEADDR, &one, sizeof one);
    struct sockaddr_in a = {0};
    a.sin_family = AF_INET;
    a.sin_port = htons(port);
    if (inet_pton(AF_INET, host, &a.sin_addr) != 1) a.sin_addr.s_addr = htonl(INADDR_ANY);
    if (bind(s, (struct sockaddr *)&a, sizeof a) != 0 || listen(s, 16) != 0) { fprintf(stderr, "couldn't bind HTTP server socket, hostname: %s, port: %d\n", host, port); return 1; }
    strncpy(g_key, key, sizeof g_key - 1); g_model = model; g_ctx = ctx; g_metrics = metrics;
    time_t ready_at = time(NULL) + (getenv("FAKE_LLAMA_LOAD_SECONDS") ? atoi(getenv("FAKE_LLAMA_LOAD_SECONDS")) : 0);
    g_ready_at = ready_at;
    fprintf(stderr, "main: server is listening on http://%s:%d\n", host, port);

    for (;;) {
        int c = accept(s, NULL, NULL);
        if (c < 0) continue;
        pthread_t th;
        if (pthread_create(&th, NULL, handle_conn, (void *)(intptr_t)c) == 0) pthread_detach(th); else close(c);
    }
}
