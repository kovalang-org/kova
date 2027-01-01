// What the hosted helper does that Kova code can't: map executable memory and publish it, open
// the runtime and std's C as shared libraries and find their functions, and call into what it
// loaded. Each call is one step; the order and the policy are `hosted/*.kova`'s.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Disables this thread's alternate signal stack, so the runtime's start puts its own there, as
// in a written program, and on macOS drops the fault handlers of the runtime this process started
// in; false where the system refused.
bool kovac_hosted_no_alt_stack(void);

uint64_t kovac_hosted_page_size(void);
// Maps `size` bytes at an address aligned to `alignment`, readable and writable, zeroed; the
// address, or 0 with `*err` 1 where it can't be made (more than 1 GiB with its slack included)
// and 2 where the system is out of memory.
// On macOS the writable JIT region ends at `tail`; the rest is ordinary writable memory.
uint64_t kovac_hosted_map(uint64_t size, uint64_t alignment, uint64_t tail, int32_t *err);
void kovac_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len);
// Makes the code, then the constants, of a mapping at `base` what they are: code readable and
// executable, flushed to the instruction stream first where the processor needs it; constants
// read-only. Data stays writable. False where the system refused.
bool kovac_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                          uint64_t constants_size);
void kovac_hosted_unmap(uint64_t base, uint64_t size);

// The resolved executable path, into `out`; its length, 0 where it has
// none, `out_len` or more where it didn't fit.
size_t kovac_hosted_exe(uint8_t *out, size_t out_len);
// Call a runtime CPU query at its resolved address.
bool kovac_hosted_cpu(uint64_t address);
// `dlopen` of `path` with every symbol bound now: its handle, 0 where it didn't open.
uint64_t kovac_hosted_open(const uint8_t *path, size_t path_len);
// `dlsym` of `name` in `handle`: its address, 0 where it has none.
uint64_t kovac_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len);
// Whether `address` is in an executable segment of a loaded object. The segments of the objects
// found so far are kept, at most 32, the table starting over when the next object's don't fit.
bool kovac_hosted_in_code(uint64_t address);
// Hands a development runtime the PC table's rows the loader laid out, if it takes them.
void kovac_hosted_register_table(uint64_t handle, uint64_t at, uint64_t size);

// Starts the runtime's checking heap: 0, or 1 where the runtime lacks it, 2 where it didn't start.
int32_t kovac_hosted_heap_check(uint64_t handle);
// Finds what entering a program (`kind` 0) or a test (`kind` 1, with `need_simulated`) needs in the
// runtime; `hashes`: the image reads the hash seed. False where the runtime lacks any of it.
bool kovac_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool need_simulated);
// Starts the runtime and runs the program's `main` at `entry` with `count` arguments, their
// bytes one after another in `bytes`, each `lens[i]` long (none: `main` takes none); exits with
// its status, 0 where `main` returns nothing, or 1 where the checking heap found a leak.
_Noreturn void kovac_hosted_run_program(uint64_t entry, bool returns_status, const uint8_t *bytes, size_t bytes_len,
                                        const uint64_t *lens, size_t count);
// A group starts the runtime once. Each entry must return success without writing either stream.
bool kovac_hosted_quiet_test(uint64_t entry, uint64_t seed, bool first);
bool kovac_hosted_silent(void);
// Starts the runtime as a test and runs the test at `entry`, with its seed, its panic note's
// path (`has_note`), and its simulated world's test data where it has one; exits with the test's
// status, or 1 where its world couldn't be made.
_Noreturn void kovac_hosted_run_test(uint64_t entry, uint64_t seed, bool simulated, bool has_note, const uint8_t *note,
                                     size_t note_len, const uint8_t *testdata, size_t testdata_len);

// Changes this process's directory: 0, or errno.
int32_t kovac_hosted_chdir(const uint8_t *path, size_t path_len);
// Writes `data` as the whole file at `path`: 0, or errno.
int32_t kovac_hosted_write_file(const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len);
// Drops the entries of this process's environment whose byte in `drop` isn't 0, in place, keeping
// the others' order; `count` is the number of entries `drop` covers.
void kovac_hosted_drop_environ(const uint8_t *drop, size_t count);

// A helper forks only if runtime loading left it single-threaded.
bool kovac_hosted_single_thread(void);
// Suppresses SIGPIPE for a server's replies on macOS.
bool kovac_hosted_server_socket(int32_t sock);
size_t kovac_hosted_forked_capacity(void);
// Receives one framed request and its two stream descriptors. Returns the payload length,
// or -1 when the server must exit (EOF, incomplete frame or bad control message).
int32_t kovac_hosted_receive_test(int32_t sock, uint8_t *buf, size_t capacity, int32_t *streams);
// False if the reply could not be sent. The server still owns any child it forked.
bool kovac_hosted_answer(int32_t sock, const uint8_t *bytes, size_t len);
bool kovac_hosted_make_test_report(void);
// Consumes the shared report mapping; in the child after writing Ready, in the server after wait.
uint8_t kovac_hosted_read_test_report(void);
void kovac_hosted_ready_test(uint8_t setup);
bool kovac_hosted_test_streams(const int32_t *streams);
void kovac_hosted_execute_mode(void);

// The helper's launch. Descriptors are close-on-exec and above stderr.
// A new file no other process can open: a memory file on Linux, on macOS an unlinked one in
// the temporary directory. -errno where it can't be made.
int32_t kovac_hosted_private_file(bool report);
// Once written: on Linux the image is immutable from here on and the report keeps its size but
// remains writable. macOS has no seals: the report is grown to its size there.
bool kovac_hosted_seal(int32_t fd, bool report);
bool kovac_hosted_socket_pair(int32_t *pair);
// One sendmsg: both streams with the first bytes, none thereafter. Bytes sent or -errno.
int64_t kovac_hosted_send_rights(int32_t socket, const uint8_t *bytes, size_t len, const int32_t *streams, size_t count);
