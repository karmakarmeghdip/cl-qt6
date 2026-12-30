PROFILE ?= full
CXX ?= g++
CXXFLAGS := -std=c++17 -O2 -fPIC -Wall -Wno-deprecated-declarations $(shell pkg-config --cflags Qt6Widgets)
LDFLAGS := -shared $(shell pkg-config --libs Qt6Widgets)

OBJDIR := build/$(PROFILE)
TARGET := lib/libmiqt_qt6.so
.DEFAULT_GOAL := all


.PHONY: all core-only subpkgs generate test clean

-include csrc/sources.mk

all: $(TARGET) $(SUBPKG_LIBS)

core-only: $(TARGET)

subpkgs: $(SUBPKG_LIBS)

generate:
	python3 tools/generate.py --profile $(PROFILE) --qt6-dir ../qt6 --out-dir .

csrc/sources.mk: tools/generate.py
	python3 tools/generate.py --profile $(PROFILE) --qt6-dir ../qt6 --out-dir .

OBJS := $(patsubst %.cpp,$(OBJDIR)/%.o,$(subst ../,up/,$(MIQT_CPP_SRCS)))

$(OBJDIR)/up/%.o: ../%.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -I. -I.. -c $< -o $@

$(OBJDIR)/%.o: %.cpp
	@mkdir -p $(dir $@)
	$(CXX) $(CXXFLAGS) -I. -I.. -c $< -o $@

$(TARGET): $(OBJS)
	@mkdir -p $(dir $@)
	$(CXX) -shared -o $@ $(OBJS) $(LDFLAGS)

test: $(TARGET)
	QT_QPA_PLATFORM=offscreen sbcl --non-interactive --load tests/run-tests.lisp

clean:
	rm -rf build lib
