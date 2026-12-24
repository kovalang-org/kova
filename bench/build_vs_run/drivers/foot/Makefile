# foot's terminal core and main.c, which feeds it: none of its window. The flags are those of foot's meson.build and INSTALL.md
# ("Performance optimized, non-PGO"), without profile-guided training. `prefix` has the libraries that foot's authors
# split off (fcft, tllist) or a system may lack. terminal.c and selection.c name fcft and the Wayland client library in places
# that are never reached here.
CORE := terminal grid selection vt csi osc dcs sixel composed base64 cursor-shape uri hsl misc char32 xmalloc xsnprintf log debug
MADE := srgb primary-selection-unstable-v1
OBJ := $(patsubst %,build/%.o,main $(CORE) $(MADE))
P := $(CURDIR)/prefix
U := upstream/scripts
export PKG_CONFIG_PATH := $(P)/lib64/pkgconfig:$(P)/lib/pkgconfig:$(P)/share/pkgconfig
FLAGS := -std=c11 -D_FILE_OFFSET_BITS=64 -D_GNU_SOURCE=200809L -DMEMFD_CREATE -DEXECVPE -DSIGABBREV_NP '-DFOOT_DEFAULT_TERM="foot"' \
  -DFOOT_IME_ENABLED=1 -DFOOT_GRAPHEME_CLUSTERING=1 -DHAVE_PIXMAN_RGBA_16 -DHAVE_XDG_TOPLEVEL_TAG=1 \
  -DHAVE_EXT_BACKGROUND_EFFECT=1 -fstrict-aliasing -Ibuild/made -Iupstream
release: MODE := -O3 -flto=auto -DNDEBUG -fno-asynchronous-unwind-tables

.PHONY: configure release
release: vt
configure: # the headers that foot's Meson build makes, and the compiler flags of its libraries
	mkdir -p build/made
	for x in $$(sed -n '/^wl_proto_xml = \[/,/^foreach prot/p' upstream/meson.build | grep -o "'[^']*\.xml'" | tr -d "'"); do \
	  wayland-scanner client-header $(P)/share/wayland-protocols/$$x build/made/$$(basename $$x .xml).h || exit; done
	wayland-scanner private-code $(P)/share/wayland-protocols/unstable/primary-selection/primary-selection-unstable-v1.xml \
	  build/made/primary-selection-unstable-v1.c
	upstream/generate-version.sh 1.29.0 upstream build/made/version.h
	python3 -B $(U)/generate-builtin-terminfo.py @default_terminfo@ upstream/foot.info foot build/made/foot-terminfo.h
	python3 -B $(U)/generate-emoji-variation-sequences.py upstream/unicode/emoji-variation-sequences.txt \
	  build/made/emoji-variation-sequences.h
	python3 -B $(U)/srgb.py build/made/srgb.c build/made/srgb.h
	pkg-config --cflags fcft tllist pixman-1 wayland-client xkbcommon libutf8proc > build/flags
build/%.o: upstream/%.c ; $(CC) $(FLAGS) $$(cat build/flags) $(MODE) -MMD -c $< -o $@
build/%.o: build/made/%.c ; $(CC) $(FLAGS) $$(cat build/flags) $(MODE) -MMD -c $< -o $@
build/main.o: main.c ; $(CC) $(FLAGS) $$(cat build/flags) $(MODE) -MMD -c $< -o $@
vt: $(OBJ)
	$(CC) $(MODE) $(OBJ) -o $@ -L$(P)/lib64 -L$(P)/lib -Wl,-rpath,$(P)/lib64:$(P)/lib -lfcft -lpixman-1 -lwayland-client -lutf8proc -lm
-include $(OBJ:.o=.d)
