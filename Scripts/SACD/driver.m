// SPDX-License-Identifier: GPL-2.0-or-later
// Narrow, local-only frontend to the upstream Scarlet Book reader and DSF writer.
#import <Foundation/Foundation.h>
#include <sys/stat.h>
#include <wchar.h>
#include "logging.h"
#include "scarletbook_read.h"
#include "scarletbook_output.h"

static NSString *text(const char *s) {
    return s && *s ? [NSString stringWithUTF8String:s] : nil;
}

static int diagnostic(FILE *stream, const wchar_t *format, ...) {
    // Upstream also reports worker/decoder failures through this callback rather
    // than propagating a failed join. Never publish a partial decode.
    if (stream == stderr || wcsstr(format, L"Error") || wcsstr(format, L"ERROR") ||
        wcsstr(format, L"Warning: Number of processed audioframes"))
        _exit(4);
    return 0;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        BOOL list = argc == 2 && !strcmp(argv[1], "list");
        if (!list && !(argc == 4 && !strcmp(argv[1], "extract"))) return 2;
        struct stat st;
        if (fstat(STDIN_FILENO, &st) || !S_ISREG(st.st_mode)) return 2;
        unsetenv("LOG_FILE");
        unsetenv("LOG_MODULES");
        init_logging(0);
        sacd_reader_t *reader = sacd_open("/dev/fd/0");
        if (!reader) return 3;
        scarletbook_handle_t *sb = scarletbook_open(reader);
        if (!sb) return 3;
        NSMutableArray *tracks = [NSMutableArray array];
        for (int a = 0; a < 2; ++a) {
            NSString *name = a ? @"multichannel" : @"stereo";
            int idx = a ? sb->mulch_area_idx : sb->twoch_area_idx;
            if (idx < 0 || idx >= 4) continue;
            scarletbook_area_t *area = &sb->area[idx];
            if (!area->area_toc || !area->area_tracklist_time || !area->area_tracklist_offset)
                return 3;
            for (int i = 0; i < area->area_toc->track_count; ++i) {
                if (!list) {
                    if (strcmp(argv[2], name.UTF8String) ||
                        strcmp(argv[3], @(i + 1).stringValue.UTF8String)) continue;
                    sb->audio_frame_trimming = 1;
                    sb->dsf_nopad = sb->concatenate = sb->id3_tag_mode = 0;
                    scarletbook_output_t *out = scarletbook_output_create(sb, NULL, NULL, diagnostic);
                    if (!out || scarletbook_output_enqueue_track(out, idx, i, "track.dsf", "dsf", 1) ||
                        scarletbook_output_start(out)) return 4;
                    return scarletbook_output_destroy(out) != 0;
                }
                area_track_text_t *t = &area->area_track_text[i];
                area_tracklist_time_t d = area->area_tracklist_time->duration[i];
                [tracks addObject:@{
                    @"number": @(i + 1), @"area": name,
                    @"title": text(t->track_type_title) ?: [NSString stringWithFormat:@"Track %d", i + 1],
                    @"artist": text(t->track_type_performer) ?: text(sb->master_text.album_artist)
                               ?: text(sb->master_text.disc_artist) ?: @"",
                    @"album": text(sb->master_text.album_title) ?: text(sb->master_text.disc_title) ?: @"",
                    @"duration": @(d.minutes * 60 + d.seconds + d.frames / 75.0)
                }];
            }
        }
        if (!list || !tracks.count) return 3;
        NSData *json = [NSJSONSerialization dataWithJSONObject:tracks options:0 error:nil];
        return !(json && [json writeToFile:@"catalog.json" atomically:YES]);
    }
}
