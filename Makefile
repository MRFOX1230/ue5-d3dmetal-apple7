CXX := clang++
CXXFLAGS := -std=c++17 -O2 -Wall -Wextra -fPIC -ObjC++
LDFLAGS := -dynamiclib -framework Foundation -framework Metal

TARGET := ue5-d3dmetal-apple7.dylib
TEST_BIN := build/verify_dxil
NP_PLUGINS := $(HOME)/Library/Application Support/notproton/plugins

.PHONY: all test install uninstall clean

all: $(TARGET)

$(TARGET): src/ue5_d3dmetal_apple7.mm
	$(CXX) $(CXXFLAGS) -arch x86_64 -arch arm64 $< -o $@ $(LDFLAGS)
	codesign -f -s - $@

$(TEST_BIN): tests/verify_dxil.mm src/ue5_d3dmetal_apple7.mm
	@mkdir -p build
	$(CXX) -std=c++17 -O2 -Wall -Wextra -ObjC++ $< -o $@ -framework Foundation -framework Metal

test: $(TEST_BIN)
	./$(TEST_BIN)

install: $(TARGET)
	mkdir -p "$(NP_PLUGINS)"
	cp -f $(TARGET) "$(NP_PLUGINS)/ue5-d3dmetal-apple7.dylib"
	cp -f 88-ue5-d3dmetal-apple7.conf "$(NP_PLUGINS)/88-ue5-d3dmetal-apple7.conf"

uninstall:
	rm -f "$(NP_PLUGINS)/ue5-d3dmetal-apple7.dylib"
	rm -f "$(NP_PLUGINS)/88-ue5-d3dmetal-apple7.conf"

clean:
	rm -rf build $(TARGET)
