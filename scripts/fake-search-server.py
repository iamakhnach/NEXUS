#!/usr/bin/env python3
"""Имитация провайдеров веб-поиска для проверок NEXUS: Brave, SearXNG, Tavily и «свой» JSON API.
Запуск: fake-search-server.py PORT. Печатает READY, когда слушает. GET /last возвращает последний запрос (путь, заголовки, тело) —
по нему проверки убеждаются, что ключ ушёл только в заголовке. Ключи: brave=BK, tavily=TK, custom=CK (заголовок X-Key)."""
import json, sys, time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

PAGES = [
    ("https://www.example.com/guide", "Руководство %s", "Подробное описание: %s и как это работает.", "2026-11-01"),
    ("https://news.example.org/item", "Новости: %s", "Свежие новости про %s.", "2026-11-10"),
    ("https://blog.spam.io/post", "Блог о %s", "Реклама и %s.", "2025-01-02"),
    ("https://docs.python.org/3/lib", "Документация %s", "Официальная документация: %s.", "2024-05-05"),
    ("https://www.example.com/guide", "Дубликат %s", "Тот же адрес, что и первый результат.", "2026-11-01"),
    ("ftp://files.example.net/x", "Не http %s", "Такой адрес приложение отбрасывает.", "2026-01-01"),
]
LAST = {}

def results(q, n, include=None, exclude=None):
    out = []
    for url, t, d, date in PAGES:
        host = urlparse(url).hostname or ""
        if exclude and any(host == e or host.endswith("." + e) for e in exclude): continue
        if include and not any(host == e or host.endswith("." + e) for e in include): continue
        out.append({"url": url, "title": t.replace("%s", q), "desc": d.replace("%s", q), "date": date})
    return out[:n]

class H(BaseHTTPRequestHandler):
    def log_message(self, *a): pass

    def send(self, code, obj, raw=None):
        body = raw if raw is not None else json.dumps(obj, ensure_ascii=False).encode()
        self.send_response(code); self.send_header("Content-Type", "application/json"); self.send_header("Content-Length", str(len(body))); self.end_headers(); self.wfile.write(body)

    def record(self, body=b""):
        LAST.clear(); LAST.update({"path": self.path, "headers": {k.lower(): v for k, v in self.headers.items()}, "body": body.decode("utf-8", "replace")})

    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/last": return self.send(200, LAST)
        self.record()
        qt = (q.get("q") or q.get("query") or [""])[0]
        if u.path == "/error500": return self.send(500, {"error": "внутренняя ошибка BK"})
        if u.path == "/badjson": return self.send(200, None, raw=b"<html>not json</html>")
        if u.path == "/slow": time.sleep(3); return self.send(200, {"results": []})
        if u.path == "/brave":
            if self.headers.get("X-Subscription-Token") != "BK": return self.send(401, {"message": "invalid token"})
            n = int((q.get("count") or ["5"])[0])
            return self.send(200, {"web": {"results": [{"title": r["title"], "url": r["url"], "description": r["desc"], "page_age": r["date"]} for r in results(qt, n)]}})
        if u.path == "/searxng/search":
            return self.send(200, {"results": [{"title": r["title"], "url": r["url"], "content": r["desc"], "publishedDate": r["date"]} for r in results(qt, 10)]})
        if u.path == "/custom":
            if self.headers.get("X-Key") != "CK": return self.send(403, {"error": "forbidden"})
            return self.send(200, {"items": [{"name": r["title"], "link": r["url"], "text": r["desc"], "when": r["date"]} for r in results(qt, 10)]})
        if u.path == "/rate": return self.send(429, {"error": "too many requests"})
        if u.path in ("/ddg/html/", "/ddg/blocked"):
            if u.path == "/ddg/blocked":
                page = "<html><body><div class='anomaly-modal__modal'>Unfortunately, bots use DuckDuckGo too. Please complete the following challenge</div><form id='challenge-form'></form></body></html>"
            else:
                items = ""
                for url, t, d, date in PAGES:
                    items += ('<div class="result results_links results_links_deep web-result"><h2 class="result__title">'
                              '<a rel="nofollow" class="result__a" href="//duckduckgo.com/l/?uddg=%s&amp;rut=abc">%s &amp; <b>%s</b></a></h2>'
                              '<a class="result__snippet" href="//duckduckgo.com/l/?uddg=%s&amp;rut=abc">%s <b>тест</b> &#x27;текст&#x27;</a></div>') % (
                                  url.replace(":", "%3A").replace("/", "%2F"), t.replace("%s", qt), qt, url.replace(":", "%3A").replace("/", "%2F"), d.replace("%s", qt))
                items += '<div class="result result--ad"><a class="result__a" href="https://duckduckgo.com/y.js?ad_provider=bing&amp;u=1">Реклама</a></div>'
                page = "<html><head><title>DuckDuckGo</title></head><body>" + items + "</body></html>"
            b = page.encode("utf-8")
            self.send_response(200); self.send_header("Content-Type", "text/html; charset=utf-8"); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b); return
        self.send(404, {"error": "not found"})

    def do_POST(self):
        n = int(self.headers.get("Content-Length") or 0); raw = self.rfile.read(n)
        self.record(raw)
        if urlparse(self.path).path == "/tavily":
            if self.headers.get("Authorization") != "Bearer TK": return self.send(401, {"detail": "bad key"})
            b = json.loads(raw or b"{}")
            rs = results(b.get("query", ""), int(b.get("max_results", 5)), b.get("include_domains"), b.get("exclude_domains"))
            return self.send(200, {"results": [{"title": r["title"], "url": r["url"], "content": r["desc"], "published_date": r["date"]} for r in rs]})
        self.send(404, {"error": "not found"})

if __name__ == "__main__":
    srv = ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), H)
    print("READY", flush=True)
    srv.serve_forever()
