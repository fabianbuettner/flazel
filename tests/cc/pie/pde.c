#if defined(__PIE__) || defined(__PIC__)
#error "flazel: not compiled as PDE"
#endif
int pde_c(void) { return 0; }
