#include "shared/printer/printer.h"

// Exported, so the link takes printer.o out of its archive.
void print_greeting() {
    print_line("flazel cc ok");
}
