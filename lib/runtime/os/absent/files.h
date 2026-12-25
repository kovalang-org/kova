// A system without a disk or an environment (`os/sys.h`, "Subjects an OS may lack"): every operation on a
// path or a directory is another failure, 4, and no variable is set.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-parameter"

KOVA_RT bool kova_native_os_has_env(const kova_string *name, const char *at) { return false; }
KOVA_RT void kova_native_os_env_into(kova_string *out, const kova_string *name, const char *at) { *out = kova_clone_string(KOVA_STRING("", 0), at); }
KOVA_SYS uint8_t kova_real_env_at(size_t i, kova_string *name, kova_string *value) { return 2; }
KOVA_RT int32_t kova_native_os_open(void *stop, const kova_string *path, uint8_t how, uint32_t mode, uint8_t *read_kind, const char *at) { *read_kind = 0; return -4; }
KOVA_RT int32_t kova_native_os_open_entry(void *world, void *stop, int32_t parent, const kova_string *name, uint8_t how, const char *at) { return -4; }
KOVA_RT uint8_t kova_os_cwd(kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_realpath(const kova_string *path, kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_stat(const kova_string *path, bool follow, uint8_t *kind, uint64_t *size, uint32_t *mode, int64_t *seconds, uint32_t *nanos, const char *at) { return 4; }
KOVA_RT uint8_t kova_os_file_snapshot(void *world, int32_t fd, uint64_t *dev, uint64_t *ino, uint64_t *size, int64_t *atime, uint32_t *ananos, int64_t *mtime, uint32_t *mnanos, int64_t *ctime, uint32_t *cnanos, const char *at) { return 4; }
KOVA_RT uint8_t kova_os_file_touch_atime(void *world, int32_t fd, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_readdir(const kova_string *path, kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_readdir_entry(int32_t parent, kova_string *out, const char *at) { return 4; }
KOVA_SYS uint8_t kova_walk_real_dir(struct kova_walk_dir *level, kova_string name, const struct kova_stop *stop, const char *at) { return 4; }
KOVA_SYS void kova_walk_real_close(struct kova_walk_dir *level) {}
KOVA_RT uint8_t kova_native_os_mkdir(const kova_string *path, uint32_t mode, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_remove(const kova_string *path, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_remove_tree(const kova_string *path, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_edit_entry(int32_t parent, const kova_string *name, uint8_t how, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_link_entry(int32_t from_dir, const kova_string *from, int32_t to_dir, const kova_string *to, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_move_entry(int32_t from_dir, const kova_string *from, int32_t to_dir, const kova_string *to, bool replace, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_rename(const kova_string *from, const kova_string *to, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_symlink(const kova_string *target, const kova_string *path, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_readlink(const kova_string *path, kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_same_file(const kova_string *a, const kova_string *b, bool *same, const char *at) { *same = false; return 4; }
KOVA_RT uint8_t kova_native_os_chmod(const kova_string *path, uint32_t mode, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_set_mtime(const kova_string *path, int64_t seconds, uint32_t nanos, const char *at) { return 4; }
KOVA_RT uint8_t kova_os_mkdtemp(kova_string *out, const char *at) { return 4; }
KOVA_RT uint8_t kova_os_sync(int32_t fd, const char *at) { return 4; }
KOVA_RT uint8_t kova_native_os_sync_dir(const kova_string *path, const char *at) { return 4; }
KOVA_RT int32_t kova_native_os_draft_open(const kova_string *path, bool private_file, uint32_t mode, int32_t *dir, kova_string *name, kova_string *temp, const char *at) { return -4; }
KOVA_RT uint8_t kova_native_os_draft_finish(int32_t fd, int32_t dir, const kova_string *name, bool private_file, uint32_t mode, kova_string *temp, const char *at) { return 4; }
KOVA_SYS void kova_real_unlink(int32_t dir, kova_string name, const char *at) {}
KOVA_SYS uint8_t kova_real_file_lock(const struct kova_stop *stop, kova_string path, uint32_t mode, int32_t *out, const char *at) { return 4; }
KOVA_SYS void kova_real_file_unlock(int32_t fd) {}
KOVA_RT uint8_t kova_native_os_lock_entry(void *world, void *stop, int32_t parent, const kova_string *name, bool shared, bool create, int32_t *out, const char *at) { return 4; }
KOVA_SYS uint8_t kova_testdata_load(struct kova_world *w, const char *path, const char *at) { return path == NULL || *path == '\0' ? 0 : 4; }

#pragma GCC diagnostic pop
