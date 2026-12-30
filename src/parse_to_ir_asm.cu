#include "parse_to_ir.cuh"

ParseToIr* parse_to_ir_asm() { return k_arch_d_parse_to_ir<true, true>; }
