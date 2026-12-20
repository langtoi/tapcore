#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#import <arpa/inet.h>
#import <errno.h>
#import <ifaddrs.h>
#import <netinet/in.h>
#import <netinet/tcp.h>
#import <pthread.h>
#import <pthread/qos.h>
#import <stdatomic.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <sys/wait.h>
#import <unistd.h>

#include "tapcore.h"

static int g_activeWebPort = 0;
static _Atomic int g_wsScreenClients = 0;

int tapcore_web_active_port(void) {
    return g_activeWebPort;
}

static NSString *localWiFiIP(void) {
    NSString *ip = @"127.0.0.1";
    struct ifaddrs *ifaddr = NULL;
    if (getifaddrs(&ifaddr) == 0) {
        for (struct ifaddrs *ifa = ifaddr; ifa != NULL; ifa = ifa->ifa_next) {
            if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
            NSString *name = [NSString stringWithUTF8String:ifa->ifa_name];
            if ([name isEqualToString:@"en0"] || [name isEqualToString:@"en1"]) {
                char buf[INET_ADDRSTRLEN] = {0};
                struct sockaddr_in *sin = (struct sockaddr_in *)ifa->ifa_addr;
                if (inet_ntop(AF_INET, &sin->sin_addr, buf, sizeof(buf))) {
                    ip = [NSString stringWithUTF8String:buf];
                    break;
                }
            }
        }
        freeifaddrs(ifaddr);
    }
    return ip;
}

static NSString *urlDecode(NSString *s) {
    if (!s) return @"";
    NSString *plusFixed = [s stringByReplacingOccurrencesOfString:@"+" withString:@" "];
    return [plusFixed stringByRemovingPercentEncoding] ?: plusFixed;
}

static NSDictionary<NSString *, NSString *> *parseQuery(NSString *qs) {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    if (qs.length == 0) return d;
    for (NSString *pair in [qs componentsSeparatedByString:@"&"]) {
        NSRange eq = [pair rangeOfString:@"="];
        if (eq.location == NSNotFound) {
            NSString *k = urlDecode(pair);
            if (k.length) d[k] = @"";
        } else {
            NSString *k = urlDecode([pair substringToIndex:eq.location]);
            NSString *v = urlDecode([pair substringFromIndex:eq.location + 1]);
            if (k.length) d[k] = v;
        }
    }
    return d;
}

static NSString *safeRelPath(NSString *p) {
    if (!p) return nil;
    while ([p hasPrefix:@"/"]) p = [p substringFromIndex:1];
    if (p.length == 0 || [p containsString:@".."]) return nil;
    return p;
}

static NSString *safeDataName(NSString *name) {
    if (!name.length || name.length > 100) return nil;
    if ([name containsString:@"/"] || [name containsString:@"\\"] || [name containsString:@".."]) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-"];
    if ([name rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) return nil;
    return name;
}

static NSString *safeAppSlug(NSString *slug) {
    if (!slug.length || slug.length > 64) return nil;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-"];
    if ([slug rangeOfCharacterFromSet:[allowed invertedSet]].location != NSNotFound) return nil;
    return slug;
}

static void sendAllBytes(int fd, const void *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = send(fd, (const char *)buf + sent, len - sent, 0);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            break;
        }
        sent += (size_t)w;
    }
}

static void sendResponse(int fd, int code, const char *reason, const char *ctype, const void *body, size_t len) {
    char hdr[512];
    int hn = snprintf(hdr, sizeof(hdr),
        "HTTP/1.1 %d %s\r\n"
        "Content-Type: %s\r\n"
        "Content-Length: %zu\r\n"
        "Access-Control-Allow-Origin: *\r\n"
        "Access-Control-Allow-Methods: GET, POST, DELETE, OPTIONS\r\n"
        "Access-Control-Allow-Headers: Content-Type\r\n"
        "Cache-Control: no-store\r\n"
        "Connection: close\r\n\r\n",
        code, reason, ctype, len);
    if (hn > 0) sendAllBytes(fd, hdr, (size_t)hn);
    if (body && len > 0) sendAllBytes(fd, body, len);
}

static BOOL sendAllBytesChecked(int fd, const void *buf, size_t len) {
    size_t sent = 0;
    while (sent < len) {
        ssize_t w = send(fd, (const char *)buf + sent, len - sent, 0);
        if (w <= 0) {
            if (w < 0 && errno == EINTR) continue;
            return NO;
        }
        sent += (size_t)w;
    }
    return YES;
}

static BOOL sendWsFrame(int fd, uint8_t opcode, const void *data, size_t len) {
    uint8_t hdr[10];
    size_t hlen = 0;
    hdr[0] = (uint8_t)(0x80 | (opcode & 0x0F));
    if (len < 126) {
        hdr[1] = (uint8_t)len;
        hlen = 2;
    } else if (len <= 0xFFFF) {
        hdr[1] = 126;
        hdr[2] = (uint8_t)((len >> 8) & 0xFF);
        hdr[3] = (uint8_t)(len & 0xFF);
        hlen = 4;
    } else {
        hdr[1] = 127;
        for (int i = 0; i < 8; i++) {
            hdr[2 + i] = (uint8_t)(((uint64_t)len >> ((7 - i) * 8)) & 0xFF);
        }
        hlen = 10;
    }
    if (!sendAllBytesChecked(fd, hdr, hlen)) return NO;
    if (len > 0 && !sendAllBytesChecked(fd, data, len)) return NO;
    return YES;
}

static void handleWsScreen(int cfd, NSString *wsKey, NSDictionary<NSString *, NSString *> *query) {
    if (!wsKey.length) {
        sendResponse(cfd, 400, "Bad Request", "text/plain", "Missing Sec-WebSocket-Key", 25);
        return;
    }
    NSString *acceptSrc = [wsKey stringByAppendingString:@"258EAFA5-E914-47DA-95CA-C5AB0DC85B11"];
    NSData *srcData = [acceptSrc dataUsingEncoding:NSASCIIStringEncoding];
    unsigned char digest[CC_SHA1_DIGEST_LENGTH];
    CC_SHA1(srcData.bytes, (CC_LONG)srcData.length, digest);
    NSString *acceptB64 = [[NSData dataWithBytes:digest length:sizeof(digest)] base64EncodedStringWithOptions:0];

    NSString *resp = [NSString stringWithFormat:
        @"HTTP/1.1 101 Switching Protocols\r\n"
         "Upgrade: websocket\r\n"
         "Connection: Upgrade\r\n"
         "Sec-WebSocket-Accept: %@\r\n\r\n", acceptB64];
    NSData *respData = [resp dataUsingEncoding:NSASCIIStringEncoding];
    if (!sendAllBytesChecked(cfd, respData.bytes, respData.length)) return;

    int one = 1;
    setsockopt(cfd, IPPROTO_TCP, TCP_NODELAY, &one, sizeof(one));
    struct timeval sndTv = {3, 0};
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &sndTv, sizeof(sndTv));

    double scale = query[@"scale"] ? query[@"scale"].doubleValue : 0.35;
    double quality = query[@"quality"] ? query[@"quality"].doubleValue : 0.38;
    int targetFps = query[@"fps"] ? query[@"fps"].intValue : 30;
    if (targetFps < 5) targetFps = 5;
    if (targetFps > 60) targetFps = 60;
    long frameIntervalUs = 1000000L / targetFps;

    atomic_fetch_add(&g_wsScreenClients, 1);
    for (;;) {
        @autoreleasepool {
            struct timeval t0, t1;
            gettimeofday(&t0, NULL);

            // Poll non-blocking for close/ping frames from client
            uint8_t rxBuf[256];
            ssize_t r = recv(cfd, rxBuf, sizeof(rxBuf), MSG_DONTWAIT);
            if (r == 0) break;
            if (r < 0 && errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR) break;
            if (r >= 2) {
                uint8_t op = rxBuf[0] & 0x0F;
                if (op == 0x8) break; // close frame
                if (op == 0x9) {      // ping -> pong
                    if (!sendWsFrame(cfd, 0xA, NULL, 0)) break;
                }
            }

            NSData *jpeg = tapcore_capture_jpeg(scale, quality, NULL, NULL);
            if (jpeg.length > 0) {
                if (!sendWsFrame(cfd, 0x2, jpeg.bytes, jpeg.length)) break;
            } else {
                usleep(30000);
                continue;
            }

            gettimeofday(&t1, NULL);
            long elapsedUs = (t1.tv_sec - t0.tv_sec) * 1000000L + (t1.tv_usec - t0.tv_usec);
            if (elapsedUs < frameIntervalUs) {
                usleep((useconds_t)(frameIntervalUs - elapsedUs));
            }
        }
    }
    atomic_fetch_sub(&g_wsScreenClients, 1);
}

static void sendJSON(int fd, int code, id obj) {
    NSError *err = nil;
    NSData *d = [NSJSONSerialization dataWithJSONObject:obj options:0 error:&err];
    if (!d) d = [@"{}" dataUsingEncoding:NSUTF8StringEncoding];
    const char *reason = (code == 200) ? "OK" : (code == 400) ? "Bad Request" : (code == 404) ? "Not Found" : "Error";
    sendResponse(fd, code, reason, "application/json; charset=utf-8", d.bytes, d.length);
}

static void handleWebClient(int cfd) {
    @autoreleasepool {
        struct timeval tv = {15, 0};
        setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
        int opt = 1;
        setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &opt, sizeof(opt));

        // Read HTTP headers up to \r\n\r\n
        NSMutableData *raw = [NSMutableData data];
        char tmp[4096];
        NSRange hdrEnd = NSMakeRange(NSNotFound, 0);
        NSData *sep = [@"\r\n\r\n" dataUsingEncoding:NSASCIIStringEncoding];

        while (raw.length < 65536) {
            ssize_t r = recv(cfd, tmp, sizeof(tmp), 0);
            if (r <= 0) break;
            [raw appendBytes:tmp length:(size_t)r];
            hdrEnd = [raw rangeOfData:sep options:0 range:NSMakeRange(0, raw.length)];
            if (hdrEnd.location != NSNotFound) break;
        }
        if (hdrEnd.location == NSNotFound) return;

        NSString *hdrStr = [[NSString alloc] initWithBytes:raw.bytes length:hdrEnd.location encoding:NSUTF8StringEncoding];
        NSArray<NSString *> *lines = [hdrStr componentsSeparatedByString:@"\r\n"];
        if (lines.count == 0) return;

        NSArray<NSString *> *reqParts = [lines[0] componentsSeparatedByString:@" "];
        if (reqParts.count < 2) return;
        NSString *method = reqParts[0].uppercaseString;
        NSString *target = reqParts[1];

        if ([method isEqualToString:@"OPTIONS"]) {
            sendResponse(cfd, 204, "No Content", "text/plain", "", 0);
            return;
        }

        size_t contentLen = 0;
        NSString *wsKey = nil;
        NSString *upgradeHdr = nil;
        for (NSUInteger i = 1; i < lines.count; i++) {
            NSRange colon = [lines[i] rangeOfString:@":"];
            if (colon.location == NSNotFound) continue;
            NSString *k = [[lines[i] substringToIndex:colon.location] lowercaseString];
            NSString *v = [[lines[i] substringFromIndex:colon.location + 1] stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceCharacterSet]];
            if ([k isEqualToString:@"content-length"]) {
                contentLen = (size_t)strtoull(v.UTF8String, NULL, 10);
            } else if ([k isEqualToString:@"sec-websocket-key"]) {
                wsKey = v;
            } else if ([k isEqualToString:@"upgrade"]) {
                upgradeHdr = v.lowercaseString;
            }
        }
        if (contentLen > 25 * 1024 * 1024) {
            sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Payload too large"});
            return;
        }

        NSUInteger bodyOffset = hdrEnd.location + 4;
        NSMutableData *body = [NSMutableData dataWithCapacity:contentLen];
        if (raw.length > bodyOffset) {
            [body appendBytes:(const char *)raw.bytes + bodyOffset length:raw.length - bodyOffset];
        }
        while (body.length < contentLen) {
            size_t want = contentLen - body.length;
            if (want > sizeof(tmp)) want = sizeof(tmp);
            ssize_t r = recv(cfd, tmp, want, 0);
            if (r <= 0) break;
            [body appendBytes:tmp length:(size_t)r];
        }

        NSString *path = target;
        NSString *qs = @"";
        NSRange qm = [target rangeOfString:@"?"];
        if (qm.location != NSNotFound) {
            path = [target substringToIndex:qm.location];
            qs = [target substringFromIndex:qm.location + 1];
        }
        NSDictionary<NSString *, NSString *> *query = parseQuery(qs);
        NSString *scriptsDir = tapcore_scripts_dir();
        NSString *shotsDir = [scriptsDir stringByAppendingPathComponent:@"Screenshots"];
        NSFileManager *fm = [NSFileManager defaultManager];

        // ---- 0. Unified WebSocket JPEG screen stream (0% load when disconnected) ----
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/ws/screen"] &&
            [upgradeHdr isEqualToString:@"websocket"]) {
            handleWsScreen(cfd, wsKey, query);
            return;
        }
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/snapshot"]) {
            double scale = query[@"scale"] ? query[@"scale"].doubleValue : 0.35;
            double quality = query[@"quality"] ? query[@"quality"].doubleValue : 0.35;
            NSData *jpeg = tapcore_capture_jpeg(scale, quality, NULL, NULL);
            if (!jpeg) { sendJSON(cfd, 500, @{@"error": @"Snapshot failed"}); return; }
            sendResponse(cfd, 200, "OK", "image/jpeg", jpeg.bytes, jpeg.length);
            return;
        }

        // ---- 1. Script control (used by BAS) ----
        if ([path isEqualToString:@"/control/start_playing"]) {
            NSString *rel = safeRelPath(query[@"path"] ?: @"sv.lua");
            NSDictionary *st = tapcore_runner_status();
            if ([st[@"running"] boolValue] && [st[@"script"] isEqualToString:rel]) {
                sendJSON(cfd, 200, @{@"status": @"success", @"already_running": @YES, @"script": rel});
                return;
            }
            NSString *err = nil;
            if (tapcore_runner_play(rel.UTF8String, &err) == 0) {
                sendJSON(cfd, 200, @{@"status": @"success", @"script": rel});
            } else {
                sendJSON(cfd, 404, @{@"status": @"error", @"error": err ?: @"failed"});
            }
            return;
        }
        if ([path isEqualToString:@"/control/stop_playing"]) {
            tapcore_runner_stop();
            sendJSON(cfd, 200, @{@"status": @"success"});
            return;
        }

        // ---- 2. Web Studio HTML UI & Standalone Companion App Web Pages ----
        if ([method isEqualToString:@"GET"] && ([path isEqualToString:@"/"] || [path isEqualToString:@"/index.html"])) {
            NSString *htmlPath = [@TAPCORE_WEB_DIR stringByAppendingPathComponent:@"index.html"];
            NSData *html = [NSData dataWithContentsOfFile:htmlPath];
            if (html) {
                sendResponse(cfd, 200, "OK", "text/html; charset=utf-8", html.bytes, html.length);
            } else {
                const char *msg = "<h1>TapCore Web UI missing</h1><p>Expected /var/jb/usr/share/tapcore/web/index.html</p>";
                sendResponse(cfd, 404, "Not Found", "text/html; charset=utf-8", msg, strlen(msg));
            }
            return;
        }
        if ([method isEqualToString:@"GET"] && [path hasPrefix:@"/app/"]) {
            NSString *slug = [path substringFromIndex:5];
            while ([slug hasSuffix:@"/"]) slug = [slug substringToIndex:slug.length - 1];
            slug = safeAppSlug(slug);
            if (!slug) { sendJSON(cfd, 400, @{@"error": @"Invalid app name"}); return; }
            NSString *htmlPath = [[@TAPCORE_WEB_DIR stringByAppendingPathComponent:slug] stringByAppendingString:@".html"];
            NSData *html = [NSData dataWithContentsOfFile:htmlPath];
            if (html) {
                sendResponse(cfd, 200, "OK", "text/html; charset=utf-8", html.bytes, html.length);
            } else {
                sendJSON(cfd, 404, @{@"error": @"App web UI not installed", @"app": slug});
            }
            return;
        }

        // ---- 2.5 Generic JSON/Data store for companion apps & standalone Lua scripts ----
        if ([path isEqualToString:@"/api/data"]) {
            NSString *name = safeDataName(query[@"name"]);
            if (!name) { sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Invalid data filename"}); return; }
            NSString *dataDir = @TAPCORE_DATA_DIR;
            [fm createDirectoryAtPath:dataDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *full = [dataDir stringByAppendingPathComponent:name];
            if ([method isEqualToString:@"GET"]) {
                NSData *d = [NSData dataWithContentsOfFile:full];
                if (!d) { sendJSON(cfd, 404, @{@"success": @NO, @"error": @"Not found"}); return; }
                const char *ct = [name.lowercaseString hasSuffix:@".json"] ? "application/json; charset=utf-8" : "text/plain; charset=utf-8";
                sendResponse(cfd, 200, "OK", ct, d.bytes, d.length);
            } else if ([method isEqualToString:@"POST"]) {
                if (body.length > 2 * 1024 * 1024) {
                    sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Data exceeds 2MB limit"});
                    return;
                }
                BOOL ok = [body writeToFile:full atomically:YES];
                sendJSON(cfd, ok ? 200 : 500, @{@"success": @(ok), @"name": name, @"size": @(body.length)});
            } else if ([method isEqualToString:@"DELETE"]) {
                BOOL ok = [fm removeItemAtPath:full error:nil];
                sendJSON(cfd, ok ? 200 : 404, @{@"success": @(ok)});
            } else {
                sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Unsupported method"});
            }
            return;
        }

        // ---- 3. Status & Config ----
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/status"]) {
            NSMutableDictionary *st = [tapcore_runner_status() mutableCopy];
            st[@"ip"] = localWiFiIP();
            st[@"ws_stream"] = @YES;
            st[@"ws_screen_clients"] = @(atomic_load(&g_wsScreenClients));
            st[@"realtime_touch"] = @YES;
            sendJSON(cfd, 200, st);
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/config"]) {
            id obj = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
            if (![obj isKindOfClass:[NSDictionary class]]) {
                sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Invalid JSON"});
                return;
            }
            BOOL ok = tapcore_runner_update_config((NSDictionary *)obj);
            sendJSON(cfd, ok ? 200 : 500, @{@"success": @(ok), @"config": tapcore_runner_get_config()});
            return;
        }

        // ---- 4. Logs ----
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/logs"]) {
            uint64_t since = query[@"since"] ? strtoull(query[@"since"].UTF8String, NULL, 10) : 0;
            sendJSON(cfd, 200, @{@"logs": tapcore_logs_since(since)});
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/logs/clear"]) {
            tapcore_logs_clear();
            sendJSON(cfd, 200, @{@"success": @YES});
            return;
        }

        // ---- 5. Scripts CRUD + Play/Stop ----
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/scripts"]) {
            NSDictionary *st = tapcore_runner_status();
            NSString *activeScript = [st[@"running"] boolValue] ? st[@"script"] : @"";
            NSMutableArray *list = [NSMutableArray array];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:scriptsDir error:nil] ?: @[];
            for (NSString *name in items) {
                if (![name.lowercaseString hasSuffix:@".lua"]) continue;
                NSString *full = [scriptsDir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
                [list addObject:@{
                    @"name": name,
                    @"path": name,
                    @"size": attrs[NSFileSize] ?: @(0),
                    @"mtime": @([(NSDate *)attrs[NSFileModificationDate] timeIntervalSince1970]),
                    @"running": @([activeScript isEqualToString:name])
                }];
            }
            [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
            }];
            sendJSON(cfd, 200, @{@"scripts": list, @"dir": scriptsDir});
            return;
        }
        if ([path isEqualToString:@"/api/script"]) {
            NSString *rel = safeRelPath(query[@"path"]);
            if (!rel) { sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Invalid path"}); return; }
            NSString *full = [scriptsDir stringByAppendingPathComponent:rel];
            if ([method isEqualToString:@"GET"]) {
                NSData *d = [NSData dataWithContentsOfFile:full];
                if (!d) { sendJSON(cfd, 404, @{@"success": @NO, @"error": @"Not found"}); return; }
                sendResponse(cfd, 200, "OK", "text/plain; charset=utf-8", d.bytes, d.length);
            } else if ([method isEqualToString:@"POST"]) {
                [fm createDirectoryAtPath:[full stringByDeletingLastPathComponent]
              withIntermediateDirectories:YES attributes:nil error:nil];
                BOOL ok = [body writeToFile:full atomically:YES];
                if (ok) tapcore_log("FILE", "Saved script %s (%lu bytes)", rel.UTF8String, (unsigned long)body.length);
                sendJSON(cfd, ok ? 200 : 500, @{@"success": @(ok), @"path": rel});
            } else if ([method isEqualToString:@"DELETE"]) {
                BOOL ok = [fm removeItemAtPath:full error:nil];
                if (ok) tapcore_log("FILE", "Deleted script %s", rel.UTF8String);
                sendJSON(cfd, ok ? 200 : 404, @{@"success": @(ok)});
            }
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/run"]) {
            NSString *rel = safeRelPath(query[@"path"]);
            if (!rel) { sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Missing path"}); return; }
            NSString *err = nil;
            int rc = tapcore_runner_play(rel.UTF8String, &err);
            sendJSON(cfd, rc == 0 ? 200 : 400, @{@"success": @(rc == 0), @"script": rel, @"error": err ?: @""});
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/stop"]) {
            tapcore_runner_stop();
            sendJSON(cfd, 200, @{@"success": @YES});
            return;
        }

        // ---- 6. Screenshots, Capture, Crop ----
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/screenshots"]) {
            [fm createDirectoryAtPath:shotsDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSMutableArray *list = [NSMutableArray array];
            NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:shotsDir error:nil] ?: @[];
            for (NSString *name in items) {
                NSString *low = name.lowercaseString;
                if (!([low hasSuffix:@".png"] || [low hasSuffix:@".jpg"] || [low hasSuffix:@".jpeg"])) continue;
                NSString *full = [shotsDir stringByAppendingPathComponent:name];
                NSDictionary *attrs = [fm attributesOfItemAtPath:full error:nil];
                [list addObject:@{
                    @"name": name,
                    @"size": attrs[NSFileSize] ?: @(0),
                    @"mtime": @([(NSDate *)attrs[NSFileModificationDate] timeIntervalSince1970])
                }];
            }
            [list sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
                return [b[@"mtime"] compare:a[@"mtime"]];
            }];
            sendJSON(cfd, 200, @{@"screenshots": list});
            return;
        }
        if ([path isEqualToString:@"/api/screenshot/file"]) {
            NSString *name = safeRelPath(query[@"name"]);
            if (!name) { sendJSON(cfd, 400, @{@"error": @"Invalid name"}); return; }
            NSString *full = [shotsDir stringByAppendingPathComponent:name];
            if ([method isEqualToString:@"GET"]) {
                NSData *d = [NSData dataWithContentsOfFile:full];
                if (!d) { sendJSON(cfd, 404, @{@"error": @"Not found"}); return; }
                const char *ct = [name.lowercaseString hasSuffix:@".png"] ? "image/png" : "image/jpeg";
                sendResponse(cfd, 200, "OK", ct, d.bytes, d.length);
            } else if ([method isEqualToString:@"DELETE"]) {
                BOOL ok = [fm removeItemAtPath:full error:nil];
                sendJSON(cfd, ok ? 200 : 404, @{@"success": @(ok)});
            }
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/screenshot/upload"]) {
            NSString *name = safeRelPath(query[@"name"]);
            if (!name) { sendJSON(cfd, 400, @{@"error": @"Invalid name"}); return; }
            [fm createDirectoryAtPath:shotsDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *full = [shotsDir stringByAppendingPathComponent:name];
            BOOL ok = [body writeToFile:full atomically:YES];
            sendJSON(cfd, ok ? 200 : 500, @{@"success": @(ok), @"name": name});
            return;
        }
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/capture"]) {
            double delay = query[@"delay"] ? query[@"delay"].doubleValue : 0;
            if (delay > 0 && delay <= 15) usleep((useconds_t)(delay * 1e6));
            int w = 0, h = 0;
            NSData *png = tapcore_capture_png(&w, &h);
            if (!png) { sendJSON(cfd, 500, @{@"error": @"Capture failed"}); return; }
            NSString *saveName = safeRelPath(query[@"save"]);
            if (saveName) {
                [fm createDirectoryAtPath:shotsDir withIntermediateDirectories:YES attributes:nil error:nil];
                NSString *full = [shotsDir stringByAppendingPathComponent:saveName];
                [png writeToFile:full atomically:YES];
                tapcore_log("IMG", "Saved capture %s (%dx%d)", saveName.UTF8String, w, h);
                if ([query[@"json"] isEqualToString:@"1"]) {
                    sendJSON(cfd, 200, @{@"success": @YES, @"name": saveName, @"width": @(w), @"height": @(h)});
                    return;
                }
            }
            sendResponse(cfd, 200, "OK", "image/png", png.bytes, png.length);
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/crop"]) {
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
            if (![j isKindOfClass:[NSDictionary class]]) {
                sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Invalid JSON"});
                return;
            }
            NSString *srcName = j[@"source"];
            NSString *saveName = safeRelPath(j[@"save"]);
            int x = [j[@"x"] intValue], y = [j[@"y"] intValue];
            int w = [j[@"width"] intValue], h = [j[@"height"] intValue];
            if (!saveName || w <= 0 || h <= 0) {
                sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Require save name and positive width/height"});
                return;
            }
            NSData *srcPng = nil;
            if (!srcName || [srcName isEqualToString:@"live"] || srcName.length == 0) {
                srcPng = tapcore_capture_png(NULL, NULL);
            } else {
                NSString *cleanSrc = safeRelPath(srcName);
                if (cleanSrc) {
                    srcPng = [NSData dataWithContentsOfFile:[shotsDir stringByAppendingPathComponent:cleanSrc]];
                }
            }
            NSData *cropped = tapcore_crop_png_data(srcPng, x, y, w, h);
            if (!cropped) {
                sendJSON(cfd, 500, @{@"success": @NO, @"error": @"Crop failed"});
                return;
            }
            [fm createDirectoryAtPath:shotsDir withIntermediateDirectories:YES attributes:nil error:nil];
            NSString *dstPath = [shotsDir stringByAppendingPathComponent:saveName];
            BOOL ok = [cropped writeToFile:dstPath atomically:YES];
            if (ok) tapcore_log("IMG", "Cropped %s (%dx%d at %d,%d)", saveName.UTF8String, w, h, x, y);
            sendJSON(cfd, ok ? 200 : 500, @{
                @"success": @(ok),
                @"name": saveName,
                @"image_path": [NSString stringWithFormat:@"Screenshots/%@", saveName],
                @"width": @(w),
                @"height": @(h)
            });
            return;
        }

        // ---- 7. Vision OCR & Direct Live Test ----
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/ocr"]) {
            NSDictionary *j = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : @{};
            NSDictionary *res = tapcore_ocr_dict([j isKindOfClass:[NSDictionary class]] ? j : @{});
            sendJSON(cfd, res[@"error"] ? 500 : 200, res);
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/test"]) {
            NSDictionary *j = [NSJSONSerialization JSONObjectWithData:body options:0 error:nil];
            NSString *op = [j isKindOfClass:[NSDictionary class]] ? j[@"op"] : nil;
            NSString *opLow = op.lowercaseString;
            if ([opLow isEqualToString:@"tap"]) {
                tapcore_exec_tap([j[@"x"] doubleValue], [j[@"y"] doubleValue]);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"hold"] || [opLow isEqualToString:@"longpress"]) {
                int dur = j[@"duration"] ? [j[@"duration"] intValue] : 550;
                tapcore_exec_hold([j[@"x"] doubleValue], [j[@"y"] doubleValue], dur);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"touchdown"] || [opLow isEqualToString:@"down"]) {
                uint32_t finger = j[@"finger"] ? (uint32_t)[j[@"finger"] intValue] : 1;
                tapcore_exec_touch_phase(finger, [j[@"x"] doubleValue], [j[@"y"] doubleValue], 0);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"touchmove"] || [opLow isEqualToString:@"move"]) {
                uint32_t finger = j[@"finger"] ? (uint32_t)[j[@"finger"] intValue] : 1;
                tapcore_exec_touch_phase(finger, [j[@"x"] doubleValue], [j[@"y"] doubleValue], 1);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"touchup"] || [opLow isEqualToString:@"up"]) {
                uint32_t finger = j[@"finger"] ? (uint32_t)[j[@"finger"] intValue] : 1;
                tapcore_exec_touch_phase(finger, [j[@"x"] doubleValue], [j[@"y"] doubleValue], 2);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"swipe"]) {
                int steps = [j[@"steps"] intValue];
                if (steps <= 0 && j[@"duration"]) {
                    int dur = [j[@"duration"] intValue];
                    steps = dur / 12;
                    if (steps < 4) steps = 4;
                    if (steps > 80) steps = 80;
                }
                if (steps < 2) steps = 16;
                tapcore_exec_swipe([j[@"x1"] doubleValue], [j[@"y1"] doubleValue],
                                 [j[@"x2"] doubleValue], [j[@"y2"] doubleValue],
                                 steps);
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([opLow isEqualToString:@"home"]) {
                tapcore_exec_home();
                sendJSON(cfd, 200, @{@"success": @YES});
            } else if ([op isEqualToString:@"text"] || [op isEqualToString:@"copy"] || [op isEqualToString:@"setdate"]) {
                NSString *t = [j[@"data"] isKindOfClass:[NSString class]] ? j[@"data"] : @"";
                const char *u = t.UTF8String;
                char how[200];
                BOOL ok;
                if ([op isEqualToString:@"copy"]) ok = tapcore_copy_text(u, strlen(u), how, sizeof(how));
                else if ([op isEqualToString:@"setdate"]) ok = tapcore_set_date(u, strlen(u), how, sizeof(how));
                else ok = tapcore_exec_text(u, strlen(u), how, sizeof(how));
                sendJSON(cfd, ok ? 200 : 409, @{@"success": @(ok), @"via": @(how)});
            } else if ([op isEqualToString:@"color"]) {
                int x = [j[@"x"] intValue], y = [j[@"y"] intValue];
                uint32_t rgb = tapcore_read_pixel(x, y);
                sendJSON(cfd, 200, @{
                    @"success": @YES,
                    @"color": @(rgb),
                    @"hex": [NSString stringWithFormat:@"0x%06X", rgb]
                });
            } else {
                sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Unknown op"});
            }
            return;
        }

        // ---- 8. System Tools (uicache, respring, restart_daemon) ----
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/system"]) {
            NSDictionary *j = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : @{};
            NSString *op = [j isKindOfClass:[NSDictionary class]] ? j[@"op"] : nil;
            if ([op isEqualToString:@"uicache"]) {
                tapcore_log("SYS", "Running uicache -a ...");
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    pid_t pid = fork();
                    if (pid == 0) {
                        setenv("PATH", "/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin", 1);
                        const char *bin = (access("/var/jb/usr/bin/uicache", X_OK) == 0)
                            ? "/var/jb/usr/bin/uicache" : "/usr/bin/uicache";
                        execl(bin, "uicache", "-a", (char *)NULL);
                        _exit(127);
                    } else if (pid > 0) {
                        int st = 0;
                        waitpid(pid, &st, 0);
                        tapcore_log("SYS", "uicache -a finished (exit=%d)", WIFEXITED(st) ? WEXITSTATUS(st) : -1);
                    }
                });
                sendJSON(cfd, 200, @{@"success": @YES, @"op": @"uicache", @"message": @"uicache -a started"});
                return;
            }
            if ([op isEqualToString:@"respring"]) {
                tapcore_log("SYS", "Respring requested...");
                tapcore_hid_invalidate();
                sendJSON(cfd, 200, @{@"success": @YES, @"op": @"respring", @"message": @"Respringing SpringBoard"});
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    usleep(250000);
                    pid_t pid = fork();
                    if (pid == 0) {
                        setenv("PATH", "/var/jb/usr/bin:/var/jb/bin:/usr/bin:/bin:/usr/sbin:/sbin", 1);
                        if (access("/var/jb/usr/bin/sbreload", X_OK) == 0) {
                            execl("/var/jb/usr/bin/sbreload", "sbreload", (char *)NULL);
                        }
                        const char *ka = (access("/var/jb/usr/bin/killall", X_OK) == 0)
                            ? "/var/jb/usr/bin/killall" : "/usr/bin/killall";
                        execl(ka, "killall", "-9", "SpringBoard", (char *)NULL);
                        _exit(127);
                    }
                });
                return;
            }
            if ([op isEqualToString:@"restart_daemon"]) {
                tapcore_log("SYS", "Restarting tapcore daemon...");
                sendJSON(cfd, 200, @{@"success": @YES, @"op": @"restart_daemon", @"message": @"Restarting daemon"});
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    usleep(300000);
                    _exit(0); // launchd KeepAlive automatically respawns tapcore cleanly
                });
                return;
            }
            sendJSON(cfd, 400, @{@"success": @NO, @"error": @"Unknown system op (use uicache, respring, restart_daemon)"});
            return;
        }

        // ---- 9. Touch Recorder ----
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/record/start"]) {
            int rc = tapcore_recorder_start();
            sendJSON(cfd, rc == 0 ? 200 : 500, @{@"success": @(rc == 0), @"recording": @(rc == 0)});
            return;
        }
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/record/stop"]) {
            NSString *lua = tapcore_recorder_stop();
            NSString *saveAs = safeRelPath(query[@"save"]);
            if (saveAs) {
                NSString *full = [scriptsDir stringByAppendingPathComponent:saveAs];
                [lua writeToFile:full atomically:YES encoding:NSUTF8StringEncoding error:nil];
                tapcore_log("REC", "Saved recording to %s", saveAs.UTF8String);
            }
            sendJSON(cfd, 200, @{
                @"success": @YES,
                @"recording": @NO,
                @"events": @(tapcore_recorder_event_count()),
                @"lua": lua ?: @"",
                @"saved": saveAs ?: @""
            });
            return;
        }
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/record/status"]) {
            sendJSON(cfd, 200, @{
                @"recording": @(tapcore_recorder_is_active()),
                @"events": @(tapcore_recorder_event_count()),
                @"lua": tapcore_recorder_current_lua() ?: @""
            });
            return;
        }

        // ---- 10. Crane Backup + Panel Upload Pipeline ----
        if ([method isEqualToString:@"POST"] && [path isEqualToString:@"/api/backup_upload"]) {
            id parsed = body.length ? [NSJSONSerialization JSONObjectWithData:body options:0 error:nil] : nil;
            if (![parsed isKindOfClass:[NSDictionary class]]) {
                sendJSON(cfd, 400, @{@"ok": @NO, @"error": @"JSON body required"});
                return;
            }
            NSDictionary *params = (NSDictionary *)parsed;
            BOOL isAsync = [params[@"async"] boolValue]
                || [query[@"async"] isEqualToString:@"1"]
                || [[query[@"async"] lowercaseString] isEqualToString:@"true"];
            NSDictionary *res = tapcore_backup_upload_start(params, !isAsync);
            int code = (!isAsync && ![res[@"ok"] boolValue] && !res[@"job_id"]) ? 400 : 200;
            sendJSON(cfd, code, res);
            return;
        }
        if ([method isEqualToString:@"GET"] && [path isEqualToString:@"/api/backup_upload/status"]) {
            NSDictionary *res = tapcore_backup_upload_status(query[@"job_id"]);
            int code = [res[@"state"] isEqualToString:@"not_found"] ? 404 : 200;
            sendJSON(cfd, code, res);
            return;
        }

        sendJSON(cfd, 404, @{@"error": @"Not found", @"path": path});
    }
}

static void *clientThreadEntry(void *arg) {
    int cfd = (int)(intptr_t)arg;
    pthread_set_qos_class_self_np(QOS_CLASS_USER_INITIATED, 0);
    handleWebClient(cfd);
    close(cfd);
    return NULL;
}

static void *webServerAcceptLoop(void *arg) {
    int srv = (int)(intptr_t)arg;
    for (;;) {
        int cfd = accept(srv, NULL, NULL);
        if (cfd < 0) {
            if (errno == EINTR) continue;
            usleep(20000);
            continue;
        }
        pthread_t th;
        if (pthread_create(&th, NULL, clientThreadEntry, (void *)(intptr_t)cfd) == 0) {
            pthread_detach(th);
        } else {
            close(cfd);
        }
    }
    return NULL;
}

static void startAcceptThread(int fd) {
    pthread_t th;
    if (pthread_create(&th, NULL, webServerAcceptLoop, (void *)(intptr_t)fd) == 0) {
        pthread_detach(th);
    } else {
        close(fd);
    }
}

// Listening socket on addr:port (network byte order address), or -1.
static int bindAddress(in_addr_t addrNet, int port) {
    int fd = socket(AF_INET, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    int opt = 1;
    setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &opt, sizeof(opt));
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &opt, sizeof(opt));

    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_port = htons((uint16_t)port);
    addr.sin_addr.s_addr = addrNet;

    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(fd, 64) != 0) {
        close(fd);
        return -1;
    }
    return fd;
}

static void announcePort(const char *how) {
    if (g_activeWebPort == TAPCORE_WEB_PORT) return;
    g_activeWebPort = TAPCORE_WEB_PORT;
    FILE *fp = fopen(TAPCORE_PORT_FILE, "w");      // read by TapCore.app
    if (fp) {
        fprintf(fp, "%d\n", TAPCORE_WEB_PORT);
        fclose(fp);
    }
    tapcore_log("WEB", "TapCore Web Server listening on http://%s:%d (%s)",
                localWiFiIP().UTF8String, TAPCORE_WEB_PORT, how);
}

// Serves TAPCORE_WEB_PORT (8080). Normally one socket on all addresses. If another server
// already holds 0.0.0.0:8080, binds every local IPv4 address individually instead: the kernel
// hands a connection to the most specific binding, so requests to the iPhone's IP (and to
// 127.0.0.1 from TapCore.app) reach TapCore. Addresses are re-scanned every 3 s so a new
// Wi-Fi IP is picked up after a reconnect.
static void *webServerStartLoop(void *arg) {
    (void)arg;
    int fd = bindAddress(htonl(INADDR_ANY), TAPCORE_WEB_PORT);
    if (fd >= 0) {
        announcePort("all addresses");
        webServerAcceptLoop((void *)(intptr_t)fd);
        return NULL;
    }
    tapcore_log("WEB", "0.0.0.0:%d is held by another server; binding each local address instead",
                TAPCORE_WEB_PORT);

    NSMutableSet<NSNumber *> *bound = [NSMutableSet set];
    BOOL warned = NO;
    for (;;) {
        @autoreleasepool {
            struct ifaddrs *ifaddr = NULL;
            if (getifaddrs(&ifaddr) == 0) {
                for (struct ifaddrs *ifa = ifaddr; ifa; ifa = ifa->ifa_next) {
                    if (!ifa->ifa_addr || ifa->ifa_addr->sa_family != AF_INET) continue;
                    in_addr_t a = ((struct sockaddr_in *)ifa->ifa_addr)->sin_addr.s_addr;
                    NSNumber *key = @(a);
                    if ([bound containsObject:key]) continue;
                    int afd = bindAddress(a, TAPCORE_WEB_PORT);
                    if (afd < 0) continue;
                    [bound addObject:key];
                    startAcceptThread(afd);
                    char ip[INET_ADDRSTRLEN] = {0};
                    inet_ntop(AF_INET, &((struct sockaddr_in *)ifa->ifa_addr)->sin_addr, ip, sizeof(ip));
                    tapcore_log("WEB", "Listening on %s:%d (%s)", ip, TAPCORE_WEB_PORT, ifa->ifa_name);
                }
                freeifaddrs(ifaddr);
            }
            if (bound.count > 0) {
                announcePort("per-address, port shared");
            } else if (!warned) {
                tapcore_log("ERR", "Port %d is not available on any address; retrying", TAPCORE_WEB_PORT);
                warned = YES;
            }
        }
        sleep(3);
    }
    return NULL;
}

void tapcore_web_start(void) {
    pthread_t th;
    pthread_create(&th, NULL, webServerStartLoop, NULL);
    pthread_detach(th);
}
