from enum import IntEnum


class ExitCode(IntEnum):
    SUCCESS = 0
    USAGE_ERROR = 1
    PARTIAL_SUCCESS = 2
    FAILURE = 3
    SSO_LOGIN_REQUIRED = 4
    DEPENDENCY_MISSING = 5
    FILESYSTEM_ERROR = 6
    LOCK_HELD = 7
    INTERRUPTED = 130


class KeyfobError(Exception):
    def __init__(self, message: str, code: ExitCode = ExitCode.FAILURE):
        super().__init__(message)
        self.code = code
