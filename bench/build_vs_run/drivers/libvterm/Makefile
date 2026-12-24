# libvterm's nine files with the flags of its Makefile, which needs libtool, and vt.c, which feeds them.
OBJ := $(patsubst upstream/src/%.c,build/%.o,$(wildcard upstream/src/*.c)) build/vt.o
FLAGS := -std=c99 -Wall -Wpedantic -Iupstream/include
release: MODE := -O2

.PHONY: release
release: vt
build: ; mkdir $@
build/vt.o: vt.c | build ; $(CC) $(FLAGS) $(MODE) -MMD -c $< -o $@
build/%.o: upstream/src/%.c | build ; $(CC) $(FLAGS) $(MODE) -MMD -c $< -o $@
vt: $(OBJ) ; $(CC) $(MODE) $(OBJ) -o $@
-include $(OBJ:.o=.d)
