#import <Foundation/Foundation.h>
#import <Photos/Photos.h>
#include <arpa/inet.h>
#include <netinet/in.h>
#include <signal.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static NSString *HandleClearAlbum(void) {
    PHFetchResult<PHAsset *> *assets = [PHAsset fetchAssetsWithOptions:nil];
    NSUInteger count = assets.count;
    if (count == 0) {
        return @"OK 0\n";
    }
    NSError *err = nil;
    BOOL ok = [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
        [PHAssetChangeRequest deleteAssets:assets];
    } error:&err];
    if (ok) {
        return [NSString stringWithFormat:@"OK %lu\n", (unsigned long)count];
    }
    NSString *msg = err.localizedDescription ?: @"delete failed";
    msg = [[msg stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
           stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return [NSString stringWithFormat:@"ERR %@\n", msg];
}

static NSString *HandleSavePhoto(NSString *path) {
    if (path.length == 0 || ![[NSFileManager defaultManager] fileExistsAtPath:path]) {
        return @"ERR file not found\n";
    }
    NSURL *url = [NSURL fileURLWithPath:path];
    NSError *err = nil;
    BOOL ok = [[PHPhotoLibrary sharedPhotoLibrary] performChangesAndWait:^{
        [PHAssetChangeRequest creationRequestForAssetFromImageAtFileURL:url];
    } error:&err];
    if (ok) {
        return @"OK 1\n";
    }
    NSString *msg = err.localizedDescription ?: @"save failed";
    msg = [[msg stringByReplacingOccurrencesOfString:@"\n" withString:@" "]
           stringByReplacingOccurrencesOfString:@"\r" withString:@" "];
    return [NSString stringWithFormat:@"ERR %@\n", msg];
}

static void HandleClient(int cfd) {
    int nosig = 1;
    setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &nosig, sizeof(nosig));

    struct timeval tv;
    tv.tv_sec = 10;
    tv.tv_usec = 0;
    setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(cfd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));

    char buf[2048];
    ssize_t total = 0;
    BOOL isHttp = NO;
    while (total < (ssize_t)sizeof(buf) - 1) {
        ssize_t n = recv(cfd, buf + total, sizeof(buf) - 1 - total, 0);
        if (n <= 0) break;
        total += n;
        buf[total] = '\0';
        if (total >= 4 && (strncmp(buf, "GET ", 4) == 0 || strncmp(buf, "POST ", 5) == 0)) {
            isHttp = YES;
            if (strstr(buf, "\r\n\r\n") != NULL || strstr(buf, "\n\n") != NULL) break;
        } else if (memchr(buf, '\n', total) != NULL) {
            break;
        }
    }
    buf[total] = '\0';

    NSString *reply = @"ERR empty\n";
    BOOL success = NO;
    @autoreleasepool {
        NSString *raw = [NSString stringWithUTF8String:buf] ?: @"";
        NSString *firstLine = [[raw componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]].firstObject
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] ?: @"";

        NSString *cmd = firstLine;
        if (isHttp) {
            NSArray<NSString *> *parts = [firstLine componentsSeparatedByString:@" "];
            NSString *target = parts.count >= 2 ? parts[1] : @"";
            if ([target isEqualToString:@"/ping"]) {
                cmd = @"PING";
            } else if ([target isEqualToString:@"/clear"]) {
                cmd = @"CLEAR";
            } else if ([target hasPrefix:@"/save?path="]) {
                NSString *enc = [target substringFromIndex:11];
                cmd = [@"SAVE " stringByAppendingString:(enc.stringByRemovingPercentEncoding ?: enc)];
            } else {
                cmd = @"UNKNOWN";
            }
        }

        if ([cmd isEqualToString:@"PING"]) {
            reply = @"OK PONG\n";
            success = YES;
        } else if ([cmd isEqualToString:@"CLEAR"]) {
            reply = HandleClearAlbum();
            success = [reply hasPrefix:@"OK"];
        } else if ([cmd hasPrefix:@"SAVE "]) {
            NSString *path = [cmd substringFromIndex:5];
            reply = HandleSavePhoto(path);
            success = [reply hasPrefix:@"OK"];
        } else if (cmd.length > 0) {
            reply = @"ERR unknown command\n";
        }
    }

    NSString *finalOut = reply;
    if (isHttp) {
        NSUInteger bodyLen = [reply lengthOfBytesUsingEncoding:NSUTF8StringEncoding];
        finalOut = [NSString stringWithFormat:
            @"HTTP/1.1 %@\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: %lu\r\nConnection: close\r\n\r\n%@",
            success ? @"200 OK" : @"500 Internal Server Error",
            (unsigned long)bodyLen,
            reply];
    }

    const char *out = [finalOut UTF8String];
    if (out) {
        size_t len = strlen(out);
        size_t sent = 0;
        while (sent < len) {
            ssize_t n = send(cfd, out + sent, len - sent, 0);
            if (n <= 0) break;
            sent += (size_t)n;
        }
    }
    close(cfd);
}

static void StartServer(void) {
    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        signal(SIGPIPE, SIG_IGN);
        int sfd = socket(AF_INET, SOCK_STREAM, 0);
        if (sfd < 0) return;

        int yes = 1;
        setsockopt(sfd, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));

        struct sockaddr_in addr;
        memset(&addr, 0, sizeof(addr));
        addr.sin_family = AF_INET;
        addr.sin_port = htons(38429);
        addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);

        if (bind(sfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(sfd, 16) != 0) {
            close(sfd);
            return;
        }

        for (;;) {
            int cfd = accept(sfd, NULL, NULL);
            if (cfd < 0) {
                usleep(50000);
                continue;
            }
            dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
                HandleClient(cfd);
            });
        }
    });
}

__attribute__((constructor))
static void TapCorePhotoFixInit(void) {
    @autoreleasepool {
        NSString *bid = [[NSBundle mainBundle] bundleIdentifier];
        if (![bid isEqualToString:@"com.apple.springboard"]) {
            return;
        }
        StartServer();
    }
}
