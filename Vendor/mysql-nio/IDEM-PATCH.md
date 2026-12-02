# IDEm patch to vapor/mysql-nio (MIT)

Upstream sends `XOR(SHA256(""), …)` for `caching_sha2_password` when the password is empty. MySQL expects an empty
auth response for password-less accounts, so those logins failed with "Access denied (using password: YES)".
Patch: `Sources/MySQLNIO/MySQLConnectionHandler.swift`, the `caching_sha2_password` branch sends an empty response for empty passwords.
Drop the vendored copy once upstream fixes it.
