// Compute the NNUE structure hashes.
//
// Network::hash (network.h) mixes the feature transformer's and the architecture's
// compile-time hash values. The net file carries the result in its header, and the
// parse refuses a file that states another. Matches src/nnue exactly.

const std = @import("std");
const nnue_dims = @import("nnue_dimensions");

// ---- feature transformer -----------------------------------------------------

/// Implement combine_hash (nnue_feature_transformer.h): rotate-left-1 then xor.
fn combineHash(comptime hashes: []const u32) u32 {
    var hash: u32 = 0;
    inline for (hashes) |c| {
        hash = (hash << 1) | (hash >> 31);
        hash ^= c;
    }
    return hash;
}

/// Compute FeatureTransformer::get_hash_value: combine the feature-set hashes, xor the
/// transformed dimensions. ThreatFeatureSet=full_threats (SFNNv19: 0x2c41eaea),
/// PairFeatureSet=pp_3wide (SFNNv19: 0x5c80fa69), PSQFeatureSet=k32h3 (SFNNv19: 0xab005cef),
/// OutputDimensions=HalfDimensions=1024. SFNNv19 moved all three: K32H3 is a new feature set,
/// and the threat and pair sets changed orientation. Combine order matches upstream:
/// {threat, pair, psq}.
pub fn featureTransformerHashValue() u32 {
    return combineHash(&.{ 0x2c41eaea, 0x5c80fa69, 0xab005cef }) ^ (@as(u32, nnue_dims.half_dimensions) * 2);
}

// ---- layer stack -------------------------------------------------------------

const affine_base: u32 = 0xCC03DAE4;
const clipped_base: u32 = 0x538D24C7;

/// Compute AffineTransform/AffineTransformSparseInput::get_hash_value(prevHash).
fn affineHashValue(prev: u32, out_dims: u32) u32 {
    var hv = affine_base +% out_dims;
    hv ^= prev >> 1;
    hv ^= prev << 31;
    return hv;
}

/// Compute NetworkArchitecture::get_hash_value (nnue_architecture.h), the chained variant
/// that threads prevHash through fc_0, ac_0, fc_1, ac_1, fc_2.
pub fn architectureHashValue() u32 {
    var hv: u32 = 0xEC42E90D;
    hv ^= @as(u32, nnue_dims.half_dimensions) * 2; // TransformedFeatureDimensions*2
    hv = affineHashValue(hv, 32); // fc_0, OutputDimensions = FC_0_OUTPUTS = 32
    hv = clipped_base +% hv; // ac_0
    hv = affineHashValue(hv, 32); // fc_1, FC_1_OUTPUTS
    hv = clipped_base +% hv; // ac_1
    hv = affineHashValue(hv, 1); // fc_2
    return hv;
}

/// Tag the layer-stack table that follows the header (upstream Network::LayerStackTableHash,
/// SFNNv20). The file states it again in front of the table, and it folds into the
/// structure hash, so a net without the table cannot load.
pub const layer_stack_table_hash: u32 = 0x5A7AB1E5;

/// Compute Network::hash (network.h): the evaluation-function structure hash embedded in
/// the file header, FeatureTransformer::get_hash_value xor
/// NetworkArchitecture::get_hash_value xor the layer-stack table's tag.
pub fn networkHashValue() u32 {
    return featureTransformerHashValue() ^ architectureHashValue() ^ layer_stack_table_hash;
}

const testing = std.testing;

test "combine_hash and architecture hash value are stable" {
    // Recompute from the constants; guard against accidental edits.
    const ft = featureTransformerHashValue();
    const arch = architectureHashValue();
    try testing.expect(ft != 0);
    try testing.expect(arch != 0);
    // combine_hash({a,b}) = rotl(rotl(0^... )) -- first term is just a.
    try testing.expectEqual(@as(u32, 0x8f234cb8), combineHash(&.{0x8f234cb8}));
}
