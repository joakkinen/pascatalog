FPC := fpc
UNIT_PATHS := -Fusrc/core -Fusrc/db -Fusrc/cli -Fusrc/media
FPCFLAGS := -Mobjfpc -Sh -O2 -vewnh $(UNIT_PATHS) -FUbuild
TESTFLAGS := -Mobjfpc -Sh -g -gl -vewnh $(UNIT_PATHS) -Futests -FUbuild

TARGET := bin/pascatalog
TEST_TARGET := bin/pascatalog_tests

.PHONY: all build test clean

all: build

build:
	@mkdir -p bin build
	$(FPC) $(FPCFLAGS) -o$(TARGET) src/pascatalog.lpr

test:
	@mkdir -p bin build
	$(FPC) $(TESTFLAGS) -o$(TEST_TARGET) tests/TestRunner.pas
	./$(TEST_TARGET) -a --format=plain

clean:
	rm -rf bin build
