os=linux
jobs=4
ext=so
# Use V8's shared-library TLS model. Local-exec relocations cannot be
# linked into the dlopen-able Flutter library.
flags='use_sysroot=true
v8_monolithic=true
v8_monolithic_for_shared_library=true'
