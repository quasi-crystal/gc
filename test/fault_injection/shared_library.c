/* Loads a Crystal program built as a shared library ($LIBRARY) and runs it. */
#include <dlfcn.h>
#include <stdio.h>
#include <stdlib.h>

int main(int argc, char **argv) {
  void *library = dlopen(getenv("LIBRARY"), RTLD_NOW);
  if (!library) {
    fprintf(stderr, "%s\n", dlerror());
    return 1;
  }
  int (*crystal_main)(int, char **) = (int (*)(int, char **))dlsym(library, "main");
  return crystal_main(argc, argv);
}
