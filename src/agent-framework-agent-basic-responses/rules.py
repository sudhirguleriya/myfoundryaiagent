"""A safe evaluator for a subset of JSON Logic (https://jsonlogic.com).

Rules are JSON data, never executed as code. Supported operations:
var, ==, !=, >, >=, <, <=, and, or, !, in.
"""

from typing import Any


class MissingEvidence(Exception):
    """A rule referenced evidence that wasn't collected."""


def get_value(path: str, evidence: dict[str, Any]) -> Any:
    value: Any = evidence
    for part in path.split("."):
        if not isinstance(value, dict) or part not in value:
            raise MissingEvidence(path)
        value = value[part]
    return value


_COMPARISONS = {
    "==": lambda a, b: a == b,
    "!=": lambda a, b: a != b,
    ">": lambda a, b: a > b,
    ">=": lambda a, b: a >= b,
    "<": lambda a, b: a < b,
    "<=": lambda a, b: a <= b,
    "in": lambda a, b: a in b,
}


def evaluate(rule: Any, evidence: dict[str, Any]) -> Any:
    if not isinstance(rule, dict):
        return rule
    if len(rule) != 1:
        raise ValueError(f"A rule must have exactly one operation: {rule}")

    op, args = next(iter(rule.items()))
    if op == "var":
        return get_value(args[0] if isinstance(args, list) else args, evidence)

    args = args if isinstance(args, list) else [args]
    if op == "and":
        return all(evaluate(arg, evidence) for arg in args)
    if op == "or":
        return any(evaluate(arg, evidence) for arg in args)
    if op == "!":
        return not evaluate(args[0], evidence)
    if op in _COMPARISONS:
        left, right = (evaluate(arg, evidence) for arg in args)
        try:
            return _COMPARISONS[op](left, right)
        except TypeError as error:
            raise ValueError(f"Can't compare {left!r} and {right!r} with {op}") from error
    raise ValueError(f"Unsupported operation: {op}")


def referenced_vars(rule: Any) -> list[str]:
    """List the evidence paths a rule reads, so the report can show their values."""
    if isinstance(rule, list):
        return [path for item in rule for path in referenced_vars(item)]
    if not isinstance(rule, dict):
        return []
    op, args = next(iter(rule.items()))
    if op == "var":
        return [args[0] if isinstance(args, list) else args]
    return referenced_vars(args)


def validate(rule: Any) -> None:
    """Raise ValueError if a rule uses an unsupported operation."""
    if isinstance(rule, list):
        for item in rule:
            validate(item)
    elif isinstance(rule, dict):
        if len(rule) != 1:
            raise ValueError(f"A rule must have exactly one operation: {rule}")
        op, args = next(iter(rule.items()))
        if op not in {"var", "and", "or", "!", *_COMPARISONS}:
            raise ValueError(f"Unsupported operation: {op}")
        if op != "var":
            validate(args)
