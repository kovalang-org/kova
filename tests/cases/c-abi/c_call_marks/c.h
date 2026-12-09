#include <stdint.h>
#include <stdlib.h>

static _Thread_local int32_t call_stamp;

static inline void set_stamp(int32_t stamp) { call_stamp = stamp; }
static inline int32_t read_stamp(void) { return call_stamp; }

static inline int32_t *new_counter(void) { return calloc(1, sizeof(int32_t)); }
static inline void add_stamp(int32_t *counter) { *counter += call_stamp; }
static inline int32_t get_counter(const int32_t *counter) { return *counter; }

static inline int32_t run_callback(int32_t (*callback)(void)) { return callback(); }
typedef int32_t (*stamp_fn)(void);
static inline stamp_fn stamp_reader(void) { return read_stamp; }
