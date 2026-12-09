// The lines that open and close a function of the assembly sources.
#define FUNCTION(name) .globl name; .type name, @function; name:
#define END(name) .size name, . - name
