struct sample {
    unsigned char marker;
    unsigned long value;
};

union choice {
    unsigned char byte;
    unsigned long value;
};

struct nested {
    struct sample item;
    union choice choice;
};

typedef int (*probe_callback)(int);
