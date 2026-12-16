#if defined(__clang__) || defined(__GNUC__)
/* SQLite has unused callback parameters and intentional R-tree switch
 * fallthroughs. Keep the exceptions inside the pristine amalgamation. */
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"
#if defined(__clang__) || __GNUC__ >= 7
#pragma GCC diagnostic ignored "-Wimplicit-fallthrough"
#endif
#endif
#include "sqlite3.c"
#if defined(__clang__) || defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
#ifdef SWARM_GUARD_TEST
#if !SQLITE_OS_UNIX || OS_VXWORKS
#error Guard feasibility requires the pinned POSIX Unix VFS
#endif
#include "swarm_guard_vfs.c"
#endif

#if SQLITE_OS_UNIX && !OS_VXWORKS
#include "swarm_lease_vfs.c"
#include "swarm_binding_vfs.c"
#endif
