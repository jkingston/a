//! Pure DRM format-modifier policy for GBM scanout buffers.
//!
//! The GBM surface contract determines which modifier values are valid for a
//! returned buffer object:
//!  * `.explicit_linear`: the surface was created with an explicit
//!    `DRM_FORMAT_MOD_LINEAR` list, so the BO must report modifier 0. Any other
//!    value (including `DRM_FORMAT_MOD_INVALID`) is a driver/allocator bug and
//!    must not be handed to KMS.
//!  * `.linear_flag`: the legacy modifier-less path asked for
//!    `GBM_BO_USE_LINEAR`; the layout is linear even when old GBM reports
//!    `DRM_FORMAT_MOD_INVALID`, so plain AddFB2 is correct.
//!  * `.implicit`: no layout constraint was requested. Per the kernel dma-buf
//!    rules, an unspecified/invalid modifier stays on the implicit path
//!    (plain AddFB2); a valid non-linear modifier uses AddFB2WithModifiers and
//!    must never fall back to plain AddFB2.

const std = @import("std");

pub const linear: u64 = 0;
/// DRM_FORMAT_MOD_INVALID = (1ULL << 56) - 1 (not translated from the kernel
/// header macros).
pub const invalid: u64 = (@as(u64, 1) << 56) - 1;

pub const SurfaceMode = enum {
    explicit_linear,
    linear_flag,
    implicit,
};

pub const Action = enum {
    /// Plain drmModeAddFB2 (no modifier flag): linear or implicit layout.
    plain,
    /// drmModeAddFB2WithModifiers with the BO's valid non-linear modifier.
    modifiers,
};

pub const ModifierError = error{
    /// The allocator returned a modifier that contradicts an explicit linear
    /// request; reject rather than scan out a layout KMS does not expect.
    UnexpectedModifier,
};

pub fn addFbAction(modifier: u64, mode: SurfaceMode) ModifierError!Action {
    switch (mode) {
        .explicit_linear => {
            if (modifier != linear) return error.UnexpectedModifier;
            return .plain;
        },
        .linear_flag => {
            // Layout was explicitly requested linear; old GBM may leave the
            // modifier unspecified (INVALID). Both are safe on plain AddFB2.
            if (modifier == linear or modifier == invalid) return .plain;
            return .modifiers;
        },
        .implicit => {
            // No explicit modifier contract: keep the whole chain implicit.
            if (modifier == linear or modifier == invalid) return .plain;
            return .modifiers;
        },
    }
}

test "modifier policy: explicit linear rejects unrequested layouts" {
    try std.testing.expectEqual(Action.plain, try addFbAction(linear, .explicit_linear));
    try std.testing.expectError(error.UnexpectedModifier, addFbAction(invalid, .explicit_linear));
    try std.testing.expectError(error.UnexpectedModifier, addFbAction(0x010000000000001, .explicit_linear));
}

test "modifier policy: linear flag accepts unspecified modifiers" {
    try std.testing.expectEqual(Action.plain, try addFbAction(linear, .linear_flag));
    try std.testing.expectEqual(Action.plain, try addFbAction(invalid, .linear_flag));
    try std.testing.expectEqual(Action.modifiers, try addFbAction(0x010000000000001, .linear_flag));
}

test "modifier policy: implicit path stays implicit unless modifier is valid" {
    try std.testing.expectEqual(Action.plain, try addFbAction(invalid, .implicit));
    try std.testing.expectEqual(Action.plain, try addFbAction(linear, .implicit));
    try std.testing.expectEqual(Action.modifiers, try addFbAction(0x010000000000001, .implicit));
}
