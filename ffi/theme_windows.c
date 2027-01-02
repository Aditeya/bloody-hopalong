#include <stddef.h>

/* Platform stub: no desktop theme probe on this target; keep the dark theme. */
int hopalong_system_is_dark(void) { return 1; }

/* Platform stub: no Dock icon on this target. */
int hopalong_set_app_icon(const unsigned char *data, size_t len) { (void)data; (void)len; return 0; }

/* Platform stub: no application menu on this target. */
int hopalong_set_app_name(const unsigned char *data, size_t len) { (void)data; (void)len; return 0; }

/* Platform stub: event-loop frame timer is macOS-only. */
#include <stdint.h>
int hopalong_live_watch(uint64_t box_id, int active) { (void)box_id; (void)active; return 0; }

/* Platform stub: no standard-window size query on this target. */
int64_t hopalong_content_size(void) { return 0; }
