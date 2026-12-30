typedef long my_long;
#define as_type my_long
typedef void *handle;
#define as_handle handle
struct position { int offset; };
#define pos offset

int hidden_fn(void);
extern int hidden_var;
enum { hidden_value = 42 };
struct hidden_tag { int count; };
#define hidden_fn later
#define hidden_var hidden_fn
#define hidden_value hidden_var
#define hidden_tag hidden_value
typedef long later;
#define old long
#undef old
#define old hidden_tag
typedef long restored;
#define restored hidden_value
#undef restored
struct both { later later; };
#define same later
