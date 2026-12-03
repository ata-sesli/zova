//! Central Zova version constants.
//!
//! Package managers still require their own metadata files, but compiled Zova
//! code should read release, ABI, storage-format, and dependency version values
//! from this module instead of hardcoding them locally.

pub const package_version = "2.0.0-alpha.1";

pub const abi_version_major: u32 = 2;
pub const abi_version_minor: u32 = 0;
pub const abi_version_patch: u32 = 0;
pub const abi_version_string = "2.0.0-alpha.1";

pub const format_version = "16";
pub const sqlite_version = "3.53.4";
pub const minimum_zig_version = "0.17.0";
