CC      := clang
CFLAGS  := -O3 -std=c11 -march=armv8.6-a+dotprod+fp16 -Wall -Wextra -Werror -D_DARWIN_C_SOURCE -Iinclude -Isrc -DACCELERATE_NEW_LAPACK
LDFLAGS := -framework Accelerate -lpthread -lm

SRCS := src/gguf.c src/tok.c src/kernels.c src/minitts.c src/minidec.c src/cache.c src/ipc.c
OBJS := $(SRCS:.c=.o)

BIN      := noca-neutts-native
TEST_BIN := test_native

.PHONY: all test clean check-deps

all: $(BIN)

$(BIN): $(OBJS) src/main.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

$(TEST_BIN): $(OBJS) test/test_native.o
	$(CC) $(CFLAGS) -o $@ $^ $(LDFLAGS)

%.o: %.c
	$(CC) $(CFLAGS) -c -o $@ $<

test: $(TEST_BIN)
	./$(TEST_BIN)

check-deps: $(BIN)
	otool -L $(BIN)

clean:
	rm -f $(OBJS) src/main.o test/test_native.o $(BIN) $(TEST_BIN)
