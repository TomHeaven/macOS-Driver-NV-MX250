/* nvmtl_log.h — compile-time/runtime layered plugin logging.
 *
 * DEBUG build (no NVMTL_RELEASE): every NVLOG/NVLOG_PERIODIC/NVLOG_ERROR calls the
 * full nvlog implementation (file + syslog) as before.
 *
 * RELEASE build (NVMTL_RELEASE=1): hot/success/diagnostic NVLOG and NVLOG_PERIODIC
 * call sites are guarded by one cached, predictable-false global
 * (g_nvmtl_log_runtime); the formatter, mutex/dedup table, failure-word scanner and
 * file writer are never entered unless the process explicitly set
 * NVMTL_PROCESS_ENV=1 (the existing diagnostic opt-in used by tests and wrappers).
 * NVLOG_ERROR stays active in normal release builds and writes syslog(LOG_ERR)
 * directly without the failure-word scan.
 */
#ifndef NVMTL_LOG_H
#define NVMTL_LOG_H
#include <stdarg.h>

/* No printf format attribute: some existing ObjC log strings use %@. */
void nvlog(const char *fmt, ...);
void nvlog_every(const char *fmt, ...);
void nvlog_error(const char *fmt, ...);

#if defined(NVMTL_RELEASE) && NVMTL_RELEASE
extern int g_nvmtl_log_runtime;   /* 1 only for NVMTL_PROCESS_ENV=1; initialized at plugin load */
#define NVLOG(...)          do { if (__builtin_expect(g_nvmtl_log_runtime > 0, 0)) nvlog(__VA_ARGS__); } while (0)
#define NVLOG_PERIODIC(...) do { if (__builtin_expect(g_nvmtl_log_runtime > 0, 0)) nvlog_every(__VA_ARGS__); } while (0)
#else
#define NVLOG(...)          nvlog(__VA_ARGS__)
#define NVLOG_PERIODIC(...) nvlog_every(__VA_ARGS__)
#endif
#define NVLOG_ERROR(...)    nvlog_error(__VA_ARGS__)
#endif
