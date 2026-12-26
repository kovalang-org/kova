// Loads nothing yet: no helper is started, so each step a helper takes answers that the system refused it.

bool kovac_hosted_no_alt_stack(void) {
    return false;
}

uint64_t kovac_hosted_page_size(void) {
    return 4096;
}

uint64_t kovac_hosted_map(uint64_t size, uint64_t alignment, uint64_t tail, int32_t *err) {
    (void)size, (void)alignment, (void)tail;
    *err = 1;
    return 0;
}

bool kovac_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                          uint64_t constants_size) {
    (void)base, (void)code_offset, (void)code_size, (void)constants_offset, (void)constants_size;
    return false;
}

void kovac_hosted_unmap(uint64_t base, uint64_t size) {
    (void)base, (void)size;
}

size_t kovac_hosted_exe(uint8_t *out, size_t out_len) {
    return kovac_host_self(out, out_len);
}

uint64_t kovac_hosted_open(const uint8_t *path, size_t path_len) {
    (void)path, (void)path_len;
    return 0;
}

uint64_t kovac_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len) {
    (void)handle, (void)name, (void)name_len;
    return 0;
}

static void *kovac_hosted_find(uint64_t handle, const char *name) {
    (void)handle, (void)name;
    return NULL;
}

static bool kovac_hosted_find_code(uint64_t address) {
    (void)address;
    return kovac_hosted_room(33);
}

int32_t kovac_hosted_chdir(const uint8_t *path, size_t path_len) {
    (void)path, (void)path_len;
    return ENOSYS;
}

int32_t kovac_hosted_write_file(const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len) {
    (void)path, (void)path_len, (void)data, (void)data_len;
    return ENOSYS;
}

void kovac_hosted_drop_environ(const uint8_t *drop, size_t count) {
    (void)drop, (void)count;
}

// ---- no fork ----

bool kovac_hosted_single_thread(void) {
    return false;
}

bool kovac_hosted_server_socket(int32_t sock) {
    (void)sock;
    return false;
}

size_t kovac_hosted_forked_capacity(void) {
    return 0;
}

int32_t kovac_hosted_receive_test(int32_t sock, uint8_t *buf, size_t capacity, int32_t *streams) {
    (void)sock, (void)buf, (void)capacity, (void)streams;
    return -1;
}

bool kovac_hosted_answer(int32_t sock, const uint8_t *bytes, size_t len) {
    (void)sock, (void)bytes, (void)len;
    return false;
}

bool kovac_hosted_make_test_report(void) {
    return false;
}

uint8_t kovac_hosted_read_test_report(void) {
    return 0;
}

void kovac_hosted_ready_test(uint8_t setup) {
    (void)setup;
}

bool kovac_hosted_silent(void) {
    return false;
}

bool kovac_hosted_test_streams(const int32_t *streams) {
    (void)streams;
    return false;
}

void kovac_hosted_execute_mode(void) {}

// ---- a helper's launch ----

int32_t kovac_hosted_private_file(bool report) {
    (void)report;
    return -ENOSYS;
}

bool kovac_hosted_seal(int32_t fd, bool report) {
    (void)fd, (void)report;
    return false;
}

bool kovac_hosted_socket_pair(int32_t *pair) {
    (void)pair;
    return false;
}

int64_t kovac_hosted_send_rights(int32_t socket, const uint8_t *bytes, size_t len, const int32_t *streams, size_t count) {
    (void)socket, (void)bytes, (void)len, (void)streams, (void)count;
    return -ENOSYS;
}
