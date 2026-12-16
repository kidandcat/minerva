KERNC ?= kernc
CC ?= clang
CFLAGS ?= -std=c99 -O2 -Wall -Wextra -Wconversion -Wsign-conversion -Wstrict-prototypes -Wold-style-definition -pedantic -Werror
PORT ?= $(firstword $(wildcard /dev/cu.usbserial-* /dev/cu.SLAB_USBtoUART* /dev/cu.wchusbserial* /dev/ttyUSB*))
IDF_EXPORT ?= $(HOME)/esp/esp-idf/export.sh

BUILD_DIR := build
HOST_C := $(BUILD_DIR)/minerva_hfp_host.c
HOST_BIN := $(BUILD_DIR)/minerva-hfp
TEST_C := $(BUILD_DIR)/protocol_test.c
TEST_BIN := $(BUILD_DIR)/protocol_test

.PHONY: all host test test-asan check fmt firmware flash clean

all: host test

$(BUILD_DIR):
	mkdir -p $(BUILD_DIR)

$(HOST_C): core/protocol.kn host/sys.kn host/main.kn | $(BUILD_DIR)
	$(KERNC) build --emit-c host/main.kn -o $(HOST_C)

host: $(HOST_BIN)

$(HOST_BIN): $(HOST_C) host/hfp_sys.c
	$(CC) $(CFLAGS) $(HOST_C) host/hfp_sys.c -o $(HOST_BIN)

$(TEST_C): core/protocol.kn tests/protocol_test.kn | $(BUILD_DIR)
	$(KERNC) test --emit-c tests/protocol_test.kn -o $(TEST_C)

test: $(TEST_C)
	$(CC) $(CFLAGS) $(TEST_C) -o $(TEST_BIN)
	./$(TEST_BIN)

test-asan: $(TEST_C)
	$(CC) $(CFLAGS) -fsanitize=address,undefined $(TEST_C) -o $(TEST_BIN)_asan
	./$(TEST_BIN)_asan

check:
	$(KERNC) check core/protocol.kn
	$(KERNC) check tests/protocol_test.kn
	$(KERNC) check host/main.kn
	$(KERNC) fmt --check core/protocol.kn tests/protocol_test.kn host/sys.kn host/main.kn

fmt:
	$(KERNC) fmt -w core/protocol.kn tests/protocol_test.kn host/sys.kn host/main.kn

firmware:
	zsh -c 'source "$(IDF_EXPORT)" >/dev/null 2>&1 && cd firmware && idf.py build'

flash:
	@test -n "$(PORT)" || { echo "No ESP32 serial port detected. Pass PORT=/dev/cu.usbserial-*"; exit 1; }
	zsh -c 'source "$(IDF_EXPORT)" >/dev/null 2>&1 && cd firmware && idf.py -p "$(PORT)" -b 460800 flash'

clean:
	rm -rf $(BUILD_DIR)
