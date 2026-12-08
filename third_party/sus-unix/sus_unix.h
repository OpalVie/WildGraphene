/* SPDX-License-Identifier: GPL-2.0 */
/*
 * sus_unix.h - WildGraphene in-tree compatibility shim that lets the STOCK
 * ymuuuu/adb-hide-susfs module drive the built-in SUSFS, with no change to
 * that module.
 *
 * The module manages three control files. This shim provides them, backed by
 * the built-in SUSFS, and adds the one hook the built-in SUSFS lacks: hiding a
 * specific abstract AF_UNIX listener (@jdwp-control) from a hidden app's
 * connect().
 *
 *   /proc/susfs_unix   add/del/clear abstract names; the connect() hook
 *   /proc/susfs_path    add/del real paths (reuses built-in AS_FLAGS_SUS_PATH)
 *   /proc/susfs_kstat   presence node the module's gate checks ([ -e ])
 *
 * All three gate read/write to root only (open() returns -ENOENT otherwise),
 * matching the fork. The nodes themselves remain visible by name in /proc;
 * that is an accepted trade here because the acceptance test (Duck Detector's
 * ADB Runtime card) does not probe for susfs node names.
 *
 * Approach credit: ymuuuu/susfs4ksu-for-lkm (feat/sus-unix-abstract) and
 * simonpunk/susfs4ksu. Independently reimplemented in-tree for a locked,
 * module-signed, CFI/RANDSTRUCT GrapheneOS kernel.
 */
#ifndef _LINUX_SUS_UNIX_H
#define _LINUX_SUS_UNIX_H

#include <linux/types.h>

/* Abstract name = sun_path without its leading NUL (UNIX_PATH_MAX - 1). */
#define SUS_UNIX_NAME_MAX 107
#define SUS_UNIX_MAX 16

#ifdef CONFIG_SUSFS_SUS_UNIX
/* Called from the net/unix connect path. True => answer -ECONNREFUSED. */
bool susfs_sus_unix_name_hidden(const char *name, int len);
#else
static inline bool susfs_sus_unix_name_hidden(const char *name, int len) { return false; }
#endif

#endif /* _LINUX_SUS_UNIX_H */
