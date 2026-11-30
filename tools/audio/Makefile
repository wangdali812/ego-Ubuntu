# SPDX-License-Identifier: Apache-2.0
CXX ?= g++
CXXFLAGS ?= -O2 -Wall -Wextra -std=gnu++17 -fPIC

all: gaokun3_speakerfx.so gaokun3_micarray.so

gaokun3_speakerfx.so: gaokun3-speakerfx-ladspa.cpp bass_chain.h bass_chain_coeffs.h gaokun3-ladspa.h
	$(CXX) $(CXXFLAGS) -shared $< -lm -o $@

gaokun3_micarray.so: gaokun3-micarray-ladspa.cpp beamformer.cpp beamformer.h gaokun3-ladspa.h
	$(CXX) $(CXXFLAGS) -shared gaokun3-micarray-ladspa.cpp beamformer.cpp -lm -o $@

install: all
	install -D -m 0755 gaokun3_speakerfx.so $(DESTDIR)/usr/local/lib/ladspa/gaokun3_speakerfx.so
	install -D -m 0755 gaokun3_micarray.so $(DESTDIR)/usr/local/lib/ladspa/gaokun3_micarray.so

clean:
	rm -f gaokun3_speakerfx.so gaokun3_micarray.so

.PHONY: all install clean
