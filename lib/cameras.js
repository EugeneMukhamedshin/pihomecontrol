"use strict";
// Камеры: список и прокси HLS через приложение.
//
// mediamtx стоит на регистраторе и ничего не знает про вход в приложение.
// Наружу (и в тоннель) смотрит только Pi, поэтому HLS отдаём через приложение:
// тот же cookie, тот же origin, никаких прямых ссылок на регистратор в браузере.
//
// Настройки (config/pihomecontrol.env):
//   CAMERAS_BASE_URL=http://192.168.1.55:8888
//   CAMERAS=cam1_main:Калитка,cam2_main:Двор,cam3_main:Порт 3
//
// Путь камеры — это имя пути в mediamtx, а не адрес камеры.
//
// Про cookie: mediamtx проверяет клиента редиректом на ?cookieCheck=1 и ставит
// cookie с флагами Secure/SameSite=None — по HTTP браузер такое не сохранит и
// уйдёт в бесконечный редирект. Поэтому редиректы и cookie обрабатываем сами:
// браузер видит только готовый плейлист, а cookie живёт в памяти процесса.

const http = require("http");
const { URL } = require("url");

// Имя пути в mediamtx: только латиница, цифры и подчёркивание.
// Заодно защищает от подстановки чужих адресов в URL.
const PATH_RE = /^[a-z0-9][a-z0-9_]*$/;

const UPSTREAM_TIMEOUT_MS = 10000;
const MAX_REDIRECTS = 4;

function parseList(raw) {
    const list = [];
    String(raw || "").split(",").forEach(function (chunk) {
        const item = chunk.trim();
        if (!item) {
            return;
        }
        const sep = item.indexOf(":");
        const path = (sep === -1 ? item : item.slice(0, sep)).trim();
        const name = (sep === -1 ? "" : item.slice(sep + 1)).trim() || path;
        if (!PATH_RE.test(path)) {
            return;
        }
        list.push({ id: path, name: name });
    });
    return list;
}

function parseCookieHeader(values, into) {
    const list = Array.isArray(values) ? values : (values ? [values] : []);
    list.forEach(function (line) {
        const pair = String(line).split(";")[0];
        const eq = pair.indexOf("=");
        if (eq <= 0) {
            return;
        }
        const name = pair.slice(0, eq).trim();
        const value = pair.slice(eq + 1).trim();
        if (name) {
            into.set(name, value);
        }
    });
}

function create(options) {
    const baseUrl = String((options && options.baseUrl) || "").replace(/\/+$/, "");
    const list = parseList(options && options.list);
    const byId = new Map(list.map(function (cam) { return [cam.id, cam]; }));
    const jars = new Map();

    function enabled() {
        return Boolean(baseUrl) && list.length > 0;
    }

    function snapshot() {
        return list.map(function (cam) {
            return { id: cam.id, name: cam.name };
        });
    }

    function find(id) {
        return byId.get(id) || null;
    }

    function jarFor(id) {
        if (!jars.has(id)) {
            jars.set(id, new Map());
        }
        return jars.get(id);
    }

    function cookieHeader(id) {
        const jar = jarFor(id);
        if (jar.size === 0) {
            return "";
        }
        return Array.from(jar.entries()).map(function (pair) {
            return pair[0] + "=" + pair[1];
        }).join("; ");
    }

    // Заголовки, которые нельзя передавать как есть (hop-by-hop и наши).
    function filterHeaders(raw) {
        const out = {};
        Object.keys(raw || {}).forEach(function (key) {
            const lower = key.toLowerCase();
            if (lower === "connection" || lower === "keep-alive" || lower === "transfer-encoding" ||
                lower === "upgrade" || lower === "proxy-authenticate" || lower === "proxy-authorization" ||
                lower === "te" || lower === "trailer" || lower === "set-cookie") {
                return;
            }
            out[key] = raw[key];
        });
        return out;
    }

    // Плейлисты mediamtx могут ссылаться на абсолютные пути своего сервера.
    // Переписываем их на наш префикс, иначе браузер уйдёт в никуда.
    function rewritePlaylist(body, id, camPath) {
        const from = "/" + camPath + "/";
        const to = "/cam/" + id + "/";
        return body.split(from).join(to);
    }

    function redirectTarget(location, cam) {
        if (typeof location !== "string" || !location) {
            return null;
        }
        const prefix = "/" + cam.id + "/";
        if (location.indexOf("//") === 0) {
            return null;
        }
        if (location.indexOf("http://") === 0 || location.indexOf("https://") === 0) {
            try {
                const parsed = new URL(location);
                return parsed.pathname + parsed.search;
            } catch (err) {
                return null;
            }
        }
        if (location.charAt(0) === "/") {
            return location;
        }
        return prefix + location;
    }

    function proxy(req, res, id, restPath) {
        const cam = find(id);
        if (!cam) {
            res.writeHead(404, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
            return res.end("404 Not Found");
        }
        if (!enabled()) {
            res.writeHead(503, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
            return res.end("503 Камеры не настроены (CAMERAS_BASE_URL)");
        }

        const query = req.url && req.url.indexOf("?") !== -1 ? req.url.slice(req.url.indexOf("?")) : "";
        const method = req.method === "HEAD" ? "HEAD" : "GET";
        let hops = 0;

        function fail(code, text) {
            if (!res.headersSent) {
                res.writeHead(code, { "Content-Type": "text/plain; charset=utf-8", "Cache-Control": "no-store" });
            }
            res.end(text);
        }

        function step(upstreamPath) {
            if (hops++ > MAX_REDIRECTS) {
                return fail(502, "502 Слишком много перенаправлений");
            }

            let url;
            try {
                url = new URL(baseUrl + upstreamPath);
            } catch (err) {
                return fail(502, "502 Bad Gateway");
            }

            const headers = {
                "User-Agent": "pihomecontrol-cameras",
                "Accept": "*/*"
            };
            const cookie = cookieHeader(id);
            if (cookie) {
                headers.Cookie = cookie;
            }

            const upstream = http.request({
                protocol: url.protocol,
                hostname: url.hostname,
                port: url.port,
                path: url.pathname + url.search,
                method: method,
                headers: headers,
                timeout: UPSTREAM_TIMEOUT_MS
            }, function (up) {
                // Cookie от mediamtx держим у себя: браузеру они не нужны,
                // а с флагами Secure по HTTP он их всё равно не сохранит.
                if (up.headers["set-cookie"]) {
                    parseCookieHeader(up.headers["set-cookie"], jarFor(id));
                }

                if (up.statusCode >= 300 && up.statusCode < 400 && up.headers.location) {
                    up.resume();
                    const next = redirectTarget(up.headers.location, cam);
                    if (!next) {
                        return fail(502, "502 Некорректное перенаправление");
                    }
                    return step(next);
                }

                const outHeaders = filterHeaders(up.headers);
                const contentType = String(outHeaders["content-type"] || "");
                const isPlaylist = contentType.indexOf("mpegurl") !== -1 ||
                    String(url.pathname).endsWith(".m3u8");

                if (!isPlaylist) {
                    res.writeHead(up.statusCode || 502, outHeaders);
                    up.pipe(res);
                    up.on("error", function () {
                        try { res.destroy(); } catch (ignored) { /* уже закрыто */ }
                    });
                    return;
                }

                // Плейлист маленький — читаем целиком, чтобы переписать пути.
                const chunks = [];
                let size = 0;
                up.on("data", function (chunk) {
                    size += chunk.length;
                    if (size > 1024 * 1024) {
                        up.destroy();
                        return;
                    }
                    chunks.push(chunk);
                });
                up.on("end", function () {
                    const text = Buffer.concat(chunks).toString("utf8");
                    const body = rewritePlaylist(text, id, cam.id);
                    delete outHeaders["content-length"];
                    res.writeHead(up.statusCode || 200, outHeaders);
                    res.end(method === "HEAD" ? undefined : body);
                });
                up.on("error", function () { fail(502, "502 Камера недоступна"); });
            });

            upstream.on("timeout", function () {
                upstream.destroy(new Error("E_TIMEOUT"));
            });
            upstream.on("error", function () { fail(502, "502 Камера недоступна"); });
            upstream.end();
        }

        step("/" + cam.id + "/" + restPath + query);
    }

    return {
        enabled: enabled,
        snapshot: snapshot,
        find: find,
        proxy: proxy
    };
}

module.exports = { create: create, parseList: parseList };
