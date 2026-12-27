#include <stddef.h>

/* Platform stub: no desktop theme probe on this target; keep the dark theme. */
int hopalong_system_is_dark(void) { return 1; }

/* Platform stub: no Dock icon on this target. */
int hopalong_set_app_icon(const unsigned char *data, size_t len) { (void)data; (void)len; return 0; }
