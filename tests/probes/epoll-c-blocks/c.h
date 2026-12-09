void fixture_ready(unsigned short port);
void fixture_stopping(void);
void fixture_drained(void);
void fixture_pending(void);
void fixture_begin(unsigned int id);
int fixture_block(unsigned char *borrow);
int fixture_callback(int value);
int fixture_nested(void);
void fixture_cleanup(unsigned int id);
void fixture_finished(void);
int fixture_inline_stack(void);
int fixture_call_inline_stack(void);
int fixture_root_call(void);
void fixture_seed(void);
int fixture_stamp(void);
void fixture_remote_dispatch(_Bool helper);

int fixture_tid(void);
void fixture_check_cpu_worker(int handler);
