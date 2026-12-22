# Moka patch to vapor/mysql-nio (MIT)

Upstream sends `XOR(SHA256(""), …)` for `caching_sha2_password` when the password is empty. MySQL expects an empty
auth response for password-less accounts, so those logins failed with "Access denied (using password: YES)".
Patch: `Sources/MySQLNIO/MySQLConnectionHandler.swift`, the `caching_sha2_password` branch sends an empty response for empty passwords.

Upstream does not announce `CLIENT_MULTI_RESULTS`, so a server refuses a `CALL` whose procedure returns rows (error 1312).
Patch: `Sources/MySQLNIO/Protocol/MySQLProtocol+CapabilityFlags.swift`, the flag is part of `clientDefault`. Only
`MySQLTextCommand` (MokaDatabase) reads more than one result; statements that return one are answered as before.

Drop the vendored copy once upstream fixes both.
