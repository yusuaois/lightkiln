// Wide version of denoise_chroma.frag: the input is a wide image (core/wide.frag) when uDirect = 1.
// Stored luma and chroma are scaled by TOP into [0, 1].
#define WIDE
#include "denoise_chroma.frag"
