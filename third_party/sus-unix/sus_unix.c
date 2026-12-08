// SPDX-License-Identifier: GPL-2.0
/*
 * sus_unix.c - WildGraphene compatibility shim for the stock adb-hide-susfs
 * module on a built-in-SUSFS kernel. See sus_unix.h for the design and credit.
 *
 * Draft for CI: this compiles and is loaded as built-in code; the read-back
 * text below is a contract with the stock module's utils.sh (the exact strings
 * it greps) and must be confirmed on device.
 */
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/init.h>
#include <linux/errno.h>
#include <linux/atomic.h>
#include <linux/spinlock.h>
#include <linux/string.h>
#include <linux/uaccess.h>
#include <linux/proc_fs.h>
#include <linux/seq_file.h>
#include <linux/cred.h>
#include <linux/namei.h>
#include <linux/fs.h>
#include <linux/pagemap.h>
#include <linux/susfs_def.h>		/* AS_FLAGS_SUS_PATH */
#include "sus_unix.h"

/* Only root may read or write the control nodes; everyone else sees ENOENT on
 * open(), exactly as the fork does. (The node name stays visible in /proc.) */
static inline bool sus_ctrl_visible(void)
{
	return current_uid().val == 0;
}

/* ---------------- abstract unix name list (/proc/susfs_unix) -------------- */

struct sus_unix_name {
	int len;
	char name[SUS_UNIX_NAME_MAX];
};

static struct sus_unix_name sus_unix_names[SUS_UNIX_MAX];
static int sus_unix_count;
static DEFINE_SPINLOCK(sus_unix_lock);
static atomic_t sus_unix_checked = ATOMIC_INIT(0);
static atomic_t sus_unix_hidden = ATOMIC_INIT(0);

bool susfs_sus_unix_name_hidden(const char *name, int len)
{
	bool hidden = false;
	int i;

	if (!READ_ONCE(sus_unix_count))
		return false;
	if (len <= 0 || len > SUS_UNIX_NAME_MAX)
		return false;

	atomic_inc(&sus_unix_checked);
	spin_lock(&sus_unix_lock);
	for (i = 0; i < sus_unix_count; i++) {
		if (sus_unix_names[i].len == len &&
		    !memcmp(sus_unix_names[i].name, name, len)) {
			hidden = true;
			break;
		}
	}
	spin_unlock(&sus_unix_lock);
	if (hidden)
		atomic_inc(&sus_unix_hidden);
	return hidden;
}

static int sus_unix_add(const char *name, int len)
{
	int i, ret = 0;

	if (len <= 0 || len > SUS_UNIX_NAME_MAX)
		return -EINVAL;
	spin_lock(&sus_unix_lock);
	for (i = 0; i < sus_unix_count; i++)
		if (sus_unix_names[i].len == len &&
		    !memcmp(sus_unix_names[i].name, name, len))
			goto out;			/* idempotent */
	if (sus_unix_count >= SUS_UNIX_MAX) {
		ret = -ENOSPC;
		goto out;
	}
	memcpy(sus_unix_names[sus_unix_count].name, name, len);
	sus_unix_names[sus_unix_count].len = len;
	WRITE_ONCE(sus_unix_count, sus_unix_count + 1);
out:
	spin_unlock(&sus_unix_lock);
	return ret;
}

static int sus_unix_del(const char *name, int len)
{
	int i, ret = -ENOENT;

	spin_lock(&sus_unix_lock);
	for (i = 0; i < sus_unix_count; i++) {
		if (sus_unix_names[i].len == len &&
		    !memcmp(sus_unix_names[i].name, name, len)) {
			sus_unix_names[i] = sus_unix_names[sus_unix_count - 1];
			WRITE_ONCE(sus_unix_count, sus_unix_count - 1);
			ret = 0;
			break;
		}
	}
	spin_unlock(&sus_unix_lock);
	return ret;
}

static void sus_unix_clear_all(void)
{
	spin_lock(&sus_unix_lock);
	WRITE_ONCE(sus_unix_count, 0);
	spin_unlock(&sus_unix_lock);
}

static int sus_unix_show(struct seq_file *m, void *v)
{
	char tmp[SUS_UNIX_NAME_MAX + 1];
	int i;

	/* "hook=1," is compiled-in here; the module greps for exactly that. */
	seq_printf(m, "# abstract names: %d/%d, hook=1, checked=%d, hidden=%d\n",
		   READ_ONCE(sus_unix_count), SUS_UNIX_MAX,
		   atomic_read(&sus_unix_checked), atomic_read(&sus_unix_hidden));
	spin_lock(&sus_unix_lock);
	for (i = 0; i < sus_unix_count; i++) {
		memcpy(tmp, sus_unix_names[i].name, sus_unix_names[i].len);
		tmp[sus_unix_names[i].len] = '\0';
		seq_printf(m, "@%s\n", tmp);
	}
	spin_unlock(&sus_unix_lock);
	return 0;
}

/* ---------------- real path list (/proc/susfs_path) ----------------------- */

#define SUS_PATH_STR_MAX 256
#define SUS_PATH_MAX 32

struct sus_path_entry {
	char path[SUS_PATH_STR_MAX];
	unsigned long ino;
};

static struct sus_path_entry sus_paths[SUS_PATH_MAX];
static int sus_path_count;
static DEFINE_MUTEX(sus_path_lock);	/* add/del resolve paths; may sleep */

/* Flag the inode the way built-in susfs_add_sus_path does. Returns ino or err. */
static long sus_path_flag(const char *name, bool set, unsigned long *out_ino)
{
	struct path path;
	struct inode *inode;
	long err;

	err = kern_path(name, LOOKUP_FOLLOW, &path);
	if (err)
		return err;
	inode = d_backing_inode(path.dentry);
	if (!inode || !inode->i_mapping) {
		path_put(&path);
		return -ENOENT;
	}
	if (set)
		set_bit(AS_FLAGS_SUS_PATH, &inode->i_mapping->flags);
	else
		clear_bit(AS_FLAGS_SUS_PATH, &inode->i_mapping->flags);
	if (out_ino)
		*out_ino = inode->i_ino;
	path_put(&path);
	return 0;
}

static int sus_path_add(const char *name)
{
	unsigned long ino = 0;
	long err;
	int i;

	if (!*name || strlen(name) >= SUS_PATH_STR_MAX)
		return -EINVAL;
	err = sus_path_flag(name, true, &ino);
	if (err)
		return err;

	mutex_lock(&sus_path_lock);
	for (i = 0; i < sus_path_count; i++) {
		if (!strcmp(sus_paths[i].path, name)) {
			sus_paths[i].ino = ino;	/* inode changed (adbd restart) */
			goto out;
		}
	}
	if (sus_path_count >= SUS_PATH_MAX) {
		mutex_unlock(&sus_path_lock);
		return -ENOSPC;
	}
	strscpy(sus_paths[sus_path_count].path, name, SUS_PATH_STR_MAX);
	sus_paths[sus_path_count].ino = ino;
	sus_path_count++;
out:
	mutex_unlock(&sus_path_lock);
	return 0;
}

/* Best-effort: clear the flag on the path's current inode and drop the entry.
 * If the old inode is already gone (adbd restarted), there is nothing to clear
 * and that is fine - a freed inode hides nothing. */
static int sus_path_del(const char *name)
{
	int i;

	sus_path_flag(name, false, NULL);
	mutex_lock(&sus_path_lock);
	for (i = 0; i < sus_path_count; i++) {
		if (!strcmp(sus_paths[i].path, name)) {
			sus_paths[i] = sus_paths[sus_path_count - 1];
			sus_path_count--;
			break;
		}
	}
	mutex_unlock(&sus_path_lock);
	return 0;
}

static void sus_path_clear_all(void)
{
	int i;

	mutex_lock(&sus_path_lock);
	for (i = 0; i < sus_path_count; i++)
		sus_path_flag(sus_paths[i].path, false, NULL);
	sus_path_count = 0;
	mutex_unlock(&sus_path_lock);
}

static int sus_path_show(struct seq_file *m, void *v)
{
	int i;

	mutex_lock(&sus_path_lock);
	for (i = 0; i < sus_path_count; i++)
		/* module greps: path=<p> .* ino=<n><space> */
		seq_printf(m, "path=%s state=active ino=%lu \n",
			   sus_paths[i].path, sus_paths[i].ino);
	mutex_unlock(&sus_path_lock);
	return 0;
}

/* ---------------- /proc/susfs_kstat (presence gate) ----------------------- */

static int sus_kstat_show(struct seq_file *m, void *v)
{
	seq_puts(m, "# susfs_kstat present (built-in dirent/stat filter active)\n");
	return 0;
}

/* ---------------- shared proc plumbing ------------------------------------ */

/* One small write parser for both control nodes: "add X" / "del X" / "clear". */
static ssize_t sus_ctrl_write(struct file *file, const char __user *ubuf,
			      size_t len, bool is_unix)
{
	char buf[16 + SUS_PATH_STR_MAX];
	char *arg;
	size_t n;
	int ret;

	if (!sus_ctrl_visible())
		return -ENOENT;
	if (len == 0 || len >= sizeof(buf))
		return -EINVAL;
	if (copy_from_user(buf, ubuf, len))
		return -EFAULT;
	buf[len] = '\0';
	n = strcspn(buf, "\n");
	buf[n] = '\0';

	if (!strcmp(buf, "clear")) {
		if (is_unix)
			sus_unix_clear_all();
		else
			sus_path_clear_all();
		return len;
	}
	if (!strncmp(buf, "add ", 4)) {
		arg = buf + 4;
		ret = is_unix ? sus_unix_add(arg, strlen(arg)) : sus_path_add(arg);
	} else if (!strncmp(buf, "del ", 4)) {
		arg = buf + 4;
		ret = is_unix ? sus_unix_del(arg, strlen(arg)) : sus_path_del(arg);
	} else {
		return -EINVAL;
	}
	return ret ? ret : len;
}

static ssize_t sus_unix_write(struct file *f, const char __user *u, size_t l, loff_t *o)
{ return sus_ctrl_write(f, u, l, true); }
static ssize_t sus_path_write(struct file *f, const char __user *u, size_t l, loff_t *o)
{ return sus_ctrl_write(f, u, l, false); }

#define SUS_OPEN(fn, shower)						\
static int fn(struct inode *inode, struct file *file)			\
{									\
	if (!sus_ctrl_visible())					\
		return -ENOENT;						\
	return single_open(file, shower, NULL);				\
}
SUS_OPEN(sus_unix_open, sus_unix_show)
SUS_OPEN(sus_path_open, sus_path_show)
SUS_OPEN(sus_kstat_open, sus_kstat_show)

static const struct proc_ops sus_unix_proc_ops = {
	.proc_open = sus_unix_open, .proc_read = seq_read,
	.proc_write = sus_unix_write, .proc_lseek = seq_lseek,
	.proc_release = single_release,
};
static const struct proc_ops sus_path_proc_ops = {
	.proc_open = sus_path_open, .proc_read = seq_read,
	.proc_write = sus_path_write, .proc_lseek = seq_lseek,
	.proc_release = single_release,
};
static const struct proc_ops sus_kstat_proc_ops = {
	.proc_open = sus_kstat_open, .proc_read = seq_read,
	.proc_lseek = seq_lseek, .proc_release = single_release,
};

static int __init sus_unix_init(void)
{
	/* 0666: the open() gate enforces root-only; mode just avoids EACCES
	 * before the gate runs for the root writer. */
	proc_create("susfs_unix", 0666, NULL, &sus_unix_proc_ops);
	proc_create("susfs_path", 0666, NULL, &sus_path_proc_ops);
	proc_create("susfs_kstat", 0444, NULL, &sus_kstat_proc_ops);
	pr_info("sus_unix: compatibility nodes registered\n");
	return 0;
}
/* fs_initcall: proc is up, and this is early enough for post-fs-data writers. */
fs_initcall(sus_unix_init);
