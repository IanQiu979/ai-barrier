CC ?= cc
CFLAGS ?= -O2 -g
# One version gate for both products: scripts/barrier-version.sh prints BarrierVersion.current.
VERSION ?= $(shell scripts/barrier-version.sh)
ifeq ($(VERSION),)
$(error scripts/barrier-version.sh could not read BarrierVersion.current)
endif
CPPFLAGS += -D_GNU_SOURCE -DAIB_VERSION='"$(VERSION)"' -Ilinux/include
WARNINGS = -Wall -Wextra -Werror -Wformat=2 -Wshadow -Wconversion
LINUX_SOURCES = linux/main.c linux/config.c linux/proc.c linux/landlock.c linux/watch.c linux/fanotify.c linux/user.c

.PHONY: all linux linux-static clean test test-config-proc test-landlock test-watcher test-fanotify test-fanotify-service test-user test-packaging

all: linux
linux: build/ai-barrier

build/ai-barrier: $(LINUX_SOURCES) linux/include/aib.h
	@mkdir -p build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) -std=c11 $(LINUX_SOURCES) -o $@

linux-static:
	@mkdir -p build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARNINGS) -std=c11 -static $(LINUX_SOURCES) -o build/ai-barrier
	@file build/ai-barrier | grep -q 'statically linked'
	@! ldd build/ai-barrier >/dev/null 2>&1

test-config-proc: build/ai-barrier
	sh linux/tests/test_config_proc.sh

test-landlock: build/ai-barrier
	sh linux/tests/test_landlock.sh

test-watcher: build/ai-barrier
	sh linux/tests/test_watcher.sh

test-fanotify: build/ai-barrier
	sh linux/tests/test_fanotify.sh

test-fanotify-service: build/ai-barrier
	sh linux/tests/test_fanotify_service.sh

test-user: build/ai-barrier
	sh linux/tests/test_user.sh

test-packaging: linux-static
	sh linux/tests/test_packaging.sh

test: test-config-proc test-landlock test-watcher test-fanotify test-fanotify-service test-user test-packaging

clean:
	rm -rf build dist
