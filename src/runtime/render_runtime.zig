//! The render runtime as JavaScript (`render.js`), a module of its own so the library and
//! its amalgamation carry the same file: an amalgamated source has no folder to embed from.
pub const text = @embedFile("render.js");
