// What the hosted helper does that Kova code can't: map executable memory and publish it, open
// the runtime and std's C as shared libraries and find their functions, and call into what it
// loaded. Each call is one step; the order and the policy are `hosted/*.kova`'s.
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Disables this thread's alternate signal stack, so the runtime's start puts its own there, as
// in a written program, and on macOS drops the fault handlers of the runtime this process started
// in; false where the system refused.
bool kova_hosted_no_alt_stack(void);

uint64_t kova_hosted_page_size(void);
// Maps `size` bytes at an address aligned to `alignment`, readable and writable, zeroed; the
// address, or 0 with `*err` 1 where it can't be made (more than 1 GiB with its slack included)
// and 2 where the system is out of memory.
// On macOS the writable JIT region ends at `tail`; the rest is ordinary writable memory.
uint64_t kova_hosted_map(uint64_t size, uint64_t alignment, uint64_t tail, int32_t *err);
void kova_hosted_write(uint64_t at, const uint8_t *bytes, size_t bytes_len);
// Makes the code, then the constants, of a mapping at `base` what they are: code readable and
// executable, flushed to the instruction stream first where the processor needs it; constants
// read-only. Data stays writable. False where the system refused.
bool kova_hosted_publish(uint64_t base, uint64_t code_offset, uint64_t code_size, uint64_t constants_offset,
                         uint64_t constants_size);
void kova_hosted_unmap(uint64_t base, uint64_t size);

// The resolved executable path, into `out`; its length, 0 where it has
// none, `out_len` or more where it didn't fit.
size_t kova_hosted_exe(uint8_t *out, size_t out_len);
// `dlopen` of `path` with every symbol bound now: its handle, 0 where it didn't open.
uint64_t kova_hosted_open(const uint8_t *path, size_t path_len);
// `dlsym` of `name` in `handle`: its address, 0 where it has none.
uint64_t kova_hosted_symbol(uint64_t handle, const uint8_t *name, size_t name_len);
// Whether `address` is in an executable segment of a loaded object. The segments of the objects
// found so far are kept, at most 32, the table starting over when the next object's don't fit.
bool kova_hosted_in_code(uint64_t address);
// Hands a development runtime the PC table's rows the loader laid out, if it takes them.
void kova_hosted_register_table(uint64_t handle, uint64_t at, uint64_t size);

// Starts the runtime's checking heap: 0, or 1 where the runtime lacks it, 2 where it didn't start.
int32_t kova_hosted_heap_check(uint64_t handle);
// Finds what entering a program (`kind` 0) or a test (`kind` 1, with `need_simulated`) needs in the
// runtime; `hashes`: the image reads the hash seed. False where the runtime lacks any of it.
bool kova_hosted_child(uint64_t handle, int32_t kind, bool hashes, bool need_simulated);
// Starts the runtime and runs the program's `main` at `entry` with `count` arguments, their
// bytes one after another in `bytes`, each `lens[i]` long (none: `main` takes none); exits with
// its status, 0 where `main` returns nothing, or 1 where the checking heap found a leak.
_Noreturn void kova_hosted_run_program(uint64_t entry, bool returns_status, const uint8_t *bytes, size_t bytes_len,
                                       const uint64_t *lens, size_t count);
// Starts the runtime as a test and runs the test at `entry`, with its seed, its panic note's
// path (`has_note`), and its simulated world's test data where it has one; exits with the test's
// status, or 1 where its world couldn't be made.
_Noreturn void kova_hosted_run_test(uint64_t entry, uint64_t seed, bool simulated, bool has_note, const uint8_t *note,
                                    size_t note_len, const uint8_t *testdata, size_t testdata_len);

// Changes this process's directory: 0, or errno.
int32_t kova_hosted_chdir(const uint8_t *path, size_t path_len);
// Writes `data` as the whole file at `path`: 0, or errno.
int32_t kova_hosted_write_file(const uint8_t *path, size_t path_len, const uint8_t *data, size_t data_len);
// Drops the entries of this process's environment whose byte in `drop` isn't 0, in place, keeping
// the others' order; `count` is the number of entries `drop` covers.
void kova_hosted_drop_environ(const uint8_t *drop, size_t count);

// A helper forks only if runtime loading left it single-threaded.
bool kova_hosted_single_thread(void);
int32_t kova_hosted_fork(void);
// Suppresses SIGPIPE for a server's replies on macOS.
bool kova_hosted_server_socket(int32_t sock);
size_t kova_hosted_forked_capacity(void);
// Receives one framed request and its two stream descriptors. Returns the payload length,
// or -1 when the server must exit (EOF, incomplete frame or bad control message).
int32_t kova_hosted_receive_test(int32_t sock, uint8_t *buf, size_t capacity, int32_t *streams);
// False if the reply could not be sent. The server still owns any child it forked.
bool kova_hosted_started(int32_t sock, int32_t pid);
bool kova_hosted_ended(int32_t sock, int32_t status, uint8_t setup);
bool kova_hosted_make_test_report(void);
// Consumes the shared report mapping; in the child after writing Ready, in the server after wait.
uint8_t kova_hosted_read_test_report(void);
void kova_hosted_ready_test(uint8_t setup);
bool kova_hosted_test_streams(const int32_t *streams);
void kova_hosted_execute_mode(void);

// The helper's launch. Descriptors are close-on-exec and above stderr.
// A new file no other process can open: a memory file on Linux, on macOS an unlinked one in
// the temporary directory. -errno where it can't be made.
int32_t kova_hosted_private_file(bool report);
// Once written: on Linux the image is immutable from here on and the report keeps its size but
// remains writable. macOS has no seals: the report is grown to its size there.
bool kova_hosted_seal(int32_t fd, bool report);
bool kova_hosted_socket_pair(int32_t *pair);
// One sendmsg: both streams with the first bytes, none thereafter. Bytes sent or -errno.
int64_t kova_hosted_send_rights(int32_t socket, const uint8_t *bytes, size_t len, const int32_t *streams, size_t count);

// Where a process this one started crashed (`crash_note.kova`), on macOS; nothing elsewhere.
// Takes the crash messages of this process and of every one it starts from here on, so that no
// crash report is written; false where the system refuses.
bool kova_hosted_note_crashes(void);
// The number of the next note.
uint64_t kova_hosted_crash_mark(void);
// The first note on process `pid` numbered `from` or later, into `out`: its length, 0 for none.
// `from` moves past it. Its first line, of fields between tabs, is the signal, the exception
// and its two codes, and the process's name; then one for each frame: `at`, `lr` or `from`, the
// address and, where it is mapped, its region's address, the file offset there and the file.
size_t kova_hosted_crash_note(uint64_t *from, int32_t pid, uint8_t *out, size_t out_len);
// The library and symbol of an address in the system's shared cache; its length, 0 for none.
size_t kova_hosted_shared_code(uint64_t at, uint8_t *out, size_t out_len);
