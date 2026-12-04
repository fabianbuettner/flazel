#ifndef __PIE__
#error "flazel: not compiled as PIE"
#endif
int pie_c(void) { return 0; }
