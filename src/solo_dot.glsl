// Packed 4x8-bit dot products (SPV_KHR_integer_dot_product). Declared through
// SPIR-V intrinsics because older SDK compilers lack GL_EXT_integer_dot_product.
// OpSDot = 4450, OpUDot = 4451; the literal 0 selects PackedVectorFormat4x8Bit.
#extension GL_EXT_spirv_intrinsics : require
spirv_instruction(extensions=["SPV_KHR_integer_dot_product"],capabilities=[6018,6019],id=4450)
int dotSigned4x8(int a,int b,spirv_literal int format);
spirv_instruction(extensions=["SPV_KHR_integer_dot_product"],capabilities=[6018,6019],id=4451)
uint dotUnsigned4x8(uint a,uint b,spirv_literal int format);
int dot4(int a,int b){return dotSigned4x8(a,b,0);}
uint dot4(uint a,uint b){return dotUnsigned4x8(a,b,0);}
