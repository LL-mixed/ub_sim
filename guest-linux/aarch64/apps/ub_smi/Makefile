CC = aarch64-linux-gnu-gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror -std=c11 -static
OUTPUT ?= ../../out/ub-smi
UB_MISC_DIR := ../../../../ub_misc

all:
	@test -f "$(UB_MISC_DIR)/Makefile" || { \
		echo 'ub-smi: run git submodule update --init -- ub_misc from the repository root' >&2; \
		exit 1; \
	}
	$(MAKE) -C "$(UB_MISC_DIR)" CC="$(CC)" CFLAGS="$(CFLAGS)" OUTPUT="$(abspath $(OUTPUT))"

clean:
	rm -f -- "$(OUTPUT)"

.PHONY: all clean
