struct sample {
    unsigned char marker;
    unsigned long value;
};

union choice {
    unsigned char byte;
    unsigned long value;
};
