EMC ?= ../EmCompiller/zig-out/bin/emc
.PHONY: all test
all: ed

ed: src/ed.em src/pattern.em src/lineedit.em
	$(EMC) src/ed.em --no-libc -o ed

test: ed
	python3 tests.py
