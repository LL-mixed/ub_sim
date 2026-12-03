CC = aarch64-linux-gnu-gcc
CFLAGS ?= -O2 -Wall -Wextra -Werror -std=c11 -static
OUTPUT ?= ../../out/ub-smi

all: $(OUTPUT)

$(OUTPUT): ub_smi.c Makefile
	mkdir -p $(dir $(OUTPUT))
	$(CC) $(CFLAGS) $< -o $@

clean:
	rm -f $(OUTPUT)

.PHONY: all clean
