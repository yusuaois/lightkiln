// The library is static, and nothing in Swift or C calls it. This keeps the functions that Dart looks up by name in the
// program.
extern void OrtGetApiBase(void);
extern void OrtSessionOptionsAppendExecutionProvider_CPU(void);

__attribute__((used)) static void (*const kept[])(void) = {
  OrtGetApiBase,
  OrtSessionOptionsAppendExecutionProvider_CPU,
};
