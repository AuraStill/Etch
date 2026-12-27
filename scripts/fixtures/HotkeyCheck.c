// Test an instantaneous registration, never listen for or synthesize keys.
// Run before, during and after launching Etch Preview on the login desktop.
#include <Carbon/Carbon.h>
#include <stdio.h>

static int probe(UInt32 code, UInt32 modifiers, UInt32 id) {
  EventHotKeyRef binding = NULL;
  EventHotKeyID tag = {0x45746368, id};
  OSStatus status = RegisterEventHotKey(code, modifiers, tag,
                                        GetApplicationEventTarget(), kEventHotKeyExclusive, &binding);
  if (status == noErr && UnregisterEventHotKey(binding) != noErr) return 1;
  printf("%u,%d\n", (unsigned)id, (int)status);
  return status != noErr && status != eventHotKeyExistsErr;
}

int main(void) {
  puts("preset,status");
  int error = probe(kVK_Space, optionKey, 1);
  return error | probe(kVK_ANSI_5, controlKey | shiftKey, 2);
}
