// ---- children ----

int32_t kovac_host_spawn(const uint8_t *words, size_t words_len, size_t count, const uint8_t *env, size_t env_len,
                         int64_t env_count, const uint8_t *cwd, size_t cwd_len, const int32_t *stdio, size_t stdio_len,
                         const int32_t *keep, size_t keep_len, const uint8_t *exe_path, size_t exe_len,
                         void *trace, bool group, int32_t *pid, int32_t *exec_error) {
    char *word_copy = NULL, *env_copy = NULL, *cwd_copy = NULL, *exe_copy = NULL;
    char **argv = kovac_host_words(words, words_len, count, &word_copy);
    char **envp = environ;
    if (argv == NULL) return ENOMEM;
    if (env_count >= 0) {
        envp = kovac_host_words(env, env_len, (size_t)env_count, &env_copy);
        if (envp == NULL) {
            free(argv);
            free(word_copy);
            return ENOMEM;
        }
    }
    int err = 0;
    if (cwd_len > 0) {
        cwd_copy = strndup((const char *)cwd, cwd_len);
        if (cwd_copy == NULL) {
            err = ENOMEM;
            goto words;
        }
    }
    if (exe_len > 0) {
        exe_copy = strndup((const char *)exe_path, exe_len);
        if (exe_copy == NULL) {
            err = ENOMEM;
            goto words;
        }
    }
    const char *exe = exe_copy != NULL ? exe_copy : argv[0];
    *exec_error = 0;
    if (trace) {
        struct launcher l = {exe, cwd_copy, argv, envp, stdio, keep, stdio_len, keep_len, trace, group, 0};
        err = launch_stopped(&l, pid);
        *exec_error = l.error;
        goto words;
    }
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attr;
    if ((err = posix_spawn_file_actions_init(&actions)) != 0) goto words;
    if ((err = posix_spawnattr_init(&attr)) != 0) goto actions;
    short flags = POSIX_SPAWN_SETSIGMASK;
    if (group) {
        flags |= POSIX_SPAWN_SETPGROUP;
        if ((err = posix_spawnattr_setpgroup(&attr, 0)) != 0) goto attr;
    }
    if ((err = kovac_host_inherit(&actions, stdio, stdio_len, &flags)) != 0) goto attr;
    if ((err = posix_spawnattr_setflags(&attr, flags)) != 0 ||
        (err = posix_spawnattr_setsigmask(&attr, &kovac_host_start_mask)) != 0)
        goto attr;
    if (cwd_copy != NULL && (err = posix_spawn_file_actions_addchdir_np(&actions, cwd_copy)) != 0) goto attr;
    for (size_t i = 0; i < keep_len; i++) {
        if ((err = kovac_host_keep_open(&actions, keep[i])) != 0) goto attr;
    }
    for (size_t i = 0; i < stdio_len && i < 3; i++) {
        if (stdio[i] == -1) continue;
        if (stdio[i] == -3) err = posix_spawn_file_actions_addopen(&actions, (int)i, "/dev/null", O_RDWR, 0);
        else err = posix_spawn_file_actions_adddup2(&actions, stdio[i], (int)i);
        if (err != 0) goto attr;
    }
    pid_t child;
    err = strchr(exe, '/') != NULL ? posix_spawn(&child, exe, &actions, &attr, argv, envp)
                                   : posix_spawnp(&child, exe, &actions, &attr, argv, envp);
    if (err == 0) *pid = (int32_t)child;
attr:
    posix_spawnattr_destroy(&attr);
actions:
    posix_spawn_file_actions_destroy(&actions);
words:
    free(exe_copy);
    free(cwd_copy);
    free(argv);
    free(word_copy);
    if (envp != environ) {
        free(envp);
        free(env_copy);
    }
    return err;
}
