//! Shared Gateway and application state for terminal and macOS frontends.
pub mod files;
pub mod gateway;
pub mod incoming;
pub mod journal;
pub mod shared;

pub mod gui;
#[cfg(target_os = "ios")]
mod ios;
