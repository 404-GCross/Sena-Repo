class OperationError(Exception):
    def __init__(self, message: str, code: int = 1):
        super().__init__(message)
        self.code = code

def fail(message: str, code: int = 1) -> None:
    raise OperationError(message, code)
