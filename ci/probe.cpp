#include <dart_api_dl.h>
#include <dart_version.h>
#include <internal/dart_api_dl_impl.h>
#include <dlfcn.h>
#include <atomic>
#include <cassert>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iterator>
#include <thread>

// Supply the single Dart VM callback used by the bridge.
static std::atomic<int> phase{0};
static bool post(Dart_Port_DL port, Dart_CObject* obj) {
  assert(port == 1);
  if (obj->type == Dart_CObject_kString) {
    std::string msg(obj->value.as_string);
    fprintf(stderr, "%s\n", msg.c_str());
    if (msg == "ready" && phase == 0) phase = 1;
    else if (msg == "disposed" && phase == 2) phase = 3;
    else if (msg.rfind("log:", 0) != 0) std::_Exit(1);
  } else {
    assert(phase == 1 && obj->type == Dart_CObject_kTypedData);
    auto data = obj->value.as_typed_data;
    assert(data.length == 1 && data.values[0] == 42);
    phase = 2;
  }
  return true;
}

static void waitFor(int expected) {
  for (int n = 0; n < 3000 && phase != expected; ++n)
    std::this_thread::sleep_for(std::chrono::milliseconds(10));
  assert(phase == expected);
}

static std::string readFile(const char* path) {
  std::ifstream input(path, std::ios::binary);
  assert(input);
  return {std::istreambuf_iterator<char>(input), {}};
}

int main(int argc, char** argv) {
  assert(argc == 4);
  auto lib = dlopen(argv[1], RTLD_NOW);
  if (!lib) { fprintf(stderr, "%s\n", dlerror()); return 1; }
  auto start = (void* (*)(void*, int64_t, uint8_t*, intptr_t, const char*))dlsym(lib, "rpc_wasm_v8_start");
  auto send = (int (*)(void*, uint8_t*, intptr_t))dlsym(lib, "rpc_wasm_v8_send");
  auto ack = (void (*)(void*, intptr_t))dlsym(lib, "rpc_wasm_v8_ack");
  auto stop = (void (*)(void*))dlsym(lib, "rpc_wasm_v8_stop");
  assert(start && send && ack && stop);
  DartApiEntry entries[] = {{"Dart_PostCObject", reinterpret_cast<void(*)()>(post)}, {nullptr, nullptr}};
  DartApi api{DART_API_DL_MAJOR_VERSION, DART_API_DL_MINOR_VERSION, entries};
  auto wasm = readFile(argv[2]);
  auto handle = start(&api, 1, reinterpret_cast<uint8_t*>(wasm.data()), wasm.size(), readFile(argv[3]).c_str());
  assert(handle);
  waitFor(1);
  uint8_t value = 21;
  assert(send(handle, &value, 1));
  waitFor(2);
  ack(handle, 1);
  stop(handle);
  waitFor(3);
  std::_Exit(0);
}
