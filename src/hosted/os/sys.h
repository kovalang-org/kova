// What a system supplies to the hosted helper (`hosted.c`): `hosted.h`'s functions but those `core/`
// defines, and the few below, which `core/` itself calls. The rules are those of `../../host/os/sys.h`.
//
// A system without `fork` serves no tests from a forked helper: `kovac_hosted_single_thread` answers
// false, and nothing calls `server_socket`, `forked_capacity`, `receive_test`, `answer`, `make_test_report`,
// `read_test_report`, `ready_test`, `test_streams` or `execute_mode`.
#ifndef KOVA_HOSTED_SYS_H
#define KOVA_HOSTED_SYS_H

#include <stdbool.h>
#include <stdint.h>

// The convention of generated code and of the runtime's entries, C's own but where the system's
// `system.h` defines it (`KOVA_ABI` in lib/runtime/os/sys.h).
#ifndef KOVA_ABI
#define KOVA_ABI
#endif

// The address of `name` in the loaded library `handle` (`kovac_hosted_open`), null where it has none.
static void *kovac_hosted_find(uint64_t handle, const char *name);
// Finds the loaded object with `address` in an executable segment and adds its executable segments
// to `kovac_hosted_code` if `kovac_hosted_room` has room for all; false where no object has it.
static bool kovac_hosted_find_code(uint64_t address);

#endif
