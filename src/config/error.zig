/// Typed errors for application configuration load, parse, and validation.
pub const ConfigError = error{
    AlreadyInitialized,
    NotInitialized,
    OutOfMemory,
    IoFailure,
    InvalidJson,
    UnknownField,
    UnsupportedValue,
    MissingRequired,
    SchemaVersionUnsupported,
    PathRejected,
    DuplicateConfigFlag,
    ValidationFailed,
};
