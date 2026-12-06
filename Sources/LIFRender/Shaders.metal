#include <metal_stdlib>
using namespace metal;
kernel void noop(uint id [[thread_position_in_grid]]) {}
