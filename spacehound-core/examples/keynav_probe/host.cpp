// SPDX-FileCopyrightText: 2026 Joe Kramer
// SPDX-License-Identifier: Apache-2.0

// Stable launcher for the keyboard-navigation probe. macOS keys an ad-hoc
// signed app's Accessibility grant to its exact binary, so this host never
// changes: grant KeyNavProbe.app Accessibility once, then iterate on
// libkeynav_probe.dylib, which it loads from the build directory. Launch it
// with examples/keynav_probe/run.sh, not directly from a shell (a binary run
// from a shell inherits the shell's Accessibility status, not its own).

#include <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <mach-o/dyld.h>

#include <cstdint>
#include <cstdio>
#include <string>

int main(int argc, char **argv) {
  const void *keys[] = {kAXTrustedCheckOptionPrompt};
  const void *values[] = {kCFBooleanTrue};
  CFDictionaryRef options = CFDictionaryCreate(
      kCFAllocatorDefault, keys, values, 1, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  const bool trusted = AXIsProcessTrustedWithOptions(options) != 0;
  CFRelease(options);
  if (!trusted) {
    std::fprintf(stderr,
                 "KeyNavProbe is not trusted for Accessibility. Enable it in System Settings > "
                 "Privacy & Security > Accessibility, then run again.\n");
    return 2;
  }

  char executable[4096];
  std::uint32_t size = sizeof(executable);
  if (_NSGetExecutablePath(executable, &size) != 0) {
    std::fprintf(stderr, "Cannot resolve the executable path.\n");
    return 1;
  }

  // build/<preset>/KeyNavProbe.app/Contents/MacOS/KeyNavProbe -> build/<preset>/
  std::string path = executable;
  for (int level = 0; level < 4; ++level) {
    path = path.substr(0, path.find_last_of('/'));
  }
  path += "/libkeynav_probe.dylib";

  void *library = dlopen(path.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (library == nullptr) {
    std::fprintf(stderr, "dlopen failed: %s\n", dlerror());
    return 1;
  }

  using entry_point = int (*)(int, char **);
  auto *entry = reinterpret_cast<entry_point>(dlsym(library, "keynav_probe_main"));
  if (entry == nullptr) {
    std::fprintf(stderr, "keynav_probe_main not found: %s\n", dlerror());
    return 1;
  }

  return entry(argc, argv);
}
