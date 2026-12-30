const providers = @import("providers");

pub const entries_max = 1024;

pub const Error = providers.Http.FetchError || error{
    Timeout,
    ConcurrencyUnavailable,
    BadModelListCredentials,
    ModelListUnauthorized,
    ModelListRequestFailed,
    BadModelList,
};
