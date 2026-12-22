__asm__(".data\n.globl blob\nblob: .inc" "bin \"vendor/data.bin\"\n.text\n");
extern unsigned char blob;
int data_byte(void) { return blob; }
