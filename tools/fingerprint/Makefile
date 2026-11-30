# SPDX-License-Identifier: Apache-2.0
CXX ?= g++
CC ?= gcc

CXXFLAGS ?= -O2 -Wall -Wextra -std=gnu++17
CFLAGS ?= -O2 -Wall -Wextra -std=gnu11

COMMON_OBJS = gaokun3-matcher.o Core.o Transport.o
LDLIBS_COMMON = -lcrypto -lpthread -lm
LDLIBS_DBUS = $(LDLIBS_COMMON) $(shell pkg-config --libs libsystemd 2>/dev/null || echo -lsystemd)
CXXFLAGS_DBUS = $(CXXFLAGS) $(shell pkg-config --cflags libsystemd 2>/dev/null)

all: gaokun3-fp gaokun3-fprintd

gaokun3-matcher.o: gaokun3-matcher.c gaokun3-matcher.h
	$(CC) $(CFLAGS) -c $< -o $@

Core.o: Core.cpp Core.h gaokun3-matcher.h
	$(CXX) $(CXXFLAGS) -c $< -o $@

Transport.o: Transport.cpp Transport.h Core.h gaokun3_fpcmd.h gaokun3-matcher.h
	$(CXX) $(CXXFLAGS) -c $< -o $@

gaokun3-fp: gaokun3-fp.cpp linux_store.hpp $(COMMON_OBJS)
	$(CXX) $(CXXFLAGS) $< $(COMMON_OBJS) -o $@ $(LDLIBS_COMMON)

gaokun3-fprintd: gaokun3-fprintd.cpp linux_store.hpp $(COMMON_OBJS)
	$(CXX) $(CXXFLAGS_DBUS) $< $(COMMON_OBJS) -o $@ $(LDLIBS_DBUS)

install: all
	install -D -m 0755 gaokun3-fp $(DESTDIR)/usr/local/bin/gaokun3-fp
	install -D -m 0755 gaokun3-fprintd $(DESTDIR)/usr/local/bin/gaokun3-fprintd

clean:
	rm -f $(COMMON_OBJS) gaokun3-fp gaokun3-fprintd

.PHONY: all install clean
