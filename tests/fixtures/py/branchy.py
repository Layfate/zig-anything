"""Used by the end-to-end tests: a branch that only one input reaches."""


def classify(n: int) -> str:
    if n == 4242:
        return "magic"
    if n > 0:
        return "positive"
    return "not positive"
