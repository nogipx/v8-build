// SPDX-FileCopyrightText: 2026 Karim "nogipx" Mamatkazin <nogipx@gmail.com>
//
// SPDX-License-Identifier: MIT

// One isolate and one worker per signed guest. No V8 handle crosses the FFI
// boundary.
#include <dart_api_dl.h>
#include <libplatform/libplatform.h>
#include <v8.h>

#if defined(_WIN32)
#include <windows.h>
#include <bcrypt.h>
#elif defined(__linux__) && !defined(__ANDROID__)
#include <cerrno>
#include <sys/random.h>
#endif

#include <atomic>
#include <condition_variable>
#include <cstdlib>
#include <deque>
#include <memory>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

namespace {
using namespace v8;
using namespace std::chrono;
using Bytes = std::vector<uint8_t>;
constexpr size_t MiB = 1 << 20;
constexpr size_t pipeLimit = 16 * MiB;
constexpr size_t messageLimit = 512;
static Platform* platformInstance;
static std::once_flag init;

Local<String> str(Isolate* i, const char* text) {
  return String::NewFromUtf8(i, text).ToLocalChecked();
}

// External buffers are outside the managed heap. WASM linear memory has
// its own per-memory page limit. Neither limit bounds total process RSS.
class Buffers final : public ArrayBuffer::Allocator {
  // V8 requires backing stores inside its own sandbox address space.
  std::unique_ptr<ArrayBuffer::Allocator> delegate{NewDefaultAllocator()};
  std::atomic<size_t> used{0};

 public:
  PageAllocator* GetPageAllocator() override {
    return delegate->GetPageAllocator();
  }
  void* Allocate(size_t size) override {
    void* p = AllocateUninitialized(size);
    if (p) memset(p, 0, size);
    return p;
  }
  void* AllocateUninitialized(size_t size) override {
    if (size > 64 * MiB) return nullptr;
    if (used.fetch_add(size) <= 64 * MiB - size) {
      if (auto p = delegate->AllocateUninitialized(size)) return p;
    }
    used -= size;
    return nullptr;
  }
  void Free(void* p, size_t size) override {
    delegate->Free(p, size);
    used -= size;
  }
};

struct Guest {
  explicit Guest(Dart_Port_DL port) : port(port) {}
  const Dart_Port_DL port;
  std::mutex lock;
  std::condition_variable work, changed;
  std::deque<Bytes> inbox;
  size_t queued = 0, outstanding = 0, posts = 0;
  bool stopped = false;
  Isolate* isolate = nullptr;
  using Clock = steady_clock;
  auto static constexpr idle = Clock::time_point::max();
  Clock::time_point deadline = idle;

  bool text(const char* value) {
    Dart_CObject obj{};
    obj.type = Dart_CObject_kString;
    obj.value.as_string = const_cast<char*>(value);
    return Dart_PostCObject_DL(port, &obj);
  }

  // Caller holds lock. Disposal clears isolate under the same lock.
  void stop(const char* reason = nullptr) {
    if (stopped) return;
    stopped = true;
    if (reason) text(reason);
    if (isolate) isolate->TerminateExecution();
    work.notify_one();
    changed.notify_one();
  }

  void watch() {
    std::unique_lock guard(lock);
    while (!stopped) {
      if (deadline == idle)
        changed.wait(guard);
      else if (Clock::now() >= deadline)
        stop("V8 execution timeout");
      else
        changed.wait_until(guard, Clock::time_point(deadline));
    }
  }

  static size_t nearLimit(void* data, size_t current, size_t) {
    auto& guest = *static_cast<Guest*>(data);
    std::lock_guard guard(guest.lock);
    guest.stop("V8 heap limit");
    return current + 8 * MiB;  // allow the interrupted stack to unwind
  }

  static Guest& self(const FunctionCallbackInfo<Value>& args) {
    return *static_cast<Guest*>(args.GetIsolate()->GetData(0));
  }

  static void post(const FunctionCallbackInfo<Value>& args) {
    auto& g = self(args);
    // V8 accessors and string conversion can trigger a collection and
    // re-enter nearLimit. Never hold the worker mutex during those calls.
    Dart_CObject obj{};
    size_t size = 0;
    std::string line;
    if (args[0]->IsUint8Array()) {
      auto bytes = args[0].As<Uint8Array>();
      size = bytes->ByteLength();
      if (!size) return;
      obj.type = Dart_CObject_kTypedData;
      obj.value.as_typed_data.type = Dart_TypedData_kUint8;
      obj.value.as_typed_data.length = size;
      obj.value.as_typed_data.values =
          static_cast<uint8_t*>(bytes->GetBuffer()->Data()) + bytes->ByteOffset();
    } else if (args[0]->IsString() && args[0].As<String>()->Length() <= 32768) {
      String::Utf8Value utf(args.GetIsolate(), args[0]);
      if (!*utf) return;
      // Guest strings must never be interpreted as worker lifecycle messages.
      line = "log:";
      line.append(*utf, utf.length());
      if (line.find('\0') != std::string::npos) return;
      size = 2 * (4 + args[0].As<String>()->Length());
      obj.type = Dart_CObject_kString;
      obj.value.as_string = line.data();
    } else {
      std::lock_guard guard(g.lock);
      return g.stop("Invalid guest message");
    }
    std::lock_guard guard(g.lock);
    if (g.stopped) return;
    if (size > pipeLimit - g.outstanding || g.posts >= messageLimit)
      return g.stop("V8 output queue full");
    if (!Dart_PostCObject_DL(g.port, &obj)) return g.stop();
    g.outstanding += size;
    ++g.posts;
  }

  static void random(const FunctionCallbackInfo<Value>& args) {
    if (!args[0]->IsArrayBufferView()) return;
    auto v = args[0].As<ArrayBufferView>();
    if (v->ByteLength() > 65536 || v->ByteLength() == 0) return;
    auto* data = static_cast<uint8_t*>(v->GetBuffer()->Data()) + v->ByteOffset();
    size_t remaining = v->ByteLength();
#if defined(_WIN32)
    if (BCryptGenRandom(nullptr, data, static_cast<ULONG>(remaining),
                        BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0) {
      args.GetIsolate()->ThrowError("System random source failed");
    }
#elif defined(__linux__) && !defined(__ANDROID__)
    while (remaining) {
      auto n = getrandom(data, remaining, 0);
      if (n < 0 && errno == EINTR) continue;
      if (n <= 0) {
        args.GetIsolate()->ThrowError("System random source failed");
        return;
      }
      data += n;
      remaining -= n;
    }
#else
    arc4random_buf(data, remaining);
#endif
  }

  void run(Isolate* i, const Bytes& wasm, const std::string& source) {
    Isolate::Scope scope(i);
    HandleScope handles(i);
    auto ctx = Context::New(i);
    Context::Scope context(ctx);
    TryCatch caught(i);
    auto fail = [&](const char* message) {
      std::lock_guard guard(lock);
      stop(message);
    };
    auto global = ctx->Global();
    for (auto [name, fn] :
         {std::pair<const char*, FunctionCallback>("nativePost", post),
          {"nativeRandom", random}}) {
      Local<Function> callback;
      if (!Function::New(ctx, fn).ToLocal(&callback) ||
          !global->Set(ctx, str(i, name), callback).FromMaybe(false))
        return fail("V8 bindings failed");
    }
    auto view = [&](const Bytes& bytes, Local<Value>* result) {
      Local<ArrayBuffer> buffer;
      if (!ArrayBuffer::MaybeNew(i, bytes.size()).ToLocal(&buffer))
        return false;
      memcpy(buffer->Data(), bytes.data(), bytes.size());
      *result = Uint8Array::New(buffer, 0, bytes.size());
      return true;
    };
    Local<Value> module;
    if (!view(wasm, &module) ||
        !global->Set(ctx, str(i, "moduleBytes"), module).FromMaybe(false))
      return fail("V8 module binding failed");
    Local<Script> script;
    Local<Value> value;
    if (!Script::Compile(ctx, str(i, source.c_str())).ToLocal(&script) ||
        !script->Run(ctx).ToLocal(&value) || !value->IsPromise())
      return fail("V8 loader failed");
    auto boot = value.As<Promise>();
    while (boot->State() == Promise::kPending) {
      {
        std::lock_guard guard(lock);
        if (stopped) return;
      }
      if (!platform::PumpMessageLoop(platformInstance, i))
        std::this_thread::sleep_for(milliseconds(1));
      i->PerformMicrotaskCheckpoint();
    }
    if (boot->State() != Promise::kFulfilled || !boot->Result()->IsFunction())
      return fail("V8 guest boot failed");
    auto turn = boot->Result().As<Function>();
    if (!text("ready")) return;
    Bytes bytes;
    for (;;) {
      HandleScope iteration(i);
      Local<Value> input = Undefined(i);
      if (!bytes.empty() && !view(bytes, &input))
        return fail("V8 buffer limit");
      if (!turn->Call(ctx, global, 1, &input).ToLocal(&value))
        return fail("V8 guest turn failed");
      // Promise jobs may schedule timers after the receiver returns.
      if (!turn->Call(ctx, global, 0, nullptr).ToLocal(&value) ||
          !value->IsInt32())
        return fail("V8 guest turn failed");
      int delay = value.As<Int32>()->Value();
      std::unique_lock guard(lock);
      if (stopped) return;
      deadline = idle;
      changed.notify_one();
      auto wake = [&] { return stopped || !inbox.empty(); };
      if (delay < 0)
        work.wait(guard, wake);
      else
        work.wait_for(guard, milliseconds(delay), wake);
      if (stopped) return;
      bytes.clear();
      if (!inbox.empty()) {
        bytes = std::move(inbox.front());
        inbox.pop_front();
        queued -= bytes.size();
      }
      deadline = Clock::now() + seconds(2);
      changed.notify_one();
    }
  }

  void start(Bytes wasm, std::string source) {
    std::call_once(init, [] {
      V8::InitializeICUDefaultLocation(nullptr);
#ifdef RPC_WASM_DRUMBRAKE
      // On iPhone, --jitless alone does not select the Wasm interpreter.
      V8::SetFlagsFromString("--jitless --wasm-jitless --drumbrake-exnref");
#endif
      V8::SetFlagsFromString("--wasm-max-mem-pages=1024");
      platformInstance = platform::NewDefaultPlatform(2).release();
      V8::InitializePlatform(platformInstance);
      V8::Initialize();
    });
    Isolate::CreateParams params;
    params.array_buffer_allocator_shared = std::make_shared<Buffers>();
    params.constraints.ConfigureDefaultsFromHeapSize(0, 128 * MiB);
    auto i = Isolate::New(params);
    i->SetData(0, this);
    i->AddNearHeapLimitCallback(nearLimit, this);
    bool active;
    {
      std::lock_guard guard(lock);
      active = !stopped;
      isolate = i;
      deadline = Clock::now() + seconds(15);
    }
    std::thread watchdog([this] { watch(); });
    if (active) run(i, wasm, source);
    {
      std::lock_guard guard(lock);
      isolate = nullptr;
      stop();
    }
    watchdog.join();
    i->Dispose();
    text("disposed");
  }
};
using GuestHandle = std::shared_ptr<Guest>;
}  // namespace

#ifdef _WIN32
#define API extern "C" __declspec(dllexport)
#else
#define API extern "C" __attribute__((visibility("default")))
#endif
API GuestHandle* rpc_wasm_v8_start(void* api, int64_t port, uint8_t* bytes,
                              intptr_t len, const char* source) {
  static const auto status = Dart_InitializeApiDL(api);
  if (status || len <= 0 || len > 32 * MiB) return nullptr;
  auto guest = std::make_shared<Guest>(port);
  std::thread([guest, wasm = Bytes(bytes, bytes + len),
               js = std::string(source)]() mutable {
    guest->start(std::move(wasm), std::move(js));
  }).detach();
  return new GuestHandle(guest);
}
API int rpc_wasm_v8_send(GuestHandle* h, uint8_t* data, intptr_t len) {
  auto& g = **h;
  std::lock_guard guard(g.lock);
  if (g.stopped || len <= 0 || g.inbox.size() >= messageLimit ||
      len > pipeLimit - g.queued)
    return 0;
  g.queued += len;
  g.inbox.emplace_back(data, data + len);
  g.work.notify_one();
  return 1;
}
API void rpc_wasm_v8_ack(GuestHandle* h, intptr_t len) {
  auto& g = **h;
  std::lock_guard guard(g.lock);
  if (g.posts && len >= 0 && len <= g.outstanding) {
    --g.posts;
    g.outstanding -= len;
  }
}
API void rpc_wasm_v8_stop(GuestHandle* h) {
  auto guest = *h;
  delete h;
  std::lock_guard guard(guest->lock);
  guest->stop();
}
