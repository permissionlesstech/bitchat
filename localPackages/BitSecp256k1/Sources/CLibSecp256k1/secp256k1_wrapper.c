/*
 * Local wrapper around upstream libsecp256k1's single-translation-unit entry point.
 *
 * Xcode's GCC_WARN_64_TO_32_BIT_CONVERSION setting reaches local Swift packages.
 * Upstream tracks the resulting narrowing diagnostics at
 * https://github.com/bitcoin-core/secp256k1/issues/1617.
 * Keep the exception local to this translation unit so the separately
 * compiled table sources still report narrowing warnings.
 */
#if defined(__clang__)
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wshorten-64-to-32"
#endif

#include "src/secp256k1.c"

#if defined(__clang__)
#pragma clang diagnostic pop
#endif
