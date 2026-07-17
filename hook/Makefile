# Minimal C LD_PRELOAD hook for the RTX 5090 consumer vGPU unlock.
# Builds with plain gcc/cc, no external dependencies.

CC      ?= cc
CFLAGS  ?= -O2 -Wall -Wextra -fPIC
LDFLAGS ?= -shared
LDLIBS  ?= -ldl

TARGET  := vgpu_unlock.so

.PHONY: all clean test

all: $(TARGET)

$(TARGET): vgpu_unlock.c
	$(CC) $(CFLAGS) $(LDFLAGS) -o $@ $< $(LDLIBS)

# Standalone unit test of the rewrite logic (does NOT touch the live driver).
test: test/test_hook
	./test/test_hook

test/test_hook: test/test_hook.c vgpu_unlock.c
	$(CC) $(CFLAGS) -DVGPU_UNLOCK_TEST -o $@ test/test_hook.c $(LDLIBS)

clean:
	rm -f $(TARGET) test/test_hook
