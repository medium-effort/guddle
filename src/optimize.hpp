#pragma once
#include "gpu_x86_enc.cuh"
#include "gpu_types.cuh"
#include "gpu_ir.cuh"

// Replaces calls of small functions by the function itself (inline_calls.cu). `shared_code` marks functions whose
// code other files use too, or is null.
// A function also gets the mark FJ_VOLATILE of what is placed in it.
void inline_calls(FuncJob* jobs, const TuEnv* envs, uint32_t num_funcs, const uint8_t* shared_code, IrOp* ir,
                  uint32_t* ir_used, uint32_t ir_cap, IrFuncMeta* meta, uint32_t blocks);

// Marks the functions and statements that may use volatile memory (volatile_names.cu). For parse_to_ir().
void find_volatile(const TokenStreamSoA& ts, const TokenStreamSoA& pch_ts, FuncJob* jobs, uint32_t num_funcs, uint32_t blocks);

// Improves the intermediate code of all functions in place. `scratch` holds one word per operation.
void optimize_functions(const FuncJob* jobs, const uint32_t* order, const TuEnv* envs, uint32_t num_funcs,
                        uint32_t* next_job, IrOp* ir, IrFuncMeta* meta, uint32_t* scratch, uint32_t blocks);

// Turns the intermediate code into x86-64 machine code.
void lower_functions(FuncJob* jobs, const uint32_t* order, uint32_t num_funcs, uint32_t* next_job, const IrOp* ir,
                     const IrFuncMeta* meta, uint32_t* ir_to_byte, uint8_t* code, uint32_t* code_used, uint32_t code_cap,
                     RelocRec* relocs, uint32_t* relocs_used, uint32_t reloc_cap, uint32_t blocks);
